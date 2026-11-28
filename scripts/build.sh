#!/bin/bash
set -euo pipefail

swift build --build-tests
codesign --entitlements Kestrel.entitlements --force -s - .build/debug/kestrel
for bundle in .build/debug/KestrelPackageTests.xctest .build/debug/KestrelTests.xctest; do
    if [ -e "$bundle" ]; then
        codesign --entitlements Kestrel.entitlements --force -s - "$bundle"
    fi
done
if [ "${1:-}" = "test" ]; then
    runner="$PWD/.build/kestrel-xctest"
    cp -L "$(xcrun --sdk macosx --find xctest)" "$runner"
    codesign --entitlements Kestrel.entitlements --force -s - "$runner"
    KESTREL_XCTEST_RUNNER="$runner" \
        KESTREL_XCTEST_DEVELOPER="$(xcrun --sdk macosx --show-sdk-platform-path)/Developer" \
        swift test --skip-build
fi
