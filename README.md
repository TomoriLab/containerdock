# containerdock

A Docker runtime for Apple silicon built on [Apple Container](https://github.com/apple/container).

## Requirements

- Apple silicon
- macOS 26 or later (tested on macOS 27)

## Installation

### Homebrew

The Homebrew formula builds the development snapshot from source and requires Xcode 26 or later. Homebrew installs containerdock from the public [TomoriLab tap](https://github.com/TomoriLab/homebrew-tap) along with the Apple container and Docker CLIs.

```bash
brew install TomoriLab/tap/containerdock
```

### Build from source

Install Apple’s `container` CLI, the Docker CLI and Git LFS. Run `git lfs pull` after cloning to fetch the bundled guest archive. From the project root, build with Swift 6.2 or later and add the executable directory to your shell’s PATH.

```bash
swift build -c release
export PATH="$PWD/.build/release:$PATH"
```

## Usage

Start the Apple container service and check that containerdock can connect. The current snapshot requires Apple container 1.8.0.

```bash
container system start
containerdock doctor
```

Initialize and start the default profile. The `start` command switches the active Docker context to `containerdock`. Check the context and run a test container.

```bash
containerdock init
containerdock start
docker context show
docker run --rm hello-world
```

Check the profile status. When you are finished, stop the profile.

```bash
containerdock status
containerdock version
containerdock --version
containerdock stop
```

### Configure CPU and memory

Each profile defaults to 4 virtual CPUs and 4096 MiB of memory. `init [NAME]`, `create NAME --image …`, `start [NAME]` and `config [NAME]` accept `--cpus COUNT` (aliases `--cpu`, `-c`) and `--memory MIB` (alias `-m`). Omit the name with `init`, `start` or `config` to target the default profile.

For example, start a profile named `dev` with 2 virtual CPUs and 2048 MiB of memory. Use `status` to see the configured allocation. Apple container 1.8.0 adds one vCPU and 128 MiB for the guest runtime, so `docker info` can report higher totals.

```bash
containerdock init dev --cpus 2 --memory 2048
containerdock start dev
containerdock status dev
```

To change CPU or memory on an existing profile without deleting its guest disk or Docker data, stop the profile and start it with the new flags, or update it while stopped with `config`. Run `config [NAME]` without resource flags to inspect its current allocation.

```bash
containerdock stop dev
containerdock start dev --cpus 4 --memory 4096
```

```bash
containerdock stop dev
containerdock config dev --cpus 4 --memory 4096
containerdock start dev
```

### Update the container runtime

To update the guest container runtime packages (`docker.io`, `containerd`, `runc`, `rootlesskit`, `slirp4netns` and `fuse-overlayfs`) in place without recreating the profile or losing Docker data, run `update` while the profile is running. Omit the name to target the default profile.

```bash
containerdock update
containerdock update dev
```

### Display Docker containers with nerdctl

With the containerdock launcher on PATH and Linux ARM64 nerdctl installed in the active guest, run `nerdctl ps`. For this default table, containerdock matches the full container ID against the Docker Engine API and fills empty IMAGE and NAMES fields. Commands with options such as `nerdctl ps --format` use the guest client's native output.

## Release to Homebrew

Push a version tag such as `v0.1.0` to publish the tagged commit to the tap. CI builds and tests the commit on macOS ARM64 before the publish job updates `Formula/containerdock.rb` on the tap’s `main` branch. The formula pins the source commit, source archive checksum and bundled guest checksum. Tags may include a SemVer prerelease suffix such as `-rc.1`; the leading `v` is optional.

To preview an update, run the CI workflow manually with a candidate version in `preview_tag`. The preview checks the formula diff and performs a dry-run push. The publish job uses the repository secret `HOMEBREW_TAP_DEPLOY_KEY`, whose public key is registered as a writable deploy key on `TomoriLab/homebrew-tap`.

## License

[MIT License](LICENSE)

## AI-Generated Code Notice

Parts of this project were created with assistance from AI tools (e.g. large language models). All AI-assisted contributions were reviewed and adapted by maintainers before inclusion. If you need provenance for specific changes, please refer to the Git history and commit messages.
