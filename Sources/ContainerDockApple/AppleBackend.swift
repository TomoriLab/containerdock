import ContainerDockCore
import ContainerAPIClient
import ContainerResource
import struct Containerization.VMResources
import Darwin
import Foundation
import Virtualization

private struct BackendError: LocalizedError, CustomStringConvertible {
    let description: String
    var errorDescription: String? { description }

    init(_ message: String) {
        self.description = message
    }
}

public struct AppleBackend: ~Copyable, Sendable {
    private static let expectedServiceVersion = "1.8.0"
    private static let ownerLabel = "io.containerdock.profile"
    private static let imageLabel = "io.containerdock.requested-image"
    private let client = ContainerClient()

    public init() {}

    package static func validateResources(cpuCount: Int, memoryMiB: Int) throws {
        try ContainerConfiguration.Resources.validate(cpus: Int64(cpuCount))
        let maximumCPUs = VZVirtualMachineConfiguration.maximumAllowedCPUCount - ContainerConfiguration.Resources().cpuOverhead
        guard cpuCount <= maximumCPUs else {
            throw BackendError("The maximum virtual CPU count on this host is \(maximumCPUs).")
        }
        guard let memory = UInt64(exactly: memoryMiB) else {
            throw BackendError("Memory must be specified as a positive number of MiB.")
        }
        // The Linux runtime reserves additional memory for its guest agent.
        let maximumSize = VZVirtualMachineConfiguration.maximumAllowedMemorySize
        guard maximumSize > VMResources.guestMemoryOverhead else {
            throw BackendError("The host cannot allocate memory for the Linux guest.")
        }
        let maximumMiB = (maximumSize - VMResources.guestMemoryOverhead) / 1_048_576
        guard memory <= maximumMiB else {
            throw BackendError("The maximum guest memory on this host is \(maximumMiB) MiB.")
        }
        try ContainerConfiguration.Resources.validate(memoryInBytes: memory * 1_048_576)
    }

    private func serviceHealth() async throws -> SystemHealth {
        let health = try await ClientHealthCheck.ping(timeout: .seconds(5))
        guard health.apiServerVersion == Self.expectedServiceVersion else {
            throw BackendError("Expected Apple container service \(Self.expectedServiceVersion); found \(health.apiServerVersion).")
        }
        return health
    }

    public func doctor() async throws -> String {
        #if !arch(arm64)
        throw BackendError("Apple silicon is required.")
        #else
        let version = try await serviceHealth().apiServerVersion
        let settings = try await ClientHealthCheck.loadContainerSystemConfig()
        _ = try await ClientKernel.getDefaultKernel(for: .current)
        let initImage = try await ClientImage.get(reference: settings.vminit.image, containerSystemConfig: settings)
        _ = try await initImage.getSnapshot(platform: .current)
        guard try await NetworkClient().builtin != nil else {
            throw BackendError("The Apple default network is unavailable.")
        }
        return "Apple container \(version), default kernel, init filesystem and network are ready."
        #endif
    }

    private func ownedContainer(id: String) async throws -> ContainerSnapshot? {
        guard let snapshot = try await client.list(filters: .init(ids: [id])).first(where: { $0.id == id }) else {
            return nil
        }
        guard snapshot.configuration.labels[Self.ownerLabel] == id else {
            throw BackendError("The Apple container named \(id) belongs to another owner.")
        }
        return snapshot
    }

    private func resolveGuest(_ reference: String) async throws -> ClientImage {
        let components = reference.split(separator: "@", omittingEmptySubsequences: false)
        guard components.count == 2, components[1].hasPrefix("sha256:") else {
            throw BackendError("A guest image digest is required.")
        }
        let digest = String(components[1])
        let settings = try await ClientHealthCheck.loadContainerSystemConfig()
        let local = try await ClientImage.get(names: [String(components[0])], containerSystemConfig: settings)
        let guest: ClientImage
        if let match = local.images.first, try await matches(digest, image: match) {
            guest = match
        } else {
            guest = try await ClientImage.fetch(reference: reference, platform: .current, containerSystemConfig: settings)
            guard try await matches(digest, image: guest) else {
                throw BackendError("The selected Linux image does not match the requested digest.")
            }
        }
        return guest
    }

    private func matches(_ digest: String, image: ClientImage) async throws -> Bool {
        if image.digest == digest { return true }
        // Apple may wrap a pinned, single-platform manifest in a locally generated index.
        return try await image.index().manifests.first { $0.platform == .current }?.digest == digest
    }

    package borrowing func status(_ lease: borrowing LockedProfile) async throws -> (state: String, cpus: Int, memory: UInt64)? {
        guard let instance = try await ownedContainer(id: lease.load().id) else { return nil }
        let resources = instance.configuration.resources
        return (instance.status.rawValue, resources.cpus, resources.memoryInBytes)
    }

    package borrowing func nerdctl(store: ProfileStore, arguments: [String]) async throws -> Int32 {
        let id = try store.lock().load().id
        guard let guest = try await ownedContainer(id: id), guest.status == .running,
              guest.configuration.publishedSockets.contains(where: { $0.hostPath.string == store.socket.path }) else {
            throw DockError("Start the selected containerdock profile before running nerdctl.")
        }
        let terminal = isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1 && isatty(STDERR_FILENO) == 1
        let launcher = #"""
        if ! command -v nerdctl >/dev/null 2>&1; then
            echo 'Install Linux ARM64 nerdctl in this guest at /usr/local/bin/nerdctl or /home/docker/.local/bin/nerdctl.' >&2
            exit 127
        fi
        exec nerdctl "$@"
        """#
        let configuration = ProcessConfiguration(
            executable: "/bin/sh", arguments: ["-c", launcher, "containerdock-nerdctl"] + arguments,
            environment: [
                "HOME=/home/docker", "PATH=/home/docker/.local/bin:/usr/local/bin:/usr/bin:/bin",
                "XDG_RUNTIME_DIR=/run/user/1000", "ROOTLESSKIT_STATE_DIR=/run/user/1000/dockerd-rootless",
                "CONTAINERD_ADDRESS=/run/user/1000/docker/containerd/containerd.sock", "CONTAINERD_NAMESPACE=moby",
            ], workingDirectory: "/home/docker", terminal: terminal, user: .id(uid: 1000, gid: 1000)
        )
        if arguments == ["ps"],
           let metadata = try? await DockerReadiness.runningContainers(socket: store.socket), !metadata.isEmpty,
           let result = try? await NerdctlList.display(client: client, id: id, configuration: configuration, metadata: metadata),
           result == 0 {
            return result
        }
        let io = try ProcessIO.create(tty: terminal, interactive: true, detach: false)
        defer { try? io.close() }
        let process = try await client.createProcess(containerId: id, processId: UUID().uuidString.lowercased(),
                                                     configuration: configuration, stdio: io.stdio)
        return try await io.handleProcess(process: process, log: .init(label: "containerdock.nerdctl"))
    }

    private func makeConfiguration(
        for profile: Profile,
        image: ImageDescription,
        networkID: String,
        socket: URL
    ) throws -> ContainerConfiguration {
        var configuration = ContainerConfiguration(
            id: profile.id, image: image,
            process: .init(
                executable: "/sbin/init", arguments: [],
                environment: ["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", "container=containerdock"]
            )
        )
        configuration.labels = [Self.ownerLabel: profile.id, Self.imageLabel: profile.image]
        configuration.networks = [.init(network: networkID, options: .init(hostname: profile.id))]
        configuration.dns = .init(nameservers: [])
        configuration.resources.cpus = profile.cpuCount
        configuration.resources.memoryInBytes = UInt64(profile.memoryMiB) * 1024 * 1024
        // PID 1 mounts the private guest filesystems before starting the unprivileged user manager.
        configuration.capAdd = ["CAP_SYS_ADMIN"]
        // RootlessKit enables IP forwarding inside its network namespace at startup.
        // Protect the other sysctl families while permitting writes under /proc/sys/net.
        configuration.readonlyPaths = [
            "/proc/bus", "/proc/fs", "/proc/irq", "/proc/sysrq-trigger",
            "/proc/sys/crypto", "/proc/sys/debug", "/proc/sys/dev", "/proc/sys/fs",
            "/proc/sys/kernel", "/proc/sys/user", "/proc/sys/vm",
        ]
        configuration.stopSignal = "SIGRTMIN+3"
        configuration.publishedSockets = [
            try .init(containerPath: "/home/docker/.containerdock/docker.sock", hostPath: .init(socket.path),
                      permissions: [.ownerRead, .ownerWrite])
        ]
        configuration.publishedPorts = try profile.ports.sorted { $0.key < $1.key }.map { host, guest in
            try Parser.publishPort("127.0.0.1:\(host):\(guest)/tcp")
        }
        if let mount = profile.mount {
            configuration.mounts = [.virtiofs(source: mount.path, destination: mount.path, options: [profile.readOnly ? "ro" : "rw"])]
        }
        return configuration
    }

    private func configurationsMatch(_ expected: ContainerConfiguration, _ actual: ContainerConfiguration) throws -> Bool {
        var candidate = expected
        candidate.creationDate = actual.creationDate
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(candidate) == encoder.encode(actual)
    }

    private func regularOwnedFileIdentity(at path: String) throws -> (dev_t, ino_t)? {
        var metadata = stat()
        guard lstat(path, &metadata) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        guard metadata.st_mode & S_IFMT == S_IFREG, metadata.st_uid == getuid() else {
            throw BackendError("Expected a regular file owned by the current user at \(path).")
        }
        return (metadata.st_dev, metadata.st_ino)
    }

    private func profileRootfs(at url: URL) throws -> Filesystem? {
        guard try regularOwnedFileIdentity(at: url.path) != nil else { return nil }
        return .block(format: "ext4", source: url.path, destination: "/", options: [])
    }

    private func cloneRootfs(_ source: Filesystem, to destination: URL) throws -> Filesystem {
        guard case .block(let format, _, _) = source.type, format == "ext4" else {
            throw BackendError("Expected an ext4 block root filesystem.")
        }
        guard let sourceIdentity = try regularOwnedFileIdentity(at: source.source) else {
            throw BackendError("Guest root filesystem image is missing at \(source.source).")
        }
        if let destinationIdentity = try regularOwnedFileIdentity(at: destination.path),
           destinationIdentity == sourceIdentity {
            guard chmod(destination.path, 0o600) == 0 else {
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
            return Filesystem(type: source.type, source: destination.path, destination: source.destination, options: source.options)
        }
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent("rootfs.ext4.tmp-\(UUID().uuidString.lowercased())")
        defer { try? FileManager.default.removeItem(at: staging) }
        _ = try source.clone(to: staging.path)
        guard chmod(staging.path, 0o600) == 0, rename(staging.path, destination.path) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        return Filesystem(type: source.type, source: destination.path, destination: source.destination, options: source.options)
    }

    private func loadBundleRootfs(for id: String, appRoot: URL) throws -> Filesystem? {
        let bundlePath = appRoot
            .appendingPathComponent("containers", isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
        do {
            return try ContainerResource.Bundle(path: bundlePath).containerRootfs
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch let error as POSIXError where error.code == .ENOENT {
            return nil
        }
    }

    private func ensureRootfs(store: ProfileStore, guest: ClientImage) async throws -> Filesystem {
        if let existing = try profileRootfs(at: store.rootfs) {
            return existing
        }
        let snapshot = try await guest.getCreateSnapshot(platform: .current)
        return try cloneRootfs(snapshot, to: store.rootfs)
    }

    private func preserveRootfs(for id: String, appRoot: URL, store: ProfileStore, guest: ClientImage) async throws -> Filesystem {
        if let bundleRootfs = try loadBundleRootfs(for: id, appRoot: appRoot) {
            return try cloneRootfs(bundleRootfs, to: store.rootfs)
        }
        return try await ensureRootfs(store: store, guest: guest)
    }

    package borrowing func updateResources(
        _ lease: borrowing LockedProfile,
        profileName: String,
        cpuCount: Int,
        memoryMiB: Int
    ) async throws -> Bool {
        let profile = try lease.load()
        try Self.validateResources(cpuCount: cpuCount, memoryMiB: memoryMiB)
        let health = try await serviceHealth()
        let existing = try await ownedContainer(id: profile.id)
        guard let existing else {
            if profile.cpuCount == cpuCount && profile.memoryMiB == memoryMiB {
                return false
            }
            try lease.updateResources(cpuCount: cpuCount, memoryMiB: memoryMiB)
            return true
        }
        let targetMemoryBytes = UInt64(memoryMiB) * 1024 * 1024
        if profile.cpuCount == cpuCount && profile.memoryMiB == memoryMiB &&
            existing.configuration.resources.cpus == cpuCount &&
            existing.configuration.resources.memoryInBytes == targetMemoryBytes {
            return false
        }
        if existing.status == .running {
            let stopCommand = profileName == "default" ? "containerdock stop" : "containerdock stop \(profileName)"
            throw BackendError("Profile '\(profileName)' is running. Stop it with '\(stopCommand)' before changing CPU or memory.")
        }
        guard existing.status == .stopped else {
            throw BackendError("Cannot change resources for \(profile.id) while its status is \(existing.status.rawValue).")
        }
        guard let network = try await NetworkClient().builtin else {
            throw BackendError("The Apple default network is unavailable.")
        }
        let expectedCurrent = try makeConfiguration(
            for: profile,
            image: existing.configuration.image,
            networkID: network.id,
            socket: lease.store.socket
        )
        guard try configurationsMatch(expectedCurrent, existing.configuration) else {
            throw BackendError("The stored configuration of \(profile.id) differs from the requested profile.")
        }
        let guest = ClientImage(description: existing.configuration.image)
        // Preserve the profile's rootfs outside Apple's container bundle before recreating the VM configuration.
        let rootfs = try await preserveRootfs(for: profile.id, appRoot: health.appRoot, store: lease.store, guest: guest)
        let kernel = try await ClientKernel.getDefaultKernel(for: .current)
        var updatedConfiguration = expectedCurrent
        updatedConfiguration.creationDate = existing.configuration.creationDate
        updatedConfiguration.resources.cpus = cpuCount
        updatedConfiguration.resources.memoryInBytes = targetMemoryBytes

        var rollbackConfiguration = expectedCurrent
        rollbackConfiguration.creationDate = existing.configuration.creationDate

        try await client.delete(id: profile.id)
        do {
            try await client.create(
                configuration: updatedConfiguration,
                options: .init(autoRemove: false, rootFsOverride: rootfs),
                kernel: kernel
            )
        } catch {
            try? await client.create(
                configuration: rollbackConfiguration,
                options: .init(autoRemove: false, rootFsOverride: rootfs),
                kernel: kernel
            )
            throw error
        }
        do {
            try lease.updateResources(cpuCount: cpuCount, memoryMiB: memoryMiB)
        } catch {
            try? await client.delete(id: profile.id)
            try? await client.create(
                configuration: rollbackConfiguration,
                options: .init(autoRemove: false, rootFsOverride: rootfs),
                kernel: kernel
            )
            throw error
        }
        return true
    }

    package borrowing func start(_ lease: borrowing LockedProfile) async throws {
        let profile = try lease.load()
        try authorizeStart(profile, store: lease.store)
        let id = profile.id
        let image = profile.image
        let socket = lease.store.socket
        _ = try await serviceHealth()
        let existing = try await ownedContainer(id: id)
        guard let network = try await NetworkClient().builtin else {
            throw BackendError("The Apple default network is unavailable.")
        }
        let guest: ClientImage
        if let existing {
            // Preserve the disk and its original image even if a registry tag subsequently moves.
            guest = ClientImage(description: existing.configuration.image)
        } else {
            try Self.validateResources(cpuCount: profile.cpuCount, memoryMiB: profile.memoryMiB)
            guest = try await resolveGuest(image)
        }
        let configuration = try makeConfiguration(
            for: profile,
            image: guest.description,
            networkID: network.id,
            socket: socket
        )

        if let existing {
            guard try configurationsMatch(configuration, existing.configuration) else {
                throw BackendError("The stored configuration of \(id) differs from the requested profile.")
            }
            if existing.status == .running {
                try restrictSocket(socket)
                return
            }
            guard existing.status == .stopped else {
                throw BackendError("Cannot start \(id) while its status is \(existing.status.rawValue).")
            }
        } else {
            let kernel = try await ClientKernel.getDefaultKernel(for: .current)
            let rootfs = try await ensureRootfs(store: lease.store, guest: guest)
            // Store the persistent guest disk in the profile directory so resource updates can recreate the container safely.
            try await client.create(
                configuration: configuration,
                options: .init(autoRemove: false, rootFsOverride: rootfs),
                kernel: kernel
            )
        }

        do {
            let process = try await client.bootstrap(id: id, stdio: [nil, nil, nil], dynamicEnv: [:])
            try await process.start()
            try restrictSocket(socket)
        } catch {
            try? await client.stop(id: id)
            throw error
        }
    }

    private func restrictSocket(_ socket: URL) throws {
        let owner = try OwnedDescriptor(adopting: open(
            socket.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        ))
        try owner.withDescriptor { directory in
            var metadata = stat()
            guard fstat(directory, &metadata) == 0, metadata.st_uid == getuid(),
                  metadata.st_mode & 0o777 == 0o700 else {
                throw BackendError("The Docker socket directory must be owned by the current user with mode 0700.")
            }
            let name = socket.lastPathComponent
            guard fstatat(directory, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0,
                  metadata.st_mode & S_IFMT == S_IFSOCK, metadata.st_uid == getuid() else {
                throw BackendError("Apple did not publish a Unix socket owned by the current user.")
            }
            guard fchmodat(directory, name, 0o600, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
        }
    }

    package borrowing func stop(_ lease: borrowing LockedProfile) async throws {
        let id = try lease.load().id
        guard let container = try await ownedContainer(id: id), container.status != .stopped else { return }
        try await client.stop(id: id)
    }
}
