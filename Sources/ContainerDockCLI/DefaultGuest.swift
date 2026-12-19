import ContainerDockApple
import ContainerDockCore
import CryptoKit
import Foundation

enum DefaultGuest {
    static let reference = "localhost/containerdock/guest:debian13-3@sha256:bcbb12dbaab5a97377bde4479fa671e044f26a4b8a30acfc41369ad706c9c223"
    private static let checksum = "d2b5d099a2e3570e60c9ec46a28fafbe933b8553cbe06d863064cc9e44f2e09f"

    static func install(using backend: borrowing AppleBackend) async throws -> String {
        guard let archive = Bundle.module.url(forResource: "containerdock-guest-arm64.oci", withExtension: "tar") else {
            throw DockError("The bundled Linux guest archive is missing.")
        }
        let data = try Data(contentsOf: archive, options: .alwaysMapped)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == checksum else {
            throw DockError("The bundled Linux guest archive failed SHA-256 verification.")
        }
        let references = try await backend.importGuest(at: archive.path)
        guard references == [reference] else {
            throw DockError("The Apple image service returned an unexpected reference for the bundled Linux guest.")
        }
        return reference
    }
}
