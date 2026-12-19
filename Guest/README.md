# ContainerDock Linux guest

This project builds its ARM64 guest from the official Debian 13 slim image and packages distributed by Debian. The Containerfile and both systemd units are maintained in this directory. The engine runs under UID 1000 in its own user namespace. The image contains no SSH server, Docker TCP listener or host SSH credentials. [Debian base image](https://hub.docker.com/_/debian) · [Debian Docker Engine package](https://packages.debian.org/trixie/docker.io)

## Import the tested archive

Run from the directory containing the archive with the built `containerdock` executable on the path. The checksum identifies the supplied local build. This is an unsigned development fixture.

```sh
printf '%s  %s\n' d2b5d099a2e3570e60c9ec46a28fafbe933b8553cbe06d863064cc9e44f2e09f containerdock-guest-arm64.oci.tar | shasum -a 256 -c -
containerdock import-guest containerdock-guest-arm64.oci.tar
```

| Artifact | Verified digest |
| --- | --- |
| Official Debian base, Linux ARM64 manifest | `sha256:ce37a7687975666b0c8a9df65d81d466f03c8bc7296f4e1d36ecc5e4a592e0e7` |
| ContainerDock Linux ARM64 manifest | `sha256:683c073271ac5a3fb37fc090179e4493ac9328cd616029970aa716b517e68b86` |
| ContainerDock index imported by Apple container 1.8.0 | `sha256:bcbb12dbaab5a97377bde4479fa671e044f26a4b8a30acfc41369ad706c9c223` |

Create a profile with the reference returned by `import-guest`. The included archive imports as:

```text
localhost/containerdock/guest:debian13-3@sha256:bcbb12dbaab5a97377bde4479fa671e044f26a4b8a30acfc41369ad706c9c223
```

## Build a local revision

From the package root, use a BuildKit builder that supports the OCI image exporter. Docker serves as a development build tool here. Running a ContainerDock profile uses Swift and Apple APIs.

```sh
docker buildx build --platform linux/arm64 --provenance=false \
  --file Guest/Containerfile --tag localhost/containerdock/guest:local \
  --output type=oci,dest=containerdock-guest-local.oci.tar Guest
containerdock import-guest containerdock-guest-local.oci.tar
```

The base image is pinned by digest. Apt verifies Debian repository metadata and installs the available Debian 13 packages at build time. A subsequent build can resolve newer packages and has its own digest. The supplied build contains docker.io `26.1.5+dfsg1-9+deb13u1+b1`, containerd `1.7.24~ds1-6+deb13u2`, rootlesskit `2.0.2-2+b9`, slirp4netns `1.2.1-1.1`, runc `1.1.15+ds1-2+deb13u1` and systemd `257.13-1~deb13u1`.

## Startup and socket contract

- The guest boots `/sbin/init`. Before starting the engine user manager, `containerdock-filesystems.service` mounts private procfs and read-only sysfs below a root-owned 0700 directory. These mounts allow runc to create a nested workload's procfs and sysfs with the outer runtime's default path masks in place.
- A systemd tmpfiles rule sets `/dev/net/tun` to `0660 root:engine`. RootlessKit needs this character device to create its tap interface. Access is limited to the dedicated engine group.
- The UID 1000 user manager starts `containerdock-engine.service`. The system-wide docker.service, docker.socket and containerd.service are masked. The rootless daemon starts its own containerd.
- The rootless daemon listens on `/run/user/1000/docker.sock` for Linux-local clients and `/home/docker/.containerdock/docker.sock` for Apple’s native host socket publication. The latter socket lives on the persistent guest root filesystem in a 0700 directory. With Apple container 1.7.1, exporting the runtime-directory socket produced an empty response on macOS while exporting the home-directory socket returned `OK`. The daemon logs confirmed both listeners were active.

The supplied image was booted on Apple silicon. The host Unix socket returned `OK` from `/_ping`, and `/info` reported `name=rootless` with the `overlay2` driver. An ARM64 Alpine container printed `aarch64`. The guest reported no TCP listeners at idle. Docker reported no cpuset or io.weight/io.max support in this configuration.
