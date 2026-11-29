#!/bin/sh
set -eu

if [ "$#" -ne 3 ]; then
    echo "Usage: profile-restart.sh CONTAINERDOCK EXISTING_DISPOSABLE_PROFILE TEST_IMAGE" >&2
    exit 2
fi
runtime=$1
profile=$2
image=$3
endpoint=$("$runtime" endpoint "$profile")
volume="containerdock-test-$(uuidgen | tr 'A-Z' 'a-z')"
cleanup() {
    docker --host "$endpoint" volume rm "$volume" >/dev/null 2>&1 || :
}
trap cleanup EXIT
docker --host "$endpoint" volume create "$volume" >/dev/null
docker --host "$endpoint" run --rm -v "$volume:/data" "$image" sh -ec 'printf "%s\n" "$1" > /data/proof' sh "$volume"
"$runtime" stop "$profile"
if docker --host "$endpoint" info >/dev/null 2>&1; then
    echo "Docker still responds after profile stop." >&2
    exit 1
fi
"$runtime" start "$profile"
test "$endpoint" = "$("$runtime" endpoint "$profile")"
result=$(docker --host "$endpoint" run --rm -v "$volume:/data" "$image" cat /data/proof)
test "$result" = "$volume"
echo "The named volume and endpoint survived an actual profile stop and start."
