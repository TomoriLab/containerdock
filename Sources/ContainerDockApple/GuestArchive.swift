import ContainerAPIClient
import ContainerDockCore
import Foundation

extension AppleBackend {
    public func importGuest(at path: String) async throws -> [String] {
        let result = try await ClientImage.load(from: path)
        guard result.rejectedMembers.isEmpty else {
            throw DockError("The Apple image service rejected archive members. Do not use this archive.")
        }
        return result.images.map { $0.reference + "@" + $0.digest }
    }
}
