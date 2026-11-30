# Kestrel v0.5.0

Kestrel (`itssuross/kestrel`) boots AArch64 ELF64 kernels and raw ARM64 images
on Apple Silicon. Its Swift 6 runtime uses Apple's Hypervisor.framework for
guest RAM and multi-core execution. The boot vCPU starts in EL1h and can
bring up secondary cores through PSCI. Guests have a GICv2 interrupt
controller, an ARMv8 virtual timer per core, an interactive PL011 serial
console, an ARM PL031 real-time clock, and VirtIO-MMIO v2 entropy and optional
block devices.
The loader and Flattened Device Tree (FDT) builder have zero external
dependencies.

## Requirements

- Apple Silicon Mac running macOS 26 or later
- Swift 6 and an Xcode toolchain with XCTest selected for command-line use

## Guest memory map

| Guest physical address | Purpose |
| --- | --- |
| `0x0800_0000` | GICv2 distributor MMIO, size `0x10000` |
| `0x0801_0000` | GICv2 CPU interface MMIO, size `0x10000` |
| `0x0900_0000` | PL011 UART0 RX/TX MMIO, size `0x1000` |
| `0x0901_0000` | PL031 real-time clock MMIO, size `0x1000` |
| `0x0a00_0000` | VirtIO-MMIO v2 block transport, size `0x1000` |
| `0x0a00_1000` | VirtIO-MMIO v2 entropy transport, size `0x1000` |
| `0x4000_0000` | Read/write/execute guest RAM |
| `0x4008_0000` | Default raw kernel load address and entry point |
| `dtbIPA - cpus * 0x10000` | Start of reserved stacks, 64 KiB per vCPU |
| `ramBase + ramSize - 0x10000` | FDT blob address (`dtbIPA`) |

UART0 and RAM use QEMU `virt` base addresses. Kestrel reserves the top 64 KiB
of page-aligned guest RAM for the FDT v17 blob, which describes the CPUs, RAM,
GICv2, virtual timer, UART, PL031 RTC, VirtIO-RNG, and PSCI interface. Attaching a drive adds
`/virtio_mmio@a000000` to the FDT. On boot CPU entry, `X0` and `SP_EL1`
contain `dtbIPA`, and `X1` through `X3` are zero.

| GICv2 interrupt source | INTID | Delivery |
| --- | --- | --- |
| Software-generated interrupts | 0–15 | CPUs selected by the sender |
| ARMv8 virtual timer (PPI 11) | 27 | Owning vCPU |
| PL011 UART receive (SPI 1) | 33 | CPU 0 by default |
| PL031 RTC alarm (SPI 2) | 34 | Reserved |
| VirtIO-Blk used-ring interrupt (SPI 16) | 48 | CPU 0 by default |
| VirtIO-RNG used-ring interrupt (SPI 17) | 49 | CPU 0 by default |

The PL031 RTC reports Unix time in seconds and accepts guest time loads.
VirtIO-RNG supplies host-generated entropy on a split virtqueue with up to
64 descriptors.

## Build and test

```sh
./scripts/build.sh test
```

The script builds and ad-hoc signs the executable, XCTest bundle, and a local
copy of the XCTest runner with the hypervisor entitlement. The hardware boot
tests cover raw and ELF64 images, BSS zeroing, the FDT pointer in `X0`, UART
output, PSCI version, shutdown, and reset. They also verify timer IRQ delivery
and a secondary core receiving an SGI after CPU_ON. The block test submits a
write, flush, and read, checks each completion interrupt, and compares the
guest readback with the written sector. The serial test injects and echoes
host input through a guest IRQ handler. The RNG and RTC test checks the
clock timestamp, the entropy DMA buffer, and the completion interrupt.

## Run a guest

```sh
.build/debug/kestrel --kernel ./kernel.elf --ram-mb 64 --cpus 2 --verbose
.build/debug/kestrel --kernel ./kernel.bin
.build/debug/kestrel --kernel ./kernel.elf --drive ./disk.img --verbose
.build/debug/kestrel --kernel ./kernel.elf --drive ./disk.img --drive-readonly
.build/debug/kestrel --kernel ./kernel.elf --no-stdin
.build/debug/kestrel --help
```

Kestrel auto-detects little-endian AArch64 ELF64 images, loads each `PT_LOAD`
segment at its physical address (or virtual address if the physical address
is zero), zero-fills BSS, and enters at `e_entry`. Raw images start at
`0x4008_0000`.

Guest RAM defaults to 64 MiB. Use `--cpus` to configure 1–8 vCPUs (default 1).
With `--verbose`, Kestrel writes the detected format (`elf64` or `rawBinary`),
entry point, DTB IPA, vCPU count, and attached drive path and mode to stderr
before boot.

UART output goes to stdout. Kestrel forwards stdin to the guest UART by
default. When stdin is a terminal, Kestrel puts it in raw mode. Press
`Ctrl-A` then `x` to shut down, or press `Ctrl-A` twice to send one literal
`Ctrl-A` to the guest. Use `--no-stdin` to disable input forwarding.

`--drive` opens an existing raw disk image read/write. Guest writes update the
image in place, and a guest flush calls `fsync`. Add `--drive-readonly` to
advertise read-only media and reject guest writes. Capacity is the number
of complete 512-byte sectors in the image. The device supports read, write,
and flush requests on one split virtqueue with up to 256 descriptors.

Kestrel exposes PSCI 1.1 through `HVC #0` and implements `PSCI_VERSION`,
`PSCI_FEATURES`, `CPU_ON`, `SYSTEM_OFF`, and `SYSTEM_RESET`. Both shutdown and reset
terminate the CLI with status 0. Failures report to stderr and exit with
status 1.

With `CPU_ON` (`0xC400_0003`), a secondary starts at the supplied entry point
with the caller’s context ID in `X0` and its own stack. The GICv2 distributor
routes software-generated interrupts between cores. Each core acknowledges
its virtual timer interrupt (PPI 27) through `GICC_IAR`. Writing 27 to
`GICC_EOIR` lets the hypervisor unmask that core’s timer before guest execution
resumes.

## License

Kestrel is distributed under the [MIT License](LICENSE).
