import CryptoKit
import Darwin
import Foundation

public struct DockerContext: Sendable {
    private struct Selection: Codable {
        var previous: String?
        let host: String
    }

    private let directory: URL
    private let environment: [String: String]
    private var config: URL { directory.appendingPathComponent("config.json").resolvingSymlinksInPath() }
    private var history: URL { directory.appendingPathComponent(".containerdock-selections.json") }

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.environment = environment
        if let path = environment["DOCKER_CONFIG"], !path.isEmpty {
            directory = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        } else {
            directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".docker")
        }
    }

    @discardableResult
    public func activate(profile: String, socket: URL) throws -> String? {
        let name = Self.name(profile)
        let host = "unix://" + socket.path
        return try locked {
            try register(name: name, profile: profile, host: host)
            for key in ["DOCKER_CONTEXT", "DOCKER_HOST"] where !(environment[key] ?? "").isEmpty {
                return "\(key) overrides the Docker context. Unset it to select \(name) with containerdock start."
            }

            let snapshot = try read(config)
            var settings = try object(snapshot)
            let current = try currentContext(settings)
            if current == name { return nil }

            var selections = try loadHistory()
            // An already active profile may be selected again after switching to a different profile.
            remove(name, from: &selections)
            selections[name] = Selection(previous: current, host: host)
            try saveHistory(selections)
            settings["currentContext"] = name
            try writeConfig(settings, replacing: snapshot)
            return nil
        }
    }

    public func deactivate(profile: String, socket: URL) throws {
        guard try read(history) != nil else { return }
        let name = Self.name(profile)
        try locked {
            var selections = try loadHistory()
            guard let selection = selections[name], selection.host == "unix://" + socket.path else { return }
            let snapshot = try read(config)
            var settings = try object(snapshot)
            if try currentContext(settings) == name {
                settings["currentContext"] = selection.previous
                try writeConfig(settings, replacing: snapshot)
            }
            remove(name, from: &selections)
            try saveHistory(selections)
        }
    }

    package func selectedProfile(root: URL? = nil) throws -> ProfileStore {
        let name: String
        let hostOverride: String?
        if let context = environment["DOCKER_CONTEXT"], !context.isEmpty {
            name = context
            hostOverride = nil
        } else if let host = environment["DOCKER_HOST"], !host.isEmpty {
            guard host.hasPrefix("unix:///") else {
                throw DockError("DOCKER_HOST must identify a containerdock profile's Unix socket.")
            }
            let socket = URL(fileURLWithPath: String(host.dropFirst("unix://".count)))
            name = Self.name(socket.deletingLastPathComponent().lastPathComponent)
            hostOverride = host
        } else {
            name = try currentContext(object(read(config))) ?? "default"
            hostOverride = nil
        }

        let data = try object(read(metadataURL(name)))
        guard let owner = (data["Metadata"] as? [String: Any])?["ContainerDockProfile"] as? String,
              Self.name(owner) == name else {
            throw DockError("Docker context '\(name)' has no containerdock profile. Select one with containerdock start.")
        }
        let store = try ProfileStore(name: owner, root: root)
        let expected = "unix://" + store.socket.path
        guard hostOverride == nil || hostOverride == expected,
              Self.matches(data, name: name, profile: owner, host: expected) else {
            throw DockError("The selected Docker endpoint does not match containerdock profile '\(owner)'.")
        }
        return store
    }

    package static func name(_ profile: String) -> String {
        profile == "default" ? "containerdock" : "containerdock-" + profile
    }

    private func remove(_ name: String, from selections: inout [String: Selection]) {
        guard let removed = selections.removeValue(forKey: name) else { return }
        // Stopping a non-selected profile must not restore it when the selected profile later stops.
        for key in Array(selections.keys) where selections[key]?.previous == name {
            selections[key]?.previous = removed.previous
        }
    }

    private func locked<T>(_ action: () throws -> T) throws -> T {
        try makeDirectory(directory)
        let path = directory.appendingPathComponent(".containerdock-context.lock").path
        let owner = try OwnedDescriptor(adopting: open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600))
        return try owner.withDescriptor { descriptor in
            while flock(descriptor, LOCK_EX) != 0 {
                if errno != EINTR { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            }
            return try action()
        }
    }

    private func metadataURL(_ name: String) -> URL {
        let digest = SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("contexts/meta").appendingPathComponent(digest).appendingPathComponent("meta.json")
    }

    private func register(name: String, profile: String, host: String) throws {
        let path = metadataURL(name)
        let expected: [String: Any] = [
            "Name": name,
            "Metadata": ["Description": "ContainerDock profile " + profile, "ContainerDockProfile": profile],
            "Endpoints": ["docker": ["Host": host, "SkipTLSVerify": false] as [String: Any]],
        ]
        if try read(path) == nil {
            try makeDirectory(path.deletingLastPathComponent())
            let data = try JSONSerialization.data(withJSONObject: expected, options: [.sortedKeys])
            // A hard link publishes a complete file and refuses to replace concurrent context creation.
            try publish(data, at: path, replace: false)
        }
        guard try Self.matches(object(read(path)), name: name, profile: profile, host: host) else {
            throw DockError("Docker context '\(name)' already exists with another owner or endpoint.")
        }
    }

    private static func matches(_ existing: [String: Any], name: String, profile: String, host: String) -> Bool {
        let metadata = existing["Metadata"] as? [String: Any]
        let endpoints = existing["Endpoints"] as? [String: Any]
        let endpoint = endpoints?["docker"] as? [String: Any]
        return existing["Name"] as? String == name
            && metadata?["ContainerDockProfile"] as? String == profile
            && endpoint?["Host"] as? String == host
    }

    private func makeDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    private func read(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    private func object(_ data: Data?) throws -> [String: Any] {
        guard let data else { return [:] }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DockError("Expected a Docker configuration JSON object.")
        }
        return object
    }

    private func currentContext(_ settings: [String: Any]) throws -> String? {
        guard let current = settings["currentContext"] else { return nil }
        guard let name = current as? String else { throw DockError("Docker currentContext must be a string.") }
        return name
    }

    private func loadHistory() throws -> [String: Selection] {
        guard let data = try read(history) else { return [:] }
        return try JSONDecoder().decode([String: Selection].self, from: data)
    }

    private func saveHistory(_ selections: [String: Selection]) throws {
        try publish(JSONEncoder().encode(selections), at: history, replace: true)
    }

    private func writeConfig(_ settings: [String: Any], replacing original: Data?) throws {
        let destination = config
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try publish(data, at: destination, replace: original != nil) {
            guard try read(destination) == original else {
                throw DockError("Docker configuration changed during context selection. Retry the operation.")
            }
        }
    }

    private func publish(_ data: Data, at path: URL, replace: Bool, beforeCommit: () throws -> Void = {}) throws {
        let temporary = path.deletingLastPathComponent().appendingPathComponent(".containerdock-" + UUID().uuidString)
        let owner = try OwnedDescriptor(adopting: open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600))
        defer { unlink(temporary.path) }
        let handle = owner.intoFileHandle()
        try handle.write(contentsOf: data)
        try handle.close()
        try beforeCommit()
        let result = replace ? rename(temporary.path, path.path) : link(temporary.path, path.path)
        if result != 0 { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }
}
