import Darwin
import Foundation

public struct DockError: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}

public struct Profile: Codable, Sendable {
    public static let defaultCPUCount = 4
    public static let defaultMemoryMiB = 4096

    public let id: String
    public let image: String
    public let mount: URL?
    public let readOnly: Bool
    public let ports: [UInt16: UInt16]
    public private(set) var cpuCount: Int
    public private(set) var memoryMiB: Int

    public init(
        image: String, mount: URL?, readOnly: Bool, ports: [UInt16: UInt16],
        cpuCount: Int = Profile.defaultCPUCount, memoryMiB: Int = Profile.defaultMemoryMiB
    ) throws {
        guard let digest = image.components(separatedBy: "@sha256:").last,
              image.hasSuffix("@sha256:" + digest), digest.count == 64,
              digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw DockError("A guest image reference pinned by sha256 digest is required.")
        }
        self.id = "cd-" + UUID().uuidString.lowercased()
        self.image = image
        self.mount = mount?.standardizedFileURL.resolvingSymlinksInPath()
        self.readOnly = readOnly
        self.ports = ports
        self.cpuCount = cpuCount
        self.memoryMiB = memoryMiB
        try validateResources()
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        image = try fields.decode(String.self, forKey: .image)
        mount = try fields.decodeIfPresent(URL.self, forKey: .mount)
        readOnly = try fields.decode(Bool.self, forKey: .readOnly)
        ports = try fields.decode([UInt16: UInt16].self, forKey: .ports)
        cpuCount = try fields.decodeIfPresent(Int.self, forKey: .cpuCount) ?? Self.defaultCPUCount
        memoryMiB = try fields.decodeIfPresent(Int.self, forKey: .memoryMiB) ?? Self.defaultMemoryMiB
        try validateResources()
    }

    private func validateResources() throws {
        guard cpuCount > 0 else { throw DockError("CPU count must be a positive integer.") }
        guard memoryMiB > 0, UInt64(memoryMiB) <= UInt64.max / (1024 * 1024) else {
            throw DockError("Memory must be a positive number of MiB representable in bytes.")
        }
    }

    fileprivate mutating func updateResources(cpuCount: Int, memoryMiB: Int) throws {
        self.cpuCount = cpuCount
        self.memoryMiB = memoryMiB
        try validateResources()
    }
}

public struct ProfileStore {
    public let directory: URL

    public static func exists(name: String, root: URL? = nil) -> Bool {
        guard (1...40).contains(name.utf8.count),
              name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }) else {
            return false
        }
        let base = root ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".containerdock")
        let metadata = base.appendingPathComponent(name).appendingPathComponent("profile.json")
        return FileManager.default.fileExists(atPath: metadata.path)
    }

    public init(name: String, root: URL? = nil) throws {
        guard (1...40).contains(name.utf8.count),
              name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }) else {
            throw DockError("Profile names must use 1–40 lowercase ASCII letters, digits or hyphens.")
        }
        let base = root ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".containerdock")
        self.directory = base.appendingPathComponent(name)
        for path in [base, directory] {
            if mkdir(path.path, 0o700) != 0 && errno != EEXIST { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            var info = stat()
            guard lstat(path.path, &info) == 0, info.st_uid == getuid(),
                  info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0 else {
                throw DockError("Profile directory must be private and owned by the current user: " + path.path)
            }
        }
    }

    public var socket: URL { directory.appendingPathComponent("docker.sock") }
    public var containerdSocket: URL { directory.appendingPathComponent("containerd.sock") }
    public var rootfs: URL { directory.appendingPathComponent("rootfs.ext4") }
    private var metadata: URL { directory.appendingPathComponent("profile.json") }

    package func lock() throws -> LockedProfile {
        let descriptor = try OwnedDescriptor(adopting: open(
            directory.appendingPathComponent("profile.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600
        ))
        try descriptor.withDescriptor { value in
            guard flock(value, LOCK_EX | LOCK_NB) == 0 else { throw DockError("Profile is busy.") }
        }
        return LockedProfile(store: self, descriptor: consume descriptor)
    }

    fileprivate func create(_ profile: Profile) throws {
        guard !FileManager.default.fileExists(atPath: metadata.path) else { throw DockError("Profile already exists.") }
        try save(profile)
    }

    fileprivate func save(_ profile: Profile) throws {
        try JSONEncoder().encode(profile).write(to: metadata, options: .atomic)
    }

    fileprivate func load() throws -> Profile {
        try JSONDecoder().decode(Profile.self, from: Data(contentsOf: metadata))
    }
}

/// The descriptor keeps the cross-process lock held throughout the caller's asynchronous operation.
package struct LockedProfile: ~Copyable {
    package let store: ProfileStore
    private let descriptor: OwnedDescriptor

    fileprivate init(store: ProfileStore, descriptor: consuming OwnedDescriptor) {
        self.store = store
        self.descriptor = consume descriptor
    }

    package borrowing func create(_ profile: Profile) throws { try store.create(profile) }
    package borrowing func load() throws -> Profile { try store.load() }

    package borrowing func updateResources(cpuCount: Int?, memoryMiB: Int?) throws {
        var profile = try load()
        let cpus = cpuCount ?? profile.cpuCount
        let memory = memoryMiB ?? profile.memoryMiB
        guard cpus != profile.cpuCount || memory != profile.memoryMiB else { return }
        try profile.updateResources(cpuCount: cpus, memoryMiB: memory)
        try store.save(profile)
    }

    package borrowing func loadIfPresent() throws -> Profile? {
        do { return try load() }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }
}
