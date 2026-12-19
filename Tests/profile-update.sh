#!/bin/sh
set -eu

if [ "$#" -ne 3 ]; then
    echo "Usage: profile-update.sh CONTAINERDOCK EXISTING_DISPOSABLE_PROFILE TEST_IMAGE" >&2
    exit 2
fi
runtime=$1
profile=$2
image=$3
endpoint=$("$runtime" endpoint "$profile")
csock=$("$runtime" endpoint "$profile" --runtime containerd)
volume="containerdock-update-$(uuidgen | tr 'A-Z' 'a-z')"
log_dir=$(mktemp -d)
cleanup() {
    docker --host "$endpoint" volume rm "$volume" >/dev/null 2>&1 || :
    rm -rf "$log_dir"
}
trap cleanup EXIT

docker --host "$endpoint" volume create "$volume" >/dev/null
docker --host "$endpoint" run --rm -v "$volume:/data" "$image" sh -ec 'printf "%s\n" "$1" > /data/proof' sh "$volume"

"$runtime" update "$profile" >"$log_dir/update.out" 2>"$log_dir/update.err"
cat "$log_dir/update.err" >&2
cat "$log_dir/update.out"

result=$(docker --host "$endpoint" run --rm -v "$volume:/data" "$image" cat /data/proof)
test "$result" = "$volume"
python3 "$(dirname "$0")/containerd-grpc.py" "$csock"

# Running update again immediately must find no remaining runtime updates.
"$runtime" update "$profile" >"$log_dir/second.out" 2>"$log_dir/second.err"
test ! -s "$log_dir/second.out"
grep -Eq '^INFO\[[0-9]+\] refreshing package manager \.\.\.[[:space:]]+context=docker$' "$log_dir/second.err"
grep -Eq '^INFO\[[0-9]+\] checking for updates \.\.\.[[:space:]]+context=docker$' "$log_dir/second.err"
grep -Eq '^WARN\[[0-9]+\] no updates available[[:space:]]+context=docker$' "$log_dir/second.err"

# Stopped profiles must reject in-place runtime updates.
"$runtime" stop "$profile"
if "$runtime" update "$profile" >"$log_dir/stopped.out" 2>"$log_dir/stopped.err"; then
    echo "Expected update to fail while the profile is stopped." >&2
    exit 1
fi
grep -F "runtime cannot be updated," "$log_dir/stopped.err" >/dev/null
"$runtime" start "$profile"
result=$(docker --host "$endpoint" run --rm -v "$volume:/data" "$image" cat /data/proof)
test "$result" = "$volume"
echo "Container runtime update check, idempotency, stopped-state guard, and Docker data preservation passed."
