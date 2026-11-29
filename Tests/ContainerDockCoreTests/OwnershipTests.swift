import Darwin
import Foundation
import Testing
@testable import ContainerDockCore

@Test func transferredDescriptorSurvivesItsOriginalOwner() throws {
    var descriptors = [Int32](repeating: -1, count: 2)
    try #require(pipe(&descriptors) == 0)
    let reader = try OwnedDescriptor(adopting: descriptors[0])
    let writer = try OwnedDescriptor(adopting: descriptors[1])
    let handle = writer.intoFileHandle()
    try handle.write(contentsOf: Data([42]))
    try handle.close()

    try reader.withDescriptor { descriptor in
        var byte: UInt8 = 0
        try #require(read(descriptor, &byte, 1) == 1)
        #expect(byte == 42)
        #expect(read(descriptor, &byte, 1) == 0)
    }
}

@Test func throwingReleasesTheProfileLease() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try ProfileStore(name: "leases", root: root)
    func failHoldingLock() throws {
        let lease = try store.lock()
        try withExtendedLifetime(lease) {
            throw DockError("Expected test error.")
        }
    }
    #expect(throws: DockError.self) { try failHoldingLock() }
    _ = try store.lock()
}
