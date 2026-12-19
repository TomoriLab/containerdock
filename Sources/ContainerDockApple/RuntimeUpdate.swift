import ContainerAPIClient
import ContainerDockCore
import ContainerResource
import Foundation

extension AppleBackend {
    private struct GuestCommandResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    package borrowing func updateRuntime(
        _ lease: borrowing LockedProfile,
        profileName: String,
        progress: (String, String) -> Void
    ) async throws -> RuntimeUpdateResult {
        _ = try await serviceHealth()
        let id = try lease.load().id
        guard let guest = try await ownedContainer(id: id), guest.status == .running else {
            let displayName = profileName == "default" ? "containerdock" : "containerdock [profile=\(profileName)]"
            throw DockError("runtime cannot be updated, \(displayName) is not running")
        }
        guard guest.configuration.publishedSockets.contains(where: { $0.hostPath.string == lease.store.socket.path }) else {
            throw DockError("The running VM does not own the Docker socket for profile '\(profileName)'.")
        }

        let probe = try await runGuestCommand(
            id: id,
            executable: "/bin/sh",
            arguments: ["-c", "command -v apt-get >/dev/null 2>&1 && command -v dpkg-query >/dev/null 2>&1"],
            user: .id(uid: 0, gid: 0)
        )
        guard probe.exitCode == 0 else {
            throw DockError("In-place runtime updates require a Debian-based guest with apt-get.")
        }

        let installedPackages = try await installedRuntimeVersions(id: id).map(\.package)
        guard !installedPackages.isEmpty else {
            throw DockError("No supported container runtime packages are installed in profile '\(profileName)'.")
        }

        let previousVersion = await dockerVersionSummary(socket: lease.store.socket)

        progress("refreshing package manager ...", "INFO")
        let refresh = try await runGuestCommand(
            id: id,
            executable: "/usr/bin/apt-get",
            arguments: ["update", "-qq"],
            environment: Self.aptEnvironment,
            user: .id(uid: 0, gid: 0)
        )
        guard refresh.exitCode == 0 else {
            throw DockError("Failed to refresh guest package lists: \(Self.diagnostic(from: refresh))")
        }

        progress("checking for updates ...", "INFO")
        let simulation = try await runGuestCommand(
            id: id,
            executable: "/usr/bin/apt-get",
            arguments: ["-s", "install", "--only-upgrade", "--no-install-recommends"] + installedPackages,
            environment: Self.aptEnvironment,
            user: .id(uid: 0, gid: 0)
        )
        guard simulation.exitCode == 0 else {
            await cleanupAptState(id: id)
            throw DockError("Failed to check container runtime updates: \(Self.diagnostic(from: simulation))")
        }

        let upgradable = RuntimeUpdatePlan.parseUpgradablePackages(simulation.stdout, among: installedPackages)
        guard !upgradable.isEmpty else {
            await cleanupAptState(id: id)
            progress("no updates available", "WARN")
            return RuntimeUpdateResult(
                updated: false,
                upgradedPackages: [],
                previousVersion: previousVersion,
                currentVersion: previousVersion
            )
        }

        progress("updating packages ...", "INFO")
        let upgrade = try await runGuestCommand(
            id: id,
            executable: "/usr/bin/apt-get",
            arguments: [
                "install", "-y", "--only-upgrade", "--no-install-recommends",
                "-o", "Dpkg::Options::=--force-confdef",
                "-o", "Dpkg::Options::=--force-confold",
            ] + upgradable,
            environment: Self.aptEnvironment,
            user: .id(uid: 0, gid: 0)
        )
        await cleanupAptState(id: id)
        guard upgrade.exitCode == 0 else {
            throw DockError("Failed to update container runtime packages: \(Self.diagnostic(from: upgrade))")
        }

        let restart = try await runGuestCommand(
            id: id,
            executable: "/usr/bin/systemctl",
            arguments: ["--user", "restart", "containerdock-engine.service"],
            environment: [
                "HOME=/home/docker",
                "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
                "XDG_RUNTIME_DIR=/run/user/1000",
                "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus",
            ],
            user: .id(uid: 1000, gid: 1000)
        )
        guard restart.exitCode == 0 else {
            throw DockError("Failed to restart rootless Docker Engine: \(Self.diagnostic(from: restart))")
        }

        try await DockerReadiness.wait(socket: lease.store.socket)
        try restrictSocket(lease.store.socket)
        try await ContainerdRelay.start(lease)

        let currentVersion = await dockerVersionSummary(socket: lease.store.socket)
        progress("done", "INFO")
        return RuntimeUpdateResult(
            updated: true,
            upgradedPackages: upgradable,
            previousVersion: previousVersion,
            currentVersion: currentVersion
        )
    }

    package borrowing func runningDockerVersion(_ lease: borrowing LockedProfile) async -> String? {
        guard let profile = try? lease.loadIfPresent(),
              let guest = try? await ownedContainer(id: profile.id),
              guest.status == .running,
              guest.configuration.publishedSockets.contains(where: { $0.hostPath.string == lease.store.socket.path }) else {
            return nil
        }
        return await dockerVersionSummary(socket: lease.store.socket)
    }

    private static let aptEnvironment = [
        "DEBIAN_FRONTEND=noninteractive",
        "LANG=C.UTF-8",
        "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
    ]

    private func dockerVersionSummary(socket: URL) async -> String {
        if let formatted = await runHostDockerVersion(socket: socket), !formatted.isEmpty {
            return formatted
        }
        if let server = try? await DockerReadiness.serverVersion(socket: socket) {
            return "server: v\(server)"
        }
        return ""
    }

    private func runHostDockerVersion(socket: URL) async -> String? {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [
                "docker",
                "--host", "unix://\(socket.path)",
                "version",
                "--format", "client: v{{.Client.Version}}{{printf \"\\n\"}}server: v{{.Server.Version}}",
            ]
            var environment = ProcessInfo.processInfo.environment
            environment.removeValue(forKey: "DOCKER_HOST")
            environment.removeValue(forKey: "DOCKER_CONTEXT")
            process.environment = environment
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                try output.fileHandleForWriting.close()
                let data = try output.fileHandleForReading.readToEnd() ?? Data()
                process.waitUntilExit()
                guard process.terminationStatus == 0 else { return nil }
                return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            } catch {
                return nil
            }
        }.value
    }

    private func installedRuntimeVersions(id: String) async throws -> [RuntimePackageVersion] {
        let query = try await runGuestCommand(
            id: id,
            executable: "/usr/bin/dpkg-query",
            arguments: ["-W", "-f=${db:Status-Status}\t${Package}\t${Version}\n"] + RuntimeUpdatePlan.packages,
            user: .id(uid: 0, gid: 0)
        )
        // dpkg-query exits non-zero if any requested package is absent while still writing installed entries to stdout.
        let installedLines = query.stdout
            .split(whereSeparator: \.isNewline)
            .compactMap { line -> String? in
                let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
                guard fields.count == 3, fields[0] == "installed" else { return nil }
                return "\(fields[1])\t\(fields[2])"
            }
            .joined(separator: "\n")
        return RuntimeUpdatePlan.parseInstalledVersions(installedLines)
    }

    private func cleanupAptState(id: String) async {
        _ = try? await runGuestCommand(
            id: id,
            executable: "/bin/sh",
            arguments: ["-c", "apt-get clean >/dev/null 2>&1 || true; find /var/lib/apt/lists -mindepth 1 -delete 2>/dev/null || true"],
            environment: Self.aptEnvironment,
            user: .id(uid: 0, gid: 0)
        )
    }

    private func runGuestCommand(
        id: String,
        executable: String,
        arguments: [String],
        environment: [String] = ["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"],
        user: ProcessConfiguration.User
    ) async throws -> GuestCommandResult {
        let configuration = ProcessConfiguration(
            executable: executable,
            arguments: arguments,
            environment: environment,
            workingDirectory: "/",
            terminal: false,
            user: user
        )
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let process = try await client.createProcess(
            containerId: id,
            processId: UUID().uuidString.lowercased(),
            configuration: configuration,
            stdio: [nil, stdoutPipe.fileHandleForWriting, stderrPipe.fileHandleForWriting]
        )
        try await process.start()
        try stdoutPipe.fileHandleForWriting.close()
        try stderrPipe.fileHandleForWriting.close()
        let stdoutTask = Task.detached { try stdoutPipe.fileHandleForReading.readToEnd() ?? Data() }
        let stderrTask = Task.detached { try stderrPipe.fileHandleForReading.readToEnd() ?? Data() }
        let status = try await process.wait()
        let stdoutData = try await stdoutTask.value
        let stderrData = try await stderrTask.value
        return GuestCommandResult(
            exitCode: status,
            stdout: String(decoding: stdoutData, as: UTF8.self),
            stderr: String(decoding: stderrData, as: UTF8.self)
        )
    }

    private static func diagnostic(from result: GuestCommandResult) -> String {
        let message = (result.stderr.isEmpty ? result.stdout : result.stderr)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .suffix(3)
            .joined(separator: " | ")
        return message.isEmpty ? "exit code \(result.exitCode)" : message
    }
}
