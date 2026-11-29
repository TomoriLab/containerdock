# containerdock

A Docker runtime for Apple silicon built on [Apple Container](https://github.com/apple/container).

## Requirements

- Apple silicon
- macOS 26 or later (tested on macOS 27)

## Usage

Install Apple’s `container` CLI, the Docker CLI and Git LFS. Run `git lfs pull` after cloning to fetch the bundled guest archive. From the project root, build with Swift 6.2 or later, start the Apple container service, and run the environment check.

```bash
swift build -c release
container system start
.build/release/containerdock doctor
```

Initialize and start the default profile. The `start` command switches the active Docker context to `containerdock`. Check the context and run a test container.

```bash
.build/release/containerdock init
.build/release/containerdock start
docker context show
docker run --rm hello-world
```

Check the profile status. When you are finished, stop the profile.

```bash
.build/release/containerdock status
.build/release/containerdock stop
```

### Configure CPU and memory

Each profile defaults to 4 virtual CPUs and 4096 MiB of memory. Both `init [NAME]` and `create NAME --image …` accept `--cpus COUNT` and `--memory MIB`. Omit the name with `init` to configure the default profile.

For example, start a profile named `dev` with 2 virtual CPUs and 2048 MiB of memory. Use `status` to see the configured allocation. Apple container 1.7.1 adds one vCPU and 128 MiB for the guest runtime, so `docker info` can report higher totals.

```bash
.build/release/containerdock init dev --cpus 2 --memory 2048
.build/release/containerdock start dev
.build/release/containerdock status dev
```

Before the first start, run `init` again with the same profile name to change either setting. Once the VM exists, its allocation is fixed even when stopped. To use a different allocation, initialize another named profile. Each profile has its own guest disk and Docker data.

### Display Docker containers with nerdctl

With the containerdock launcher on PATH and Linux ARM64 nerdctl installed in the active guest, run `nerdctl ps`. For this default table, containerdock matches the full container ID against the Docker Engine API and fills empty IMAGE and NAMES fields. Commands with options such as `nerdctl ps --format` use the guest client's native output.

## License

[MIT License](LICENSE)

## AI-Generated Code Notice

Parts of this project were created with assistance from AI tools (e.g. large language models). All AI-assisted contributions were reviewed and adapted by maintainers before inclusion. If you need provenance for specific changes, please refer to the Git history and commit messages.
