# Kestrel v0.1.0

Kestrel (`itssuross/kestrel`) boots raw ARM64 guest images on Apple Silicon.
Its Swift 6 runtime uses Apple's Hypervisor.framework for guest RAM and vCPU
execution. Phase 1 starts one vCPU in EL1h, emulates PL011 UART0, and handles
PSCI SYSTEM_OFF through HVC.

## Requirements

- Apple Silicon Mac running macOS 26 or later
- Swift 6 and an Xcode toolchain with XCTest selected for command-line use

## Guest memory map

| Guest physical address | Purpose |
| --- | --- |
| `0x0900_0000` | PL011 UART0 MMIO, size `0x1000` |
| `0x4000_0000` | Read/write/execute guest RAM |
| `0x4008_0000` | Default kernel load address and initial PC |

UART0 and RAM use QEMU `virt` base addresses. The initial `SP_EL1` points to the
end of guest RAM.

## Build and test

```sh
./scripts/build.sh test
```

The script builds and ad-hoc signs the executable, XCTest bundle, and a local
copy of the XCTest runner with the hypervisor entitlement. The hardware boot
test checks the guest's UART output and PSCI shutdown.

## Run a guest

```sh
.build/debug/kestrel --kernel ./kernel.bin --ram-mb 64
.build/debug/kestrel --help
```

The image must begin with AArch64 code for the default load address. Guest RAM
defaults to 64 MiB. UART output goes to stdout. PSCI SYSTEM_OFF exits with
status 0, and failures report to stderr and exit with status 1.
