# Kestrel

Kestrel (`itssuross/kestrel`) is a native macOS 26+ hypervisor for Apple Silicon
(ARM64). Use Swift 6, Apple's Hypervisor.framework, Foundation, and Darwin.
Keep `dependencies: []` in Package.swift. Tests use XCTest.

## Build and test

Run `./scripts/build.sh test` from the repository root. It runs
`swift build --build-tests` and ad-hoc signs `.build/debug/kestrel` and the
generated XCTest bundle (`.build/debug/KestrelPackageTests.xctest` or
`.build/debug/KestrelTests.xctest`) with `Kestrel.entitlements`.
It supplies a signed local XCTest runner to the boot test through
`swift test --skip-build`. Never run bare `swift test` without signing.
Require zero compiler warnings.

## Guest physical memory map

The layout follows QEMU `virt` for UART0 and RAM.

| Address or register | Purpose or initial value |
| --- | --- |
| `0x0900_0000` | PL011 UART0 MMIO, size `0x1000` |
| `0x4000_0000` | Guest RAM base, mapped with `HV_MEMORY_READ \| HV_MEMORY_WRITE \| HV_MEMORY_EXEC` |
| `0x4008_0000` | Default kernel load address and initial `PC` |
| `SP_EL1` | `ramBase + ramSize`, using the page-aligned size |
| `CPSR` | `0x3c5`, EL1h with DAIF masked |
| `SCTLR_EL1` | `0x00C5_0838`, RES1 bits set with MMU and caches disabled |

## vCPU traps

- `EC = 0x24` is a Data Abort from a lower EL. Decode `ISV` (bit 24),
  `SAS` (bits 23:22), `SRT` (bits 20:16, 31 is XZR), and `WNR` (bit 6).
  Dispatch MMIO using `exit.exception.physical_address` and advance
  `HV_REG_PC` by 4 after handling the access.
- `EC = 0x16` is an AArch64 HVC. For `HVC #0`, inspect `X0`.
  `0x8400_0008` is PSCI SYSTEM_OFF. `0xC400_0003` is PSCI CPU_ON and is
  unsupported in Phase 1. Return `0xFFFF_FFFF_FFFF_FFFF` in `X0` for
  unsupported calls. Leave `PC` alone because hardware already placed
  `PC + 4` in `ELR_EL2`.

## Git and code

- Commit exactly one file at a time. Stage the exact path and use
  Conventional Commits with `feat`, `fix`, `test`, `build`, `docs`, or `refactor`.
- Restrict code comments to `// SAFETY:` invariants for unsafe pointers and FFI
  and brief hardware register, bitfield, or `ESR_EL2` notes.
