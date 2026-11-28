# Kestrel v0.2.0

Kestrel (`itssuross/kestrel`) boots AArch64 ELF64 kernels and raw ARM64 images
on Apple Silicon. Its Swift 6 runtime uses Apple's Hypervisor.framework for
guest RAM and vCPU execution, starts one vCPU in EL1h, and emulates PL011 UART0.
The loader and Flattened Device Tree (FDT) builder have zero external
dependencies.

## Requirements

- Apple Silicon Mac running macOS 26 or later
- Swift 6 and an Xcode toolchain with XCTest selected for command-line use

## Guest memory map

| Guest physical address | Purpose |
| --- | --- |
| `0x0900_0000` | PL011 UART0 MMIO, size `0x1000` |
| `0x4000_0000` | Read/write/execute guest RAM |
| `0x4008_0000` | Default raw kernel load address and entry point |
| `ramBase + ramSize - 0x10000` | FDT blob address (`dtbIPA`) |

UART0 and RAM use QEMU `virt` base addresses. Kestrel reserves the top 64 KiB
of page-aligned guest RAM for the FDT v17 blob, which describes the CPU, RAM,
UART, and PSCI interface. On entry, `X0` and `SP_EL1` contain `dtbIPA`, and
`X1` through `X3` are zero.

## Build and test

```sh
./scripts/build.sh test
```

The script builds and ad-hoc signs the executable, XCTest bundle, and a local
copy of the XCTest runner with the hypervisor entitlement. The hardware boot
tests cover raw and ELF64 images, BSS zeroing, the FDT pointer in `X0`, UART
output, and PSCI version, shutdown, and reset.

## Run a guest

```sh
.build/debug/kestrel --kernel ./kernel.elf --ram-mb 64 --verbose
.build/debug/kestrel --kernel ./kernel.bin
.build/debug/kestrel --help
```

Kestrel auto-detects little-endian AArch64 ELF64 images, loads each `PT_LOAD`
segment at its physical address (or virtual address if the physical address
is zero), zero-fills BSS, and enters at `e_entry`. Raw images start at
`0x4008_0000`.

Guest RAM defaults to 64 MiB. UART output goes to stdout. With `--verbose`,
Kestrel writes the detected format (`elf64` or `rawBinary`), entry point, and
DTB IPA to stderr before boot.

Kestrel exposes PSCI 1.1 through `HVC #0` and implements `PSCI_VERSION`,
`PSCI_FEATURES`, `SYSTEM_OFF`, and `SYSTEM_RESET`. Both shutdown and reset
terminate the CLI with status 0. Failures report to stderr and exit with
status 1.

## License

Kestrel is distributed under the [MIT License](LICENSE).
