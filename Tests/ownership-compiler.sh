#!/bin/sh
set -eu
# SwiftPM places modules in different directories depending on the selected build system.
binary_directory=${1:?Pass the directory reported by swift build --show-bin-path.}
module_directory=$binary_directory
if [ -d "$binary_directory/Modules" ]; then module_directory=$binary_directory/Modules; fi
temporary=$(mktemp -d)
trap 'rm -rf "$temporary"' EXIT
cat > "$temporary/Invalid.swift" <<'SWIFT'
import ContainerDockCore

func transferTwice(_ socket: consuming OwnedDescriptor) {
    _ = socket.intoFileHandle()
    _ = socket.intoFileHandle()
}

func releaseAndRead(_ profile: consuming LockedProfile) throws {
    _ = consume profile
    _ = try profile.load()
}
SWIFT
if swiftc -emit-sil -package-name containerdock -target arm64-apple-macosx26.0 \
    -I "$module_directory" "$temporary/Invalid.swift" -o /dev/null > "$temporary/diagnostics" 2>&1; then
    echo "Invalid ownership operations unexpectedly compiled." >&2
    exit 1
fi
grep -F "'socket' consumed more than once" "$temporary/diagnostics"
grep -F "'profile' used after consume" "$temporary/diagnostics"
