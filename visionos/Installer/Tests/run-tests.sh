#!/usr/bin/env bash
# Checks how the installer app reads the script's output. Needs no game data and builds nothing
# but itself.
set -euo pipefail
here="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
work="$(mktemp -d -t wiicompiled-installer-tests)"
trap 'rm -rf "${work}"' EXIT
xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library "${here}/../Sources/ScriptOutput.swift" \
    "${here}/../Sources/BuildProgress.swift" "${here}/ScriptOutputTests.swift" -o "${work}/tests"
"${work}/tests"
