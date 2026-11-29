import ContainerAPIClient
import ContainerDockCore
import Darwin
import Foundation

/// The worker outlives the launching CLI and uses the existing profile disk and VM.
package enum ContainerdRelay {
    private static let identifierKey = "CONTAINERDOCK_RELAY_INSTANCE"

    package static func start(_ lease: borrowing LockedProfile) async throws {
        let store = lease.store
        let id = try lease.load().id
        let worker: Process?
        if try workerIsActive(store) {
            worker = nil
        } else {
            guard let executable = Bundle.main.executableURL else { throw DockError("Cannot locate the relay executable.") }
            let process = Process()
            process.executableURL = executable
            process.arguments = ["__containerd-relay", store.directory.lastPathComponent]
            process.environment = ProcessInfo.processInfo.environment.merging([identifierKey: id]) { _, id in id }
            process.currentDirectoryURL = URL(fileURLWithPath: "/")
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            let log = try openHandle(store.directory.appendingPathComponent("containerd-relay.log"), flags: O_WRONLY | O_CREAT | O_TRUNC)
            defer { try? log.close() }
            process.standardError = log
            try process.run()
            worker = process
        }
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if let worker, !worker.isRunning {
                throw DockError("The containerd relay exited; see \(store.directory.path)/containerd-relay.log.")
            }
            if try await grpcResponds(store.containerdSocket) { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw DockError("The containerd server did not answer the HTTP/2 handshake at \(store.containerdSocket.path).")
    }

    package static func stop(_ lease: borrowing LockedProfile) async throws {
        let store = lease.store
        // Removing this profile's endpoint asks its worker to retire without signalling a saved PID.
        try removeSocket(store.containerdSocket)
        let deadline = ContinuousClock.now + .seconds(5)
        while try workerIsActive(store) {
            guard ContinuousClock.now < deadline else { throw DockError("The containerd relay did not stop.") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    package static func serve(profile name: String) async throws {
        let store = try ProfileStore(name: name)
        guard let id = ProcessInfo.processInfo.environment[identifierKey] else { throw DockError("Missing relay instance.") }
        let lock = try openHandle(store.directory.appendingPathComponent("containerd-relay.lock"), flags: O_CREAT | O_RDWR)
        defer { try? lock.close() }
        guard flock(lock.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else { throw DockError("Another relay owns this profile.") }
        let guest = try await ContainerClient().get(id: id)
        guard guest.id == id, guest.status == .running, guest.configuration.labels["io.containerdock.profile"] == id,
              guest.configuration.publishedSockets.contains(where: { $0.hostPath.string == store.socket.path }) else {
            throw DockError("The running VM does not own the Docker socket for this profile.")
        }
        let dockerIdentity = try socketIdentity(store.socket)
        try removeSocket(store.containerdSocket)
        let listener = try unixSocket()
        defer { try? listener.close() }
        let result = try withAddress(store.containerdSocket) {
            Darwin.bind(listener.fileDescriptor, $0, $1)
        }
        guard result == 0 else { throw systemError() }
        let identity = try socketIdentity(store.containerdSocket)
        defer {
            if (try? socketIdentity(store.containerdSocket)) == identity { try? removeSocket(store.containerdSocket) }
        }
        guard chmod(store.containerdSocket.path, 0o600) == 0, listen(listener.fileDescriptor, 64) == 0 else { throw systemError() }
        signal(SIGHUP, SIG_IGN)
        signal(SIGPIPE, SIG_IGN)
        let streams = StreamWorkers()
        while (try? socketIdentity(store.socket)) == dockerIdentity, (try? socketIdentity(store.containerdSocket)) == identity {
            if let connection = try await acceptConnection(listener) {
                do { try await streams.accept(connection, id: id) }
                catch { FileHandle.standardError.write(Data("Containerd stream failed: \(error)\n".utf8)) }
            }
        }
        await streams.close()
    }

    package static func stream(id: String) async throws {
        guard ProcessInfo.processInfo.environment[identifierKey] == id else { throw DockError("Missing relay instance.") }
        let io = try ProcessIO.create(tty: false, interactive: true, detach: false)
        let process = try await ContainerClient().createProcess(
            containerId: id, processId: UUID().uuidString.lowercased(),
            configuration: GuestContainerdRelay.configuration(), stdio: io.stdio
        )
        let result = try await io.handleProcess(process: process, log: .init(label: "containerdock.containerd"))
        guard result == 0 else { throw DockError("Guest containerd stream exited with code \(result).") }
    }

    /// ProcessIO binds its handlers to process-global standard streams, so each connection needs its own child.
    private actor StreamWorkers {
        private var connections: [UUID: FileHandle] = [:]

        func accept(_ socket: FileHandle, id: String) throws {
            guard connections.count < 64 else { throw DockError("The containerd relay connection limit was reached.") }
            guard let executable = Bundle.main.executableURL else { throw DockError("Cannot locate the relay executable.") }
            let key = UUID()
            let worker = Process()
            worker.executableURL = executable
            worker.arguments = ["__containerd-stream", id]
            worker.standardInput = socket
            worker.standardOutput = socket
            worker.standardError = FileHandle.standardError
            worker.terminationHandler = { [weak self] _ in
                Task { await self?.finished(key) }
            }
            try worker.run()
            connections[key] = socket
        }

        private func finished(_ key: UUID) {
            guard let socket = connections.removeValue(forKey: key) else { return }
            try? socket.close()
        }

        func close() {
            for socket in connections.values { shutdown(socket.fileDescriptor, SHUT_RDWR) }
        }
    }

    private static func acceptConnection(_ listener: FileHandle) async throws -> FileHandle? {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result {
                    var event = pollfd(fd: listener.fileDescriptor, events: Int16(POLLIN), revents: 0)
                    let ready = poll(&event, 1, 250)
                    if ready == 0 || (ready < 0 && errno == EINTR) { return nil }
                    guard ready > 0 else { throw systemError() }
                    let descriptor = accept(listener.fileDescriptor, nil, nil)
                    if descriptor < 0 && (errno == EINTR || errno == ECONNABORTED) { return nil }
                    return try OwnedDescriptor(adopting: descriptor).intoFileHandle()
                })
            }
        }
    }

    private static func grpcResponds(_ url: URL) async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result {
                    let stream = try unixSocket()
                    defer { try? stream.close() }
                    guard try withAddress(url, { Darwin.connect(stream.fileDescriptor, $0, $1) }) == 0 else { return false }
                    var timeout = timeval(tv_sec: 1, tv_usec: 0)
                    guard setsockopt(stream.fileDescriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0 else { throw systemError() }
                    let request = Array("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".utf8) + [0, 0, 0, 4, 0, 0, 0, 0, 0]
                    guard send(stream.fileDescriptor, request, request.count, 0) == request.count else { return false }
                    var header = [UInt8](repeating: 0, count: 9)
                    let count = recv(stream.fileDescriptor, &header, header.count, MSG_WAITALL)
                    return count == 9 && header[3] == 4 && header[4] == 0 && header[5...8].allSatisfy { $0 == 0 }
                })
            }
        }
    }

    private static func workerIsActive(_ store: ProfileStore) throws -> Bool {
        let file = try openHandle(store.directory.appendingPathComponent("containerd-relay.lock"), flags: O_CREAT | O_RDWR)
        defer { try? file.close() }
        if flock(file.fileDescriptor, LOCK_EX | LOCK_NB) == 0 { return false }
        guard errno == EWOULDBLOCK else { throw systemError() }
        return true
    }

    private static func socketIdentity(_ url: URL) throws -> ino_t {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw systemError() }
        guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid() else {
            throw DockError("Expected a user-owned Unix socket at \(url.path).")
        }
        return info.st_ino
    }

    private static func removeSocket(_ url: URL) throws {
        do { _ = try socketIdentity(url) }
        catch let error as POSIXError where error.code == .ENOENT { return }
        guard unlink(url.path) == 0 || errno == ENOENT else { throw systemError() }
    }

    private static func openHandle(_ url: URL, flags: Int32) throws -> FileHandle {
        let descriptor = try OwnedDescriptor(adopting: open(url.path, flags | O_NOFOLLOW | O_CLOEXEC, 0o600))
        return descriptor.intoFileHandle()
    }

    private static func unixSocket() throws -> FileHandle {
        let owner = try OwnedDescriptor(adopting: Darwin.socket(AF_UNIX, SOCK_STREAM, 0))
        try owner.withDescriptor { descriptor in
            var enabled: Int32 = 1
            guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled))) == 0 else { throw systemError() }
        }
        return owner.intoFileHandle()
    }

    private static func withAddress<T>(_ url: URL, _ action: (UnsafePointer<sockaddr>, socklen_t) -> T) throws -> T {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let path = Array(url.path.utf8CString)
        guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw DockError("Containerd endpoint exceeds the Unix socket path limit.") }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.map { UInt8(bitPattern: $0) }) }
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { action($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }

    private static func systemError() -> POSIXError { POSIXError(.init(rawValue: errno) ?? .EIO) }
}
