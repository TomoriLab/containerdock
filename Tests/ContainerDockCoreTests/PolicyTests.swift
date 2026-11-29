import CryptoKit
import Foundation
import Testing
@testable import ContainerDockCore

@Test func verifiesManagedPolicyAndRefusesExpiredOrUnsignedPolicy() throws {
    let key = Curve25519.Signing.PrivateKey()
    let image = "localhost/test@sha256:" + String(repeating: "a", count: 64)
    let payload = Data("""
    {"expires":"2030-01-01T00:00:00Z","images":["\(image)"],"shares":[],"hostPorts":[]}
    """.utf8)
    let signature = try key.signature(for: payload)
    let policy = try ManagedPolicy.verify(payload: payload, signature: signature, key: key.publicKey.rawRepresentation)
    let profile = try Profile(image: image, mount: nil, readOnly: true, ports: [:])
    try policy.authorize(profile, now: Date(timeIntervalSince1970: 1))
    #expect(throws: DockError.self) { try policy.authorize(profile, now: Date(timeIntervalSince1970: 2_000_000_000)) }
    #expect(throws: DockError.self) {
        try ManagedPolicy.verify(payload: payload + Data(" ".utf8), signature: signature, key: key.publicKey.rawRepresentation)
    }
    let forbidden = try Profile(image: image, mount: nil, readOnly: true, ports: [8080: 80])
    #expect(throws: DockError.self) { try policy.authorize(forbidden, now: Date(timeIntervalSince1970: 1)) }
}
