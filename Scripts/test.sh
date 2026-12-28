#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

args=(--disable-xctest)
dev=${DEVELOPER_DIR:-$(xcode-select -p)}
# Standalone Command Line Tools ship Swift Testing outside SwiftPM's search paths.
frameworks=$dev/Library/Developer/Frameworks
if [[ -d "$frameworks/Testing.framework" ]]; then
    args+=(
        -Xswiftc "-F$frameworks"
        -Xswiftc -plugin-path -Xswiftc "$dev/usr/lib/swift/host/plugins/testing"
        -Xlinker "-F$frameworks"
        -Xlinker -rpath -Xlinker "$frameworks"
        -Xlinker -rpath -Xlinker "$dev/Library/Developer/usr/lib"
    )
fi
if [[ ${RELAY_ENGINE_TEST:-0} != 1 ]]; then
    exec swift test "${args[@]}" "$@"
fi

# The signed CLI integration fixtures use disposable homes and loopback servers.
home=$(mktemp -d /private/tmp/RelayTests-XXXXXXXX)
trap 'rm -rf "$home"' EXIT
policy='(version 1)(allow default)
    (deny network-outbound)
    (allow network-outbound (remote ip "localhost:*") (remote unix-socket (subpath "/private/tmp")))
    (deny file-read* file-write* (subpath "/Users"))
    (allow file-read* file-write* (subpath (param "PROJECT")))'
env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin DEVELOPER_DIR="$dev" HOME="$home" CFFIXED_USER_HOME="$home" \
    TMPDIR="$home/" CODEX_HOME="$home/codex" RELAY_ENGINE_TEST=1 \
    /usr/bin/sandbox-exec -D PROJECT="$PWD" -p "$policy" swift test --disable-sandbox --scratch-path "$home/build" "${args[@]}" "$@"
