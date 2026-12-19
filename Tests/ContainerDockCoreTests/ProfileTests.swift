import Foundation
import Testing
@testable import ContainerDockCore

@Test func profileRoundTripAndExclusiveCreation() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try ProfileStore(name: "sample", root: root)
    let image = "example.invalid/guest@sha256:" + String(repeating: "1", count: 64)
    let profile = try Profile(image: image, mount: nil, readOnly: true, ports: [:], cpuCount: 2, memoryMiB: 3072)
    let lease = try store.lock()
    try lease.create(profile)
    let stored = try lease.load()
    #expect(stored.id == profile.id)
    #expect(stored.cpuCount == 2)
    #expect(stored.memoryMiB == 3072)
    #expect(store.rootfs == store.directory.appendingPathComponent("rootfs.ext4"))
    #expect(throws: DockError.self) { try lease.create(profile) }
    #expect(throws: DockError.self) { _ = try store.lock() }
    _ = consume lease
    let next = try store.lock()
    #expect(try next.load().id == profile.id)
}

@Test func rejectsPathTraversalAndMutableImage() {
    #expect(throws: DockError.self) { try ProfileStore(name: "../other") }
    #expect(throws: DockError.self) { try Profile(image: "guest:latest", mount: nil, readOnly: true, ports: [:]) }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    #expect(!ProfileStore.exists(name: "missing", root: root))
    #expect(!FileManager.default.fileExists(atPath: root.path))
}

@Test func legacyProfileUsesOriginalVMSizeAndRetainsIdentityAfterResize() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try ProfileStore(name: "legacy", root: root)
    let lease = try store.lock()
    let metadata = store.directory.appendingPathComponent("profile.json")
    let image = "guest@sha256:" + String(repeating: "a", count: 64)
    let original = #"{"id":"cd-legacy","image":"\#(image)","readOnly":true,"ports":[]}"#
    try Data(original.utf8).write(to: metadata)
    #expect(try lease.load().cpuCount == 4)
    #expect(try lease.load().memoryMiB == 4096)

    try lease.updateResources(cpuCount: 3, memoryMiB: nil)
    #expect(try lease.load().memoryMiB == 4096)
    #expect(throws: DockError.self) { try lease.updateResources(cpuCount: 0, memoryMiB: 1024) }
    #expect(throws: DockError.self) { try lease.updateResources(cpuCount: nil, memoryMiB: Int.max) }
    #expect(try lease.load().memoryMiB == 4096)
    try lease.updateResources(cpuCount: nil, memoryMiB: 2048)
    let updated = try lease.load()
    #expect(updated.cpuCount == 3)
    #expect(updated.memoryMiB == 2048)
    #expect(updated.id == "cd-legacy")
    #expect(updated.image == image)
}
