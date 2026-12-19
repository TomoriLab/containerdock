#!/bin/sh
set -eu

if [ "$#" -ne 3 ]; then
    echo "Usage: profile-resize.sh CONTAINERDOCK EXISTING_DISPOSABLE_PROFILE TEST_IMAGE" >&2
    exit 2
fi
runtime=$1
profile=$2
image=$3
endpoint=$("$runtime" endpoint "$profile")
volume="containerdock-resize-$(uuidgen | tr 'A-Z' 'a-z')"
cleanup() {
    docker --host "$endpoint" volume rm "$volume" >/dev/null 2>&1 || :
}
trap cleanup EXIT

# Running profiles must reject resource changes instead of interrupting active containers.
if "$runtime" config "$profile" --cpus 3 --memory 3072 >/dev/null 2>&1; then
    echo "Expected config to reject resource changes while the profile is running." >&2
    exit 1
fi
if "$runtime" start "$profile" -c 3 -m 3072 >/dev/null 2>&1; then
    echo "Expected start with new resources to fail while the profile is running." >&2
    exit 1
fi
# Existing profiles must reject init with resource flags.
if "$runtime" init "$profile" --cpu 3 -m 3072 >/dev/null 2>&1; then
    echo "Expected init with resource flags to fail for an existing profile." >&2
    exit 1
fi

docker --host "$endpoint" volume create "$volume" >/dev/null
docker --host "$endpoint" run --rm -v "$volume:/data" "$image" sh -ec 'printf "%s\n" "$1" > /data/proof' sh "$volume"
before_cpus=$(docker --host "$endpoint" info --format '{{.NCPU}}')
before_mem=$(docker --host "$endpoint" info --format '{{.MemTotal}}')

# Colima-style flow: stop and start with updated -c/-m flags.
"$runtime" stop "$profile"
"$runtime" start "$profile" -c 3 -m 3072
test "$endpoint" = "$("$runtime" endpoint "$profile")"
"$runtime" config "$profile" | grep -F "3 CPUs, 3072 MiB memory" >/dev/null
"$runtime" status "$profile" 2>&1 | grep -F "3 CPUs, 3 GB memory" >/dev/null
test -f "$HOME/.containerdock/$profile/rootfs.ext4"

# Calling start with unchanged flags while running stays idempotent.
"$runtime" start "$profile" --cpu 3 --memory 3072 >/dev/null

result=$(docker --host "$endpoint" run --rm -v "$volume:/data" "$image" cat /data/proof)
test "$result" = "$volume"
after_cpus=$(docker --host "$endpoint" info --format '{{.NCPU}}')
after_mem=$(docker --host "$endpoint" info --format '{{.MemTotal}}')
test "$after_cpus" -gt "$before_cpus"
test "$after_mem" -gt "$before_mem"

# Stopped config flow: update without starting, inspect status, then start.
"$runtime" stop "$profile"
"$runtime" config "$profile" --cpu 2 -m 2048
"$runtime" config "$profile" | grep -F "2 CPUs, 2048 MiB memory" >/dev/null
"$runtime" status "$profile" 2>&1 | grep -F "2 CPUs, 2 GB memory" >/dev/null
"$runtime" start "$profile"
result=$(docker --host "$endpoint" run --rm -v "$volume:/data" "$image" cat /data/proof)
test "$result" = "$volume"
echo "Profile resources updated via both start and config from ($before_cpus CPUs, $before_mem B) to ($after_cpus CPUs, $after_mem B) while preserving Docker data."
