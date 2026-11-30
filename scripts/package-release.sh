#!/bin/bash
set -euo pipefail

if (( $# > 1 )); then
    printf 'Usage: %s [version]\n' "$0" >&2
    exit 2
fi

cd "$(dirname "$0")/.."

version=${1-}
if (( $# == 0 )); then
    version=$(sed -nE 's/^[[:space:]]*public static let current = "([^"]+)"[[:space:]]*$/\1/p' \
        Sources/KestrelCore/KestrelVersion.swift)
fi
if [[ ! $version =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+([.-][0-9A-Za-z]+)*)?([+][0-9A-Za-z]+([.-][0-9A-Za-z]+)*)?$ ]]; then
    printf 'Expected a version such as 0.13.0, got %q\n' "$version" >&2
    exit 2
fi

swift build -c release
binary=.build/release/kestrel
if [[ $(lipo -archs "$binary") != arm64 ]]; then
    printf 'Expected an arm64 release executable\n' >&2
    exit 1
fi
codesign --entitlements Kestrel.entitlements --force -s - "$binary"
codesign --verify --strict "$binary"

name="kestrel-v${version}-arm64-macos"
dist="$PWD/.build/dist"
archive="$dist/$name.tar.gz"
mkdir -p "$dist"
staging=$(mktemp -d "$dist/.package.XXXXXX")
package="$staging/$name"
cleanup() {
    rm -f "$package/kestrel" "$package/Kestrel.entitlements" "$package/LICENSE" \
        "$package/README.md" "$staging/$name.tar.gz"
    if [[ -d $package ]]; then
        rmdir "$package"
    fi
    rmdir "$staging"
}
trap cleanup EXIT

mkdir "$package"
cp -p "$binary" Kestrel.entitlements LICENSE README.md "$package/"
COPYFILE_DISABLE=1 tar -czf "$staging/$name.tar.gz" -C "$staging" "$name"
mv -f "$staging/$name.tar.gz" "$archive"
shasum -a 256 "$archive"
