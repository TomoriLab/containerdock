#!/usr/bin/env python3
"""Update the containerdock formula from a verified GitHub source archive."""

import argparse
import hashlib
import re
import sys
import tarfile
from pathlib import Path


GUEST = "Sources/ContainerDockCLI/Resources/containerdock-guest-arm64.oci.tar"
MANIFEST = "Package.swift"
SOURCE = "https://codeload.github.com/TomoriLab/containerdock/tar.gz/"
HEX256 = r"[0-9a-f]{64}"
APPLE_CONTAINER_PIN = re.compile(
    r'\.package\(\s*url:\s*"https://github\.com/apple/container\.git",\s*exact:\s*"((?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*))"\s*\)'
)


def sha256(stream):
    digest = hashlib.sha256()
    while chunk := stream.read(1024 * 1024):
        digest.update(chunk)
    return digest.hexdigest()


def version_key(version):
    number = r"(0|[1-9][0-9]*)"
    match = re.fullmatch(
        rf"{number}\.{number}\.{number}(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?",
        version,
    )
    if not match:
        raise ValueError(f"Invalid release version: {version!r}")
    major, minor, patch, prerelease = match.groups()
    identifiers = []
    for item in prerelease.split(".") if prerelease else []:
        if item.isdecimal() and item != str(int(item)):
            raise ValueError(f"Numeric prerelease identifiers cannot have leading zeros: {item!r}")
        # SemVer sorts numeric identifiers before all nonnumeric identifiers.
        identifiers.append((0, int(item)) if item.isdecimal() else (1, item))
    return int(major), int(minor), int(patch), prerelease is None, identifiers


def unique_field(text, pattern):
    matches = list(re.finditer(pattern, text, flags=re.MULTILINE))
    if len(matches) != 1:
        raise ValueError(f"Expected exactly one formula field matching {pattern!r}")
    return matches[0]


def update(formula, tag, commit, archive, guest_oid):
    version = tag.removeprefix("v")
    desired = version_key(version)
    if not re.fullmatch(r"[0-9a-f]{40}", commit) or not re.fullmatch(HEX256, guest_oid):
        raise ValueError("Expected a full Git commit ID and a SHA-256 guest object ID")
    original = formula.read_text()
    version_pattern = r'^  version "([^"\n]+)"$'
    current = version_key(unique_field(original, version_pattern)[1])
    if current > desired:
        print(f"Skipping older version {version}")
        return

    guest_member = f"containerdock-{commit}/{GUEST}"
    manifest_member = f"containerdock-{commit}/{MANIFEST}"
    guest_count = 0
    manifest_count = 0
    apple_container_version = None
    with tarfile.open(archive, mode="r|gz") as source:
        for member in source:
            if member.name == guest_member:
                guest_count += 1
                if guest_count != 1 or not member.isfile():
                    raise ValueError("Invalid or duplicate bundled guest archive")
                with source.extractfile(member) as guest:
                    if sha256(guest) != guest_oid:
                        raise ValueError("Bundled guest digest does not match the release's Git LFS object ID")
            elif member.name == manifest_member:
                manifest_count += 1
                if manifest_count != 1 or not member.isfile():
                    raise ValueError("Invalid or duplicate Package.swift in release archive")
                with source.extractfile(member) as manifest:
                    text = manifest.read().decode("utf-8")
                    matches = list(APPLE_CONTAINER_PIN.finditer(text))
                    if len(matches) != 1:
                        raise ValueError("Expected exactly one pinned apple/container version in Package.swift")
                    apple_container_version = matches[0][1]
    if guest_count != 1:
        raise ValueError(f"Missing guest archive in release commit {commit}")
    if manifest_count != 1 or apple_container_version is None:
        raise ValueError(f"Missing Package.swift in release commit {commit}")
    with archive.open("rb") as source:
        archive_digest = sha256(source)

    result = original
    for pattern, value in [
        (version_pattern, version),
        (rf'^  url "({re.escape(SOURCE)}[0-9a-f]{{40}})"$', SOURCE + commit),
        (rf'^  sha256 "({HEX256})"$', archive_digest),
        (r'Apple container service ((?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*))\.', apple_container_version),
        (rf'^    assert_equal "({HEX256})", archive\.sha256$', guest_oid),
    ]:
        match = unique_field(result, pattern)
        result = result[:match.start(1)] + value + result[match.end(1):]
    if result == original:
        print(f"Formula already matches {version}")
        return
    if current == desired:
        raise ValueError(f"Version {version} is already published with different release data")
    formula.write_text(result)
    print(f"Updated formula to {version}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--formula", type=Path, required=True)
    parser.add_argument("--tag", required=True)
    parser.add_argument("--commit", required=True)
    parser.add_argument("--archive", type=Path, required=True)
    parser.add_argument("--guest-oid", required=True)
    args = parser.parse_args()
    try:
        update(args.formula, args.tag, args.commit, args.archive, args.guest_oid)
    except (OSError, ValueError, tarfile.TarError) as error:
        sys.exit(str(error))
