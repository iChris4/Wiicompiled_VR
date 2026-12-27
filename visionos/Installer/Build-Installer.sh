#!/usr/bin/env bash
# Builds WiiCompiled Vision Installer, the Mac app that runs Make-VisionOS-App.command behind a
# window, and puts it in build/visionos-installer/.
#
#   visionos/Installer/Build-Installer.sh [--open] [--force]
#
# Double-clicking Make-VisionOS-App.command runs this with --open, so it takes a few seconds the
# first time and none after that: the app is only rebuilt when its sources, the version or the
# project's place changed. It is compiled here rather than shipped, like everything else in this
# project, and signed for this Mac only.
set -euo pipefail

here="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
repo_root="$(CDPATH= cd -- "${here}/../.." && pwd)"
open_app=0
force=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --open) open_app=1; shift ;;
        --force) force=1; shift ;;
        -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d'; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done
[[ "$(uname -s)" == Darwin ]] || { echo "ERROR: this app is for macOS" >&2; exit 1; }

# SwiftUI's macros come with Xcode, not with the Command Line Tools, which xcode-select may
# point at; and building for the headset needs Xcode anyway.
if [[ -z "${DEVELOPER_DIR:-}" && ! -d "$(xcode-select -p 2>/dev/null)/Platforms" ]]; then
    for candidate in /Applications/Xcode.app /Applications/Xcode-beta.app; do
        if [[ -d "${candidate}/Contents/Developer" ]]; then export DEVELOPER_DIR="${candidate}/Contents/Developer"; break; fi
    done
fi

sources=("${here}"/Sources/*.swift
    # The look is the headset launcher's own.
    "${repo_root}/visionos/App/LauncherTheme.swift" "${repo_root}/visionos/App/WheelTrails.swift")
version="$(sed -nE 's/.*<Version>([^<]+)<\/Version>.*/\1/p' "${repo_root}/Launcher/Directory.Build.props" | head -n 1)"
output="${repo_root}/build/visionos-installer"
app="${output}/WiiCompiled Vision Installer.app"
stamp="${output}/.stamp"
wanted="$({ cat "${sources[@]}" "${here}/Info.plist.in" "${here}/AppIcon.icns" "$0"; printf '%s|%s' "${version}" "${repo_root}"; } | shasum -a 256 | awk '{print $1}')"

if [[ ${force} -eq 1 || ! -d "${app}" || "$(cat "${stamp}" 2>/dev/null)" != "${wanted}" ]]; then
    echo "Building WiiCompiled Vision Installer (a few seconds)"
    if [[ ! -d "${DEVELOPER_DIR:-$(xcode-select -p 2>/dev/null)}/Platforms" ]]; then
        echo "ERROR: Xcode is needed to build it; install Xcode from the Mac App Store and open it once" >&2
        exit 1
    fi
    mkdir -p "${output}"
    stage="$(mktemp -d "${output}/stage.XXXXXX")"
    trap 'rm -rf "${stage}"' EXIT
    contents="${stage}/app/Contents"
    mkdir -p "${contents}/MacOS" "${contents}/Resources"
    xcrun --sdk macosx swiftc -O -swift-version 5 -parse-as-library -target "$(uname -m)-apple-macos14.0" \
        -module-name WiiCompiledVisionInstaller "${sources[@]}" -o "${contents}/MacOS/WiiCompiledVisionInstaller"
    cp "${here}/AppIcon.icns" "${contents}/Resources/AppIcon.icns"
    cp "${here}/Info.plist.in" "${contents}/Info.plist"
    # plutil escapes the path, whatever characters it has.
    plutil -replace CFBundleShortVersionString -string "${version}" "${contents}/Info.plist"
    plutil -replace MKWRepositoryRoot -string "${repo_root}" "${contents}/Info.plist"
    codesign --force --sign - "${stage}/app"
    rm -rf "${app}"
    mv "${stage}/app" "${app}"
    printf '%s' "${wanted}" > "${stamp}"
fi
echo "App: ${app}"
if [[ ${open_app} -eq 1 ]]; then open "${app}"; fi
