# Contributing to Kestrel

## Prerequisites

Use an Apple Silicon Mac (M1 through M4 or newer) running macOS 26.0 or later.
The package requires Swift 6.2 or later in Swift 6 language mode. Install the
command-line developer tools with `xcode-select --install` or install
Xcode 26 or later. For hardware tests, select a developer toolchain that
provides the macOS SDK and XCTest. Confirm the selected tools with
`swift --version` and `xcrun --sdk macosx --find xctest`.

## Build and test

Run these commands from the repository root.

```sh
./scripts/build.sh
./scripts/build.sh test
```

The build script compiles the debug executable and test targets, then signs
`.build/debug/kestrel` and the generated XCTest bundle with
`Kestrel.entitlements`. The `test` form also signs a local copy of the XCTest
runner and executes the suite on Apple Silicon. Use the script for hardware
tests so both the bundle and runner have the required entitlement. Changes
should compile with zero warnings and pass the signed suite. The guest EL2
case is conditional on the host reporting guest EL2 support.

## Code and commits

- Keep `Package.swift` at `dependencies: []`. Use Swift and Apple system
  libraries such as Hypervisor, vmnet, Foundation, Darwin, and `os`. Tests
  use XCTest.
- Keep `Kestrel.entitlements` restricted to `com.apple.security.hypervisor`
  so development builds can use ad-hoc signing.
- Preserve vCPU thread ownership and check guest address bounds at host
  read and write boundaries. The [architecture guide](docs/ARCHITECTURE.md)
  describes these interfaces.
- Limit code comments to `// SAFETY:` invariants and brief hardware register,
  bitfield, or ABI notes.
- Make one focused file change per commit and use Conventional Commits, such
  as `docs(boot): clarify firmware handoff`. Include verification results when
  opening a pull request.

Use GitHub issues for ordinary bugs and feature requests. Report security
issues through the [security policy](SECURITY.md) and follow the
[Code of Conduct](CODE_OF_CONDUCT.md) when participating.
