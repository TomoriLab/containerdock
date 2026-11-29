#!/bin/sh
set -eu

if [ "$#" -ne 2 ]; then
    echo "Usage: docker-run.sh ABSOLUTE_SOCKET_PATH TEST_IMAGE" >&2
    exit 2
fi
case "$1" in
    /*) ;;
    *) echo "The socket path must be absolute." >&2; exit 2 ;;
esac
endpoint="unix://$1"
test_image=$2
test_directory=$(mktemp -d)
container_name="containerdock-test-$(uuidgen | tr 'A-Z' 'a-z')"
cleanup() {
    docker --host "$endpoint" rm -f "$container_name" >/dev/null 2>&1 || :
    rm -rf "$test_directory"
}
trap cleanup EXIT

# Pre-pulling keeps registry progress out of the standard error comparison.
docker --host "$endpoint" image inspect "$test_image" >/dev/null 2>&1 ||
    docker --host "$endpoint" pull "$test_image"
result=0
printf 'standard-input\n' >"$test_directory/stdin"
docker --host "$endpoint" run --name "$container_name" --rm --interactive "$test_image" \
    sh -c 'cat; echo standard-output; echo standard-error >&2; exit 7' <"$test_directory/stdin" \
    >"$test_directory/stdout" 2>"$test_directory/stderr" || result=$?
if [ "$result" -ne 7 ]; then
    cat "$test_directory/stderr" >&2
    echo "Expected exit code 7, received $result." >&2
    exit 1
fi
printf 'standard-input\nstandard-output\n' | cmp - "$test_directory/stdout"
printf 'standard-error\n' | cmp - "$test_directory/stderr"
remaining=$(docker --host "$endpoint" ps --all --quiet --filter "name=^/${container_name}$")
test -z "$remaining"
echo "Docker run preserved stdin EOF, both output streams and exit code 7, and removed the container."
