import Darwin
import Foundation

/// Each acquired descriptor has a single owner, including on a throwing path.
package struct OwnedDescriptor: ~Copyable {
    private let value: Int32

    package init(adopting descriptor: Int32) throws {
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        value = descriptor
    }

    package borrowing func withDescriptor<Result>(_ body: (Int32) throws -> Result) rethrows -> Result {
        try withExtendedLifetime(self) { try body(value) }
    }

    package consuming func intoFileHandle() -> FileHandle {
        let handle = FileHandle(fileDescriptor: value, closeOnDealloc: true)
        discard self
        return handle
    }

    deinit { Darwin.close(value) }
}
