import ContainerDockApple
import ContainerDockCore
import CryptoKit
import Foundation

enum DefaultGuest {
    static let reference = "localhost/containerdock/guest:debian13-2@sha256:2e02c435c4c529fdfe2bbb56f46b7353b98ff7f89080c37944082062746bfb9c"
    private static let checksum = "6a7ab7ea2e63986e3e40c87f88d782956b5ac3fe2536ed01e725f263e8076cf7"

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
