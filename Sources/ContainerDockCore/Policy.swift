import CryptoKit
import Darwin
import Foundation

public struct ManagedPolicy: Codable {
    public struct Share: Codable {
        public let directory: String
        public let writable: Bool
    }

    public let expires: Date
    public let images: Set<String>
    public let shares: [Share]
    public let hostPorts: Set<UInt16>

    public static func verify(payload: Data, signature: Data, key: Data) throws -> Self {
        let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: key)
        guard publicKey.isValidSignature(signature, for: payload) else { throw DockError("Invalid managed policy signature.") }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Self.self, from: payload)
    }

    public func authorize(_ profile: Profile, now: Date = Date()) throws {
        guard now < expires, images.contains(profile.image), Set(profile.ports.keys).isSubset(of: hostPorts) else {
            throw DockError("Managed policy expired or does not authorize this image or port.")
        }
        if let mount = profile.mount {
            guard shares.contains(where: { $0.directory == mount.path && (profile.readOnly || $0.writable) }) else {
                throw DockError("Managed policy does not allow this mount.")
            }
        }
    }
}

public func authorizeStart(_ profile: Profile, store: ProfileStore) throws {
    if let mount = profile.mount {
        let canonical = mount.resolvingSymlinksInPath().standardizedFileURL
        let privateDirectory = store.directory.deletingLastPathComponent().path
        let path = canonical.path
        var isDirectory: ObjCBool = false
        guard path == mount.path, path != "/", path != privateDirectory,
              !privateDirectory.hasPrefix(path + "/"), !path.hasPrefix(privateDirectory + "/"),
              FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw DockError("Shared path changed, is missing, or overlaps private runtime state.")
        }
    }
    let managed = URL(fileURLWithPath: "/Library/Application Support/containerdock/managed")
    var info = stat()
    if lstat(managed.path, &info) != 0 {
        if errno == ENOENT { return }
        throw POSIXError(.init(rawValue: errno) ?? .EIO)
    }
    guard info.st_uid == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o022 == 0 else {
        throw DockError("Managed policy directory must be protected and owned by root.")
    }
    func readProtected(_ name: String) throws -> Data {
        let owner = try OwnedDescriptor(adopting: open(managed.appendingPathComponent(name).path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC))
        try owner.withDescriptor { descriptor in
            var attributes = stat()
            guard fstat(descriptor, &attributes) == 0, attributes.st_uid == 0,
                  attributes.st_mode & S_IFMT == S_IFREG, attributes.st_mode & 0o022 == 0 else {
                throw DockError("Insecure managed policy file: " + name)
            }
        }
        let handle = owner.intoFileHandle()
        return try handle.readToEnd() ?? Data()
    }
    let policy = try ManagedPolicy.verify(payload: readProtected("policy.json"), signature: readProtected("policy.sig"), key: readProtected("public.key"))
    try policy.authorize(profile)
}
