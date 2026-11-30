# Kestrel

Kestrel (`itssuross/kestrel`) is a native macOS 26+ hypervisor for Apple Silicon
(ARM64). Use Swift 6 and Apple system frameworks, including
Hypervisor.framework and vmnet.framework. Keep `dependencies: []` in
`Package.swift`. Tests use XCTest. `--version` and `-V` print `kestrel` and
`KestrelVersion.current` without a boot image.

## Build, test, and package

Run from the repository root.

```sh
./scripts/build.sh
./scripts/build.sh test
./scripts/package-release.sh
```

`build.sh` runs `swift build --build-tests` and ad-hoc signs
`.build/debug/kestrel` and the generated XCTest bundle with
`Kestrel.entitlements`. Test mode also signs a local XCTest runner and
invokes `swift test --skip-build`. Use the script for hardware tests and
require zero compiler warnings. Keep `Kestrel.entitlements` limited to
`com.apple.security.hypervisor` so ad-hoc signed binaries launch.

`scripts/package-release.sh` builds, signs, and verifies the arm64 release
executable and writes the archive to `.build/dist/`. Its optional version
argument overrides the archive name. The default is `KestrelVersion.current`.

## Technical manual

| Guide | Reference |
| --- | --- |
| [Architecture](docs/ARCHITECTURE.md) | Module layout, vCPU thread ownership, and exit handling |
| [Memory map](docs/MEMORY_MAP.md) | Guest IPAs, RAM reservations, and interrupt assignments |
| [Boot protocol](docs/BOOT_PROTOCOL.md) | Loaders, firmware, boot registers, and PSCI |
| [Devices](docs/DEVICES.md) | PrimeCell, PFlash, GICv2 and GICv3, and VirtIO-MMIO v2 |
| [Debugging](docs/DEBUGGING.md) | GDB RSP, crash reports, and console controls |

## Implementation invariants

- Each `hv_vcpu_t` stays on one `Foundation.Thread`. Create, configure,
  inject IRQs, unmask the timer, run, access debugger registers, and destroy
  on that OS thread. Cross-thread wakeups use `hv_vcpus_exit(&handle, 1)`.
- Native GICv3 is created after the VM and before RAM mapping or vCPU
  creation. All vCPUs set `MPIDR_EL1` before CPU 0 enters the guest.
  Secondary threads park until `CPU_ON` provides their boot target.
- Keep loader writes below initrd and stack reservations. The FDT uses the
  top 64 KiB of page-aligned RAM and each vCPU has a 64 KiB stack below it.
  Firmware boot retains the bank 0 entry when a kernel is loaded into RAM.
- Preserve each trap's PC semantics. Handled MMIO and EL2 SMC traps advance
  `PC` by 4. Default-mode HVC and debugger BRK handling leave it as supplied
  by the framework.
- The GDB server binds to IPv4 loopback. Memory and software breakpoints
  use guest RAM IPAs. Restore original instruction words on breakpoint
  removal or detach.

## Git and code

- Commit exactly one file at a time. Stage the exact path and use
  Conventional Commits with `feat`, `fix`, `test`, `build`, `docs`, or `refactor`.
- Restrict code comments to `// SAFETY:` invariants for unsafe pointers and FFI
  and brief hardware register, bitfield, or `ESR_EL2` notes.
- Update the corresponding manual when changing a CLI option, boot ABI,
  guest address, or interrupt assignment.
