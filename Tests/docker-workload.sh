#!/bin/sh
set -eu

if [ "$#" -ne 3 ]; then
    echo "Usage: docker-workload.sh ABSOLUTE_SOCKET_PATH ALPINE_OR_BUSYBOX_IMAGE HOST_READ_ONLY_SHARE" >&2
    exit 2
fi
case "$1" in
    /*) ;;
    *) echo "The socket path must be absolute." >&2; exit 2 ;;
esac
endpoint="unix://$1"
export CONTAINERDOCK_TEST_IMAGE=$2
share=$(cd "$3" && pwd -P)
port=18080
project="containerdock-test-$(uuidgen | tr 'A-Z' 'a-z')"
test_directory=$(mktemp -d)
fixture=$(mktemp -d "$share/containerdock-acceptance.XXXXXX")
compose() {
    docker --host "$endpoint" compose --project-name "$project" --file "$test_directory/compose.yaml" "$@"
}
cleanup() {
    compose down --volumes >/dev/null 2>&1 || :
    rm -rf "$test_directory" "$fixture"
}
trap cleanup EXIT

docker --host "$endpoint" image inspect "$CONTAINERDOCK_TEST_IMAGE" >/dev/null 2>&1 ||
    docker --host "$endpoint" pull "$CONTAINERDOCK_TEST_IMAGE"
printf 'containerdock-bind\n' >"$fixture/input"
# The fixture is writable so filesystem permissions alone cannot satisfy the read-only test.
chmod 777 "$fixture"
docker --host "$endpoint" run --rm --mount "type=bind,src=$fixture,dst=/fixture" \
    "$CONTAINERDOCK_TEST_IMAGE" sh -ec '
        test "$(cat /fixture/input)" = containerdock-bind
        if touch /fixture/new 2>/tmp/diagnostic; then exit 1; fi
        grep -qi "Read-only file system" /tmp/diagnostic
    '
test ! -e "$fixture/new"
echo "Host file was visible and the underlying share rejected writes with EROFS."

cat >"$test_directory/compose.yaml" <<'YAML'
services:
  web:
    image: ${CONTAINERDOCK_TEST_IMAGE:?}
    pull_policy: never
    command: ["sh", "-ec", "mkdir -p /tmp/site && echo containerdock-web >/tmp/site/index.html && exec httpd -f -p 8080 -h /tmp/site"]
    ports: ["18080:8080"]
  client:
    image: ${CONTAINERDOCK_TEST_IMAGE:?}
    pull_policy: never
    command: ["sleep", "300"]
YAML
compose up --detach
attempt=0
until [ "$(curl --noproxy '*' --fail --silent --max-time 2 "http://127.0.0.1:$port/")" = containerdock-web ]; do
    attempt=$((attempt + 1))
    if [ "$attempt" -ge 30 ]; then
        compose logs >&2
        echo "Timed out waiting for the host loopback port." >&2
        exit 1
    fi
    sleep 1
done
test "$(compose exec -T client sh -ec 'wget -qO- http://web:8080/')" = containerdock-web
listeners=$(lsof -nP -iTCP:"$port" -sTCP:LISTEN -Fn | sed -n 's/^n//p')
test "$listeners" = "127.0.0.1:$port"
echo "Compose service DNS resolved web, and only the macOS loopback interface listened on $port."
