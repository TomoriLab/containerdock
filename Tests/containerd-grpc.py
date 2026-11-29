#!/usr/bin/env python3
"""Exercise the containerd gRPC endpoint with the system HTTP/2 curl on macOS."""

import argparse
import pathlib
import struct
import subprocess
import tempfile


def read_varint(payload, offset):
    number = 0
    for shift in range(0, 64, 7):
        byte = payload[offset]
        offset += 1
        number |= (byte & 0x7F) << shift
        if byte < 128:
            return number, offset
    raise ValueError("Invalid protobuf varint")


def first_string_field(payload):
    # All checked messages place their required string or embedded message in protobuf field 1.
    if payload[:1] != b"\x0a":
        raise ValueError("Missing first protobuf field")
    length, offset = read_varint(payload, 1)
    if length > len(payload) - offset:
        raise ValueError("Truncated protobuf field")
    return payload[offset : offset + length]


def short_string_field(value):
    if len(value) >= 128:
        raise ValueError("Expected a short test identifier")
    return b"\x0a" + bytes([len(value)]) + value


def call(socket, method, payload=b""):
    with tempfile.TemporaryDirectory() as directory:
        headers = pathlib.Path(directory) / "headers"
        result = subprocess.run(
            [
                "/usr/bin/curl", "--silent", "--show-error", "--fail",
                "--noproxy", "*", "--max-time", "10", "--http2-prior-knowledge",
                "--unix-socket", str(socket), "--dump-header", str(headers),
                "--header", "content-type: application/grpc", "--header", "te: trailers",
                "--header", "containerd-namespace: moby", "--data-binary", "@-",
                "http://localhost/" + method,
            ],
            input=struct.pack(">BI", 0, len(payload)) + payload,
            stdout=subprocess.PIPE,
            check=True,
        )
        response_headers = headers.read_text().lower().splitlines()
        if "grpc-status: 0" not in response_headers:
            raise RuntimeError(f"{method} returned {response_headers}")
    body = result.stdout
    if len(body) < 5 or struct.unpack(">BI", body[:5]) != (0, len(body) - 5):
        raise ValueError(f"Invalid unary gRPC response for {method}")
    return body[5:]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("socket", type=pathlib.Path)
    parser.add_argument("--container", help="Docker ID of a running container expected in the moby namespace")
    options = parser.parse_args()
    version = first_string_field(call(options.socket, "containerd.services.version.v1.Version/Version")).decode()
    if not version:
        raise ValueError("Empty containerd version")
    namespace = call(options.socket, "containerd.services.namespaces.v1.Namespaces/Get", short_string_field(b"moby"))
    if first_string_field(first_string_field(namespace)) != b"moby":
        raise ValueError("Expected the moby namespace")
    if options.container:
        identifier = options.container.encode("ascii")
        response = call(options.socket, "containerd.services.containers.v1.Containers/Get", short_string_field(identifier))
        if first_string_field(first_string_field(response)) != identifier:
            raise ValueError("Unexpected container ID")
    print(f"containerd {version}, namespace moby")


if __name__ == "__main__":
    main()
