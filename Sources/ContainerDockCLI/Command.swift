import ContainerDockApple
import ContainerDockCore
import Darwin
import Foundation

@main
struct Command {
    static let usage = """
    containerdock init [NAME] [--cpus|-c COUNT] [--memory|-m MIB]
    containerdock config [NAME] [--cpus|-c COUNT] [--memory|-m MIB]
    containerdock doctor
    containerdock import-guest OCI_ARCHIVE
    containerdock create NAME --image OCI_REFERENCE@sha256:DIGEST [--mount-ro PATH | --mount-rw PATH] [--publish HOST:GUEST] [--cpus|-c COUNT] [--memory|-m MIB]
    containerdock start [NAME] [--cpus|-c COUNT] [--memory|-m MIB]
    containerdock status|stop|update [NAME]
    containerdock endpoint [NAME] [--runtime docker|containerd]
    containerdock version [NAME]
    containerdock --version
    """

    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let log = CommandLog()
        let isNerdctl = URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent == "nerdctl"
        do {
            if isNerdctl {
                let store = try DockerContext().selectedProfile()
                exit(try await AppleBackend().nerdctl(store: store, arguments: arguments))
            }
            try await run(arguments, log: log)
        }
        catch {
            if !isNerdctl, let action = arguments.first, ["start", "status", "stop", "update"].contains(action) {
                log.write("\(action) failed: \(error)", level: "ERRO")
            } else {
                FileHandle.standardError.write(Data(((isNerdctl ? "nerdctl: " : "containerdock: ") + String(describing: error) + "\n").utf8))
            }
            exit(1)
        }
    }

    static func run(_ arguments: [String], log: CommandLog) async throws {
        if arguments.count == 2, arguments[0] == "__containerd-stream" {
            try await ContainerdRelay.stream(id: arguments[1])
            return
        }
        if arguments.count == 2, arguments[0] == "__containerd-relay" {
            try await ContainerdRelay.serve(profile: arguments[1])
            return
        }
        let backend = AppleBackend()
        if arguments == ["--help"] || arguments == ["help"] { print(usage); return }
        if arguments == ["--version"] {
            print(BuildVersion.formatShort())
            return
        }
        if arguments.first == "version" {
            guard arguments.count <= 2, arguments.count < 2 || !arguments[1].hasPrefix("-") else {
                throw DockError(usage)
            }
            let profileName = arguments.count == 2 ? arguments[1] : "default"
            let dockerVersion: String?
            if ProfileStore.exists(name: profileName),
               let store = try? ProfileStore(name: profileName),
               let lease = try? store.lock() {
                dockerVersion = await backend.runningDockerVersion(lease)
            } else {
                dockerVersion = nil
            }
            print(BuildVersion.formatDetailed(
                runtime: dockerVersion != nil ? "docker" : nil,
                arch: dockerVersion != nil ? "aarch64" : nil,
                dockerVersion: dockerVersion
            ))
            return
        }
        if arguments == ["doctor"] { print(try await backend.doctor()); return }
        if arguments.count == 2, arguments[0] == "import-guest" {
            for reference in try await backend.importGuest(at: arguments[1]) { print(reference) }
            return
        }
        guard let action = arguments.first else { throw DockError(usage) }
        var runtime = "docker"
        let name: String
        switch action {
        case "init", "config", "start":
            name = arguments.dropFirst().first.flatMap { $0.hasPrefix("-") ? nil : $0 } ?? "default"
        case "create" where arguments.count >= 2:
            name = arguments[1]
        case "endpoint":
            var positional = Array(arguments.dropFirst())
            if let option = positional.firstIndex(of: "--runtime") {
                guard option + 1 < positional.count else { throw DockError(usage) }
                runtime = positional[option + 1]
                guard ["docker", "containerd"].contains(runtime) else { throw DockError(usage) }
                positional.removeSubrange(option...option + 1)
            }
            guard positional.count <= 1, positional.first?.hasPrefix("-") != true else { throw DockError(usage) }
            name = positional.first ?? "default"
        case "status", "stop", "update":
            guard arguments.count <= 2, arguments.count < 2 || !arguments[1].hasPrefix("-") else { throw DockError(usage) }
            name = arguments.count == 2 ? arguments[1] : "default"
        default:
            throw DockError(usage)
        }
        let store = try ProfileStore(name: name)
        let lease = try store.lock()
        try await perform(action, arguments: arguments, name: name, runtime: runtime, log: log, lease: lease, backend: backend)
    }

    static func perform(_ action: String, arguments: [String], name: String, runtime: String, log: CommandLog, lease: borrowing LockedProfile, backend: borrowing AppleBackend) async throws {
        if action == "init" {
            let label = name == "default" ? "Default profile" : "Profile '\(name)'"
            let hasName = arguments.count > 1 && !arguments[1].hasPrefix("-")
            let options = try ProfileOptions(arguments.dropFirst(hasName ? 2 : 1), forBundledGuest: true)
            if try lease.loadIfPresent() != nil {
                if options.cpuCount != nil || options.memoryMiB != nil {
                    let target = name == "default" ? "" : " \(name)"
                    throw DockError("\(label) already initialized. Use 'containerdock start\(target)' or 'containerdock config\(target)' with --cpus/--memory to change its resources.")
                }
                print("\(label) already initialized.")
                return
            }
            let profile = try options.profile(image: DefaultGuest.reference)
            _ = try await DefaultGuest.install(using: backend)
            try lease.create(profile)
            print("\(label) initialized.")
            return
        }
        if action == "config" {
            let hasName = arguments.count > 1 && !arguments[1].hasPrefix("-")
            let options = try ProfileOptions(arguments.dropFirst(hasName ? 2 : 1), forBundledGuest: true)
            guard let existing = try lease.loadIfPresent() else {
                let hint = name == "default" ? "Run containerdock init first." : "Create the named profile first."
                throw DockError("Profile has not been initialized. " + hint)
            }
            if options.cpuCount == nil && options.memoryMiB == nil {
                print("Profile '\(name)': \(existing.cpuCount) CPUs, \(existing.memoryMiB) MiB memory")
                return
            }
            let cpus = options.cpuCount ?? existing.cpuCount
            let memory = options.memoryMiB ?? existing.memoryMiB
            let changed = try await backend.updateResources(lease, profileName: name, cpuCount: cpus, memoryMiB: memory)
            if changed {
                print("Updated resources for profile '\(name)': \(cpus) CPUs, \(memory) MiB memory.")
            } else {
                print("Profile '\(name)' already uses \(cpus) CPUs and \(memory) MiB memory.")
            }
            return
        }
        if action == "create" {
            let options = try ProfileOptions(arguments.dropFirst(2), forBundledGuest: false)
            guard let image = options.image else { throw DockError(usage) }
            try lease.create(try options.profile(image: image))
            return
        }
        guard let existingProfile = try lease.loadIfPresent() else {
            let hint = name == "default" ? "Run containerdock init first." : "Create the named profile first."
            throw DockError("Profile has not been initialized. " + hint)
        }
        switch action {
        case "start":
            let hasName = arguments.count > 1 && !arguments[1].hasPrefix("-")
            let options = try ProfileOptions(arguments.dropFirst(hasName ? 2 : 1), forBundledGuest: true)
            log.write("Starting containerdock profile '\(name)'")
            if options.cpuCount != nil || options.memoryMiB != nil {
                let cpus = options.cpuCount ?? existingProfile.cpuCount
                let memory = options.memoryMiB ?? existingProfile.memoryMiB
                if try await backend.updateResources(lease, profileName: name, cpuCount: cpus, memoryMiB: memory) {
                    log.write("Updated resources for profile '\(name)': \(cpus) CPUs, \(memory) MiB memory")
                }
            }
            log.write("Preparing Linux VM with Apple container")
            try await backend.start(lease)
            log.write("Waiting for rootless Docker Engine")
            try await DockerReadiness.wait(socket: lease.store.socket)
            log.write("Connecting containerd socket")
            try await ContainerdRelay.start(lease)
            if let warning = try DockerContext().activate(profile: name, socket: lease.store.socket) {
                log.write(warning, level: "WARN")
            } else {
                log.write("Selected Docker context '\(DockerContext.name(name))'")
            }
            log.write("Profile '\(name)' is ready")
            print("ready")
        case "status":
            let instance = try await backend.status(lease)
            let status = instance?.state ?? "not-created"
            log.write("Profile '\(name)': \(status)")
            if let instance {
                log.write("VM: \(instance.cpus) CPUs, \(ByteCountFormatter.string(fromByteCount: Int64(clamping: instance.memory), countStyle: .binary)) memory")
            }
            if status == "running" {
                log.write("Runtime: rootless Docker on Apple container (linux/arm64)")
                log.write("Docker endpoint: unix://\(lease.store.socket.path)")
                log.write("containerd endpoint: \(lease.store.containerdSocket.path)")
            }
            print(status)
        case "endpoint":
            print(runtime == "containerd" ? lease.store.containerdSocket.path : "unix://" + lease.store.socket.path)
        case "stop":
            log.write("Stopping containerdock profile '\(name)'")
            try await backend.stop(lease)
            log.write("Closing containerd socket")
            try await ContainerdRelay.stop(lease)
            log.write("Releasing Docker context")
            try DockerContext().deactivate(profile: name, socket: lease.store.socket)
            log.write("Profile '\(name)' is stopped")
        case "update":
            let result = try await backend.updateRuntime(lease, profileName: name) { message, level in
                log.write(message, level: level, context: "docker")
            }
            if result.updated {
                print(RuntimeUpdatePlan.formatVersionReport(
                    previous: result.previousVersion,
                    current: result.currentVersion
                ))
            }
        default: throw DockError(usage)
        }
    }

    struct ProfileOptions {
        var image: String?
        var mount: URL?
        var readOnly = true
        var ports: [UInt16: UInt16] = [:]
        var cpuCount: Int?
        var memoryMiB: Int?

        init(_ options: ArraySlice<String>, forBundledGuest: Bool) throws {
            var iterator = options.makeIterator()
            while let key = iterator.next() {
                guard let value = iterator.next() else { throw DockError(usage) }
                switch key {
                case "-c", "--cpu", "--cpus", "-m", "--memory":
                    guard let number = Int(value), number > 0 else {
                        throw DockError("\(key) requires a positive integer.")
                    }
                    if ["-c", "--cpu", "--cpus"].contains(key), cpuCount == nil {
                        cpuCount = number
                    } else if ["-m", "--memory"].contains(key), memoryMiB == nil {
                        memoryMiB = number
                    } else {
                        throw DockError("Duplicate option: \(key)")
                    }
                case _ where forBundledGuest: throw DockError(Command.usage)
                case "--image" where image == nil: image = value
                case "--mount-ro", "--mount-rw":
                    var directory: ObjCBool = false
                    guard mount == nil, value.hasPrefix("/"), FileManager.default.fileExists(atPath: value, isDirectory: &directory), directory.boolValue else { throw DockError("Expected one existing absolute directory.") }
                    mount = URL(fileURLWithPath: value)
                    readOnly = key == "--mount-ro"
                case "--publish":
                    let values = value.split(separator: ":", omittingEmptySubsequences: false)
                    guard values.count == 2, let host = UInt16(values[0]), let guest = UInt16(values[1]), host > 0, guest > 0, ports[host] == nil else { throw DockError("Expected distinct nonzero HOST:GUEST ports.") }
                    ports[host] = guest
                default: throw DockError(usage)
                }
            }
        }

        func profile(image: String) throws -> Profile {
            let profile = try Profile(image: image, mount: mount, readOnly: readOnly, ports: ports,
                                      cpuCount: cpuCount ?? Profile.defaultCPUCount,
                                      memoryMiB: memoryMiB ?? Profile.defaultMemoryMiB)
            if cpuCount != nil || memoryMiB != nil {
                try AppleBackend.validateResources(cpuCount: profile.cpuCount, memoryMiB: profile.memoryMiB)
            }
            return profile
        }
    }
}
