#!/bin/sh
# Run against an active profile containing a user-installed Linux nerdctl.
set -eu
image=${1:-busybox:1.37.0-musl}
id=$(docker run --rm -d "$image" sleep 60)
trap 'docker rm -f "$id" >/dev/null 2>&1 || true' EXIT
nerdctl ps --no-trunc -q | grep -Fx "$id"
short_id=$(printf '%.12s' "$id")
name=$(docker inspect --format '{{.Name}}' "$id")
nerdctl ps | awk -v id="$short_id" -v image="$image" -v name="${name#/}" '
    $1 == id && $2 == image && $NF == name { found = 1 }
    END { exit !found }
'
