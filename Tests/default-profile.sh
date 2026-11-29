#!/bin/sh
set -eu

usage() {
    echo "Usage: default-profile.sh CONTAINERDOCK [--disposable-default]" >&2
    exit 2
}

[ "$#" -eq 1 ] || [ "$#" -eq 2 ] || usage
runtime=$1
mode=${2-}
case "$mode" in
    ""|--disposable-default) ;;
    *) usage ;;
esac
log_dir=$(mktemp -d)
trap 'rm -rf "$log_dir"' EXIT

metadata="$HOME/.containerdock/default/profile.json"
if [ "$mode" != --disposable-default ]; then
    if [ ! -f "$metadata" ] || [ "$("$runtime" status)" != running ]; then
        echo "This check requires a running default profile. Use --disposable-default to create or start a test default." >&2
        exit 2
    fi
fi

fingerprint() {
    shasum -a 256 "$metadata" | awk '{print $1}'
}

if [ -f "$metadata" ]; then
    expected=$(fingerprint)
else
    "$runtime" init
    expected=$(fingerprint)
fi
"$runtime" init
test "$(fingerprint)" = "$expected"
endpoint=$("$runtime" endpoint)
test "$endpoint" = "$("$runtime" endpoint default)"
test "$("$runtime" start 2>"$log_dir/start")" = ready
grep -Eq "^INFO\[[0-9]+\] Profile 'default' is ready$" "$log_dir/start"
"$runtime" init
"$runtime" start
test "$(fingerprint)" = "$expected"
test "$("$runtime" endpoint)" = "$endpoint"
test "$("$runtime" status 2>"$log_dir/status")" = running
grep -Eq '^INFO\[[0-9]+\] Docker endpoint: unix://' "$log_dir/status"
grep -Eq '^INFO\[[0-9]+\] containerd endpoint: /' "$log_dir/status"
test "$(docker context show)" = containerdock
docker ps >/dev/null
docker info >/dev/null
containerd_socket=$("$runtime" endpoint --runtime containerd)
test -S "$containerd_socket"
python3 "$(dirname "$0")/containerd-grpc.py" "$containerd_socket"

if [ "$mode" = --disposable-default ]; then
    "$runtime" stop >"$log_dir/stop-output" 2>"$log_dir/stop"
    test ! -s "$log_dir/stop-output"
    grep -Eq "^INFO\[[0-9]+\] Profile 'default' is stopped$" "$log_dir/stop"
    test "$("$runtime" status)" = stopped
    if docker --host "$endpoint" info >/dev/null 2>&1; then
        echo "The disposable default profile still responds after stop." >&2
        exit 1
    fi
    "$runtime" start
    test "$("$runtime" status)" = running
    test "$("$runtime" endpoint)" = "$endpoint"
    test "$(fingerprint)" = "$expected"
    docker --host "$endpoint" info >/dev/null
fi
echo "Default profile configuration, endpoint, and Docker service passed."
