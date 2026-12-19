import Darwin
import Foundation

public enum DockerReadiness {
    package struct ContainerSummary: Decodable, Sendable {
        package let image: String
        private let id: String
        private let names: [String]
        package var name: String { names.first.map { String($0.drop(while: { $0 == "/" })) } ?? "" }

        enum CodingKeys: String, CodingKey {
            case id = "Id", image = "Image", names = "Names"
        }

        fileprivate var identifier: String { id }
    }

    package static func runningContainers(socket: URL) async throws -> [String: ContainerSummary] {
        let path = Array(socket.path.utf8CString)
        guard path.count <= MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            throw DockError("Docker socket path exceeds the macOS Unix socket length limit.")
        }
        return try await Task.detached {
            let data = try request("/containers/json", path: path, deadline: .now + .seconds(2))
            let summaries = try JSONDecoder().decode([ContainerSummary].self, from: data)
            return Dictionary(summaries.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
        }.value
    }

    private struct EngineInfo: Decodable {
        let securityOptions: [String]

        enum CodingKeys: String, CodingKey {
            case securityOptions = "SecurityOptions"
        }
    }

    private struct EngineVersion: Decodable {
        let version: String
        let apiVersion: String

        enum CodingKeys: String, CodingKey {
            case version = "Version"
            case apiVersion = "ApiVersion"
        }
    }

    package static func serverVersion(socket: URL) async throws -> String {
        let path = Array(socket.path.utf8CString)
        guard path.count <= MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            throw DockError("Docker socket path exceeds the macOS Unix socket length limit.")
        }
        return try await Task.detached {
            let data = try request("/version", path: path, deadline: .now + .seconds(2))
            let version = try JSONDecoder().decode(EngineVersion.self, from: data)
            guard !version.version.isEmpty else {
                throw DockError("Docker version response was incomplete.")
            }
            return version.version
        }.value
    }

    public static func wait(socket: URL) async throws {
        let path = Array(socket.path.utf8CString)
        guard path.count <= MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            throw DockError("Docker socket path exceeds the macOS Unix socket length limit.")
        }

        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(60)
        var lastError = "Docker did not respond."
        while clock.now < deadline {
            try Task.checkCancellation()
            let attemptDeadline = min(deadline, clock.now + .seconds(2))
            let info: EngineInfo
            do {
                info = try await withCheckedThrowingContinuation { continuation in
                    DispatchQueue.global(qos: .utility).async {
                        continuation.resume(with: Result {
                            let ping = try request("/_ping", path: path, deadline: attemptDeadline)
                            guard ping == Data("OK".utf8) else { throw DockError("Docker ping response was invalid.") }
                            let version = try JSONDecoder().decode(EngineVersion.self, from: request("/version", path: path, deadline: attemptDeadline))
                            guard !version.version.isEmpty, !version.apiVersion.isEmpty else {
                                throw DockError("Docker version response was incomplete.")
                            }
                            return try JSONDecoder().decode(EngineInfo.self, from: request("/info", path: path, deadline: attemptDeadline))
                        })
                    }
                }
            } catch {
                lastError = String(describing: error)
                try await clock.sleep(until: min(deadline, clock.now + .milliseconds(250)))
                continue
            }

            try Task.checkCancellation()
            guard info.securityOptions.contains(where: { $0.split(separator: ",").contains("name=rootless") }) else {
                throw DockError("The Docker daemon does not report rootless mode.")
            }
            return
        }
        throw DockError("Docker readiness timed out: " + lastError)
    }

    private static func request(_ endpoint: String, path: [CChar], deadline: ContinuousClock.Instant) throws -> Data {
        let socket = try OwnedDescriptor(adopting: Darwin.socket(AF_UNIX, SOCK_STREAM, 0))
        return try socket.withDescriptor { descriptor in
            try request(endpoint, path: path, deadline: deadline, descriptor: descriptor)
        }
    }

    private static func request(_ endpoint: String, path: [CChar], deadline: ContinuousClock.Instant, descriptor: Int32) throws -> Data {
        var enabled: Int32 = 1
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0,
              fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled))) == 0 else {
            throw systemError()
        }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.map { UInt8(bitPattern: $0) }) }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if connected != 0 {
            guard errno == EINPROGRESS else { throw systemError() }
            try awaitEvents(POLLOUT, descriptor: descriptor, deadline: deadline)
            var socketError: Int32 = 0
            var length = socklen_t(MemoryLayout.size(ofValue: socketError))
            guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &socketError, &length) == 0 else { throw systemError() }
            guard socketError == 0 else { throw systemError(socketError) }
        }

        // HTTP/1.0 permits a close-delimited response without implementing chunked transfer encoding.
        let request = Data("GET \(endpoint) HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n".utf8)
        try request.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                try awaitEvents(POLLOUT, descriptor: descriptor, deadline: deadline)
                let count = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard count > 0 else { throw systemError() }
                offset += count
            }
        }

        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while response.count <= 2 * 1024 * 1024 {
            try awaitEvents(POLLIN, descriptor: descriptor, deadline: deadline)
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count >= 0 else { throw systemError() }
            if count == 0 { return try decode(response) }
            response.append(contentsOf: buffer.prefix(count))
        }
        throw DockError("Docker response exceeded the size limit.")
    }

    private static func decode(_ response: Data) throws -> Data {
        guard let boundary = response.range(of: Data("\r\n\r\n".utf8)),
              let header = String(data: response[..<boundary.lowerBound], encoding: .utf8) else {
            throw DockError("Docker returned incomplete HTTP headers.")
        }
        let lines = header.components(separatedBy: "\r\n")
        let status = lines[0].split(separator: " ")
        guard status.count >= 2, ["HTTP/1.0", "HTTP/1.1"].contains(status[0]), status[1] == "200" else {
            throw DockError("Docker request failed: " + String(lines[0].prefix(100)))
        }

        let body = response[boundary.upperBound...]
        for line in lines.dropFirst() {
            let fields = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard fields.count == 2 else { throw DockError("Malformed Docker HTTP header.") }
            switch fields[0].lowercased() {
            case "transfer-encoding":
                throw DockError("Unexpected transfer encoding in Docker HTTP/1.0 response.")
            case "content-length":
                guard Int(fields[1].trimmingCharacters(in: .whitespaces)) == body.count else {
                    throw DockError("Docker response length mismatch.")
                }
            default: continue
            }
        }
        return body
    }

    private static func awaitEvents(_ events: Int32, descriptor: Int32, deadline: ContinuousClock.Instant) throws {
        var polling = pollfd(fd: descriptor, events: Int16(events), revents: 0)
        while true {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { throw DockError("Docker socket request timed out.") }
            let parts = remaining.components
            let milliseconds = Int32(max(1, parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000))
            let result = Darwin.poll(&polling, 1, milliseconds)
            if result > 0 { return }
            if result == 0 || errno == EINTR { continue }
            throw systemError()
        }
    }

    private static func systemError(_ code: Int32 = errno) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}
