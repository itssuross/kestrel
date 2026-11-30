# Kestrel v0.12.0

Kestrel (`itssuross/kestrel`) boots Linux ARM64 `Image` files, AArch64 ELF64
kernels, raw ARM64 images, and ARM64 firmware on Apple Silicon. It supports an optional
initrd and kernel command line. Its Swift 6 runtime uses Apple's Hypervisor.framework for
guest RAM and multi-core execution. The boot vCPU starts in EL1h by default and can
bring up secondary cores through PSCI. Guests can use an emulated GICv2 or
Apple’s in-kernel GICv3 interrupt controller, an ARMv8 virtual timer per core, an interactive PL011 serial
console, an ARM PL031 real-time clock, and VirtIO-MMIO v2 entropy and block
devices with up to eight attached drives. VirtIO-MMIO v2 Ethernet supports
Apple vmnet shared NAT and an in-memory loopback backend. Firmware guests can use
dual-bank PFlash and a PL061 GPIO power button. On hosts that support nested
virtualization, `--el2` starts a guest hypervisor in EL2h.
Kestrel has zero external dependencies.

## Requirements

- Apple Silicon Mac running macOS 26 or later
- Swift 6 and an Xcode toolchain with XCTest selected for command-line use

## Guest memory map

| Guest physical address | Purpose |
| --- | --- |
| `0x0000_0000` | PFlash bank 0, 64 MiB read-only execute-in-place firmware |
| `0x0400_0000` | PFlash bank 1, 64 MiB read/write NVRAM |
| `0x0800_0000` | GICv2 distributor (64 KiB) or native GICv3 distributor |
| `0x0801_0000` | GICv2 CPU interface MMIO, size `0x10000` |
| `0x080A_0000` | GICv3 redistributor region, sized by Hypervisor.framework |
| `0x0900_0000` | PL011 UART0 RX/TX MMIO, size `0x1000` |
| `0x0901_0000` | PL031 real-time clock MMIO, size `0x1000` |
| `0x0903_0000` | PL061 GPIO MMIO, size `0x1000`, power button on pin 3 |
| `0x0a00_0000` | VirtIO-MMIO v2 block slot 0, size `0x1000` |
| `0x0a00_1000` | VirtIO-MMIO v2 entropy transport, size `0x1000` |
| `0x0a00_2000`–`0x0a00_8000` | VirtIO-MMIO v2 block slots 1–7, stride and size `0x1000` |
| `0x0a00_9000` | VirtIO-MMIO v2 Ethernet transport, size `0x1000` |
| `0x4000_0000` | Read/write/execute guest RAM |
| `0x4008_0000` | Default raw kernel load address and entry point |
| `ramBase + text_offset` | Linux `Image` load address and entry point, with `0x80000` as the default offset |
| Below the reserved stacks | Optional initrd, starting on a 4 KiB boundary at or above the kernel end |
| `dtbIPA - cpus * 0x10000` | Start of reserved stacks, 64 KiB per vCPU |
| `ramBase + ramSize - 0x10000` | FDT blob address (`dtbIPA`) |

The memory map uses QEMU `virt` base addresses. Kestrel reserves the top 64 KiB
of page-aligned guest RAM for the FDT v17 blob, which describes the CPUs, RAM,
selected interrupt controller, virtual timer, UART, PL031 RTC, PL061 GPIO, VirtIO-RNG, and PSCI interface.
The power button is described by `/gpio-keys/poweroff`. When firmware is
loaded, `/flash@0` describes both flash banks. The FDT
includes one `virtio,mmio` node per attached drive, starting with
`/virtio_mmio@a000000`. When networking is enabled, the FDT also exposes
`/virtio_mmio@a009000`. The `/chosen` node carries a random
`kaslr-seed` and, when configured, `bootargs`, `linux,initrd-start`, and
`linux,initrd-end`. On boot CPU entry, `X0` and the active stack pointer
(`SP_EL1` or `SP_EL2`) contain `dtbIPA`, and `X1` through `X3` are zero.
At the default EL1h entry, `CPACR_EL1 = 0x0030_0000` enables FP and
Advanced SIMD at EL0 and EL1.

| Interrupt source | INTID | Delivery |
| --- | --- | --- |
| Software-generated interrupts | 0–15 | CPUs selected by the sender |
| ARMv8 virtual timer (PPI 11) | 27 | Owning vCPU |
| PL011 UART receive (SPI 1) | 33 | CPU 0 by default |
| PL031 RTC alarm (SPI 2) | 34 | CPU 0 by default |
| PL061 GPIO power button (SPI 7) | 39 | CPU 0 by default |
| VirtIO-Blk slot 0 used-ring interrupt (SPI 16) | 48 | CPU 0 by default |
| VirtIO-RNG used-ring interrupt (SPI 17) | 49 | CPU 0 by default |
| VirtIO-Blk slots 1–7 used-ring interrupts (SPIs 18–24) | 50–56 | CPU 0 by default |
| VirtIO-Net used-ring interrupt (SPI 25) | 57 | CPU 0 by default |

The PL031 RTC reports Unix time in seconds and accepts guest time loads.
VirtIO-RNG supplies host-generated entropy on a split virtqueue with up to
64 descriptors. VirtIO-Net uses separate RX and TX split virtqueues with
up to 256 descriptors each and a 12-byte `virtio_net_hdr_v1` on each frame.
VirtIO-RNG, VirtIO-Blk, and VirtIO-Net share the `VirtQueue` split-ring
engine and advertise `VIRTIO_F_INDIRECT_DESC` (bit 28). A driver that negotiates
the feature can submit a descriptor table through a single ring descriptor.

## Build and test

```sh
./scripts/build.sh test
```

The script builds and ad-hoc signs the executable, XCTest bundle, and a local
copy of the XCTest runner with the hypervisor entitlement. Keep restricted
entitlements such as `com.apple.vm.networking` out of the ad-hoc signing
entitlements. The hardware boot
tests cover raw and ELF64 images, BSS zeroing, the FDT pointer in `X0`, UART
output, PSCI version, shutdown, and reset. They also verify timer IRQ delivery
and a secondary core receiving an SGI after CPU_ON. The native GICv3 test
checks both redistributors, receives a PL011 interrupt, and starts CPU 1.
On EL2-capable hosts a guest checks `CurrentEL` and accesses `VBAR_EL2`.
The block test submits a
write, flush, and read, checks each completion interrupt, and compares the
guest readback with the written sector. The multi-drive test submits an
indirect write to slot 0 and an indirect read from read-only slot 1, and
checks the two completion interrupts. The serial test injects and echoes
host input through a guest IRQ handler. The RNG and RTC test checks the
clock timestamp, the entropy DMA buffer, and the completion interrupt.
The Linux `Image` test checks early FP access, BSS zeroing, initrd contents,
and the kernel command line in the FDT from inside the guest.
The GDB test verifies breakpoint patching and restoration, register and
RAM inspection, two hardware single-steps, and the VM's exit reply.
The VirtIO-Net test checks the MAC and link status, sends an Ethernet frame
through an indirect TX chain, and verifies the loopback reply on RX and
delivery of INTID 57.
The firmware test executes from bank 0, checks that guest stores leave
the code intact, reads and writes bank 1, and handles PL061 INTID 39 by
acknowledging the interrupt and issuing PSCI `SYSTEM_OFF`.

## Run a guest

```sh
.build/debug/kestrel --kernel ./Image --ram-mb 256 --initrd ./initramfs.cpio.gz \
  --append "console=ttyAMA0 rdinit=/init" --verbose
.build/debug/kestrel --kernel ./kernel.elf --ram-mb 64 --cpus 2 --verbose
.build/debug/kestrel --kernel ./kernel.bin
.build/debug/kestrel --kernel ./kernel.elf --drive ./disk.img:rw --drive ./seed.img:ro --verbose
.build/debug/kestrel --kernel ./kernel.elf --drive ./disk.img --drive-readonly
.build/debug/kestrel --kernel ./kernel.elf --net loopback --mac 52:54:00:12:34:56 --verbose
.build/debug/kestrel --kernel ./kernel.elf --no-stdin
.build/debug/kestrel --bios ./QEMU_EFI.fd --nvram ./QEMU_VARS.fd --ram-mb 256 --verbose
.build/debug/kestrel --bios ./u-boot.bin --ram-mb 256
.build/debug/kestrel --kernel ./Image --cpus 2 --gic 3 --verbose
.build/debug/kestrel --kernel ./hypervisor.elf --gic 3 --el2
.build/debug/kestrel --version
.build/debug/kestrel --help
```

Kestrel loads each `PT_LOAD` segment in a little-endian AArch64 ELF64 image
at its physical address (or virtual address if the physical address is
zero), zero-fills BSS, and enters at `e_entry`. For a Linux ARM64 `Image`,
it uses the 64-byte header to select the load address and zero-fills from
the end of the file up to the declared in-memory size. Raw images start at
`0x4008_0000`.

Use `--bios <path>` to place an ARM64 firmware image, such as an EDK2 UEFI
or U-Boot build for the QEMU `virt` memory map, in flash bank 0. The image
must be between 1 byte and 64 MiB. The boot CPU starts at `0x0000_0000`.
You can also pass `--kernel` to load a payload into RAM while booting the
firmware. Use `--nvram <path>` with `--bios` to back bank 1 with a file.
Kestrel creates a missing file, zero-pads a short file to 64 MiB, and
atomically saves the bank at VM exit. Omit `--nvram` for a volatile bank.

Use `--initrd` to load an initial ramdisk. The FDT records its inclusive start
and exclusive end. Pass `--append` as one quoted argument to set
`/chosen/bootargs`.

Guest RAM defaults to 64 MiB. Use `--cpus` to configure 1–8 vCPUs (default 1).
Use `--gic 2` (the default) for GICv2 or `--gic 3` for native GICv3.
`--el2` enables guest EL2 and sets the initial `CPSR` to `0x3c9` (EL2h).
Kestrel checks host EL2 support before creating the VM.
`--version` and `-V` print `kestrel 0.12.0` and exit without a boot image.
With `--verbose`, Kestrel writes the detected kernel format (or `firmware`
for a standalone firmware image), entry point, DTB IPA, vCPU count, GIC version, EL2 setting, and any
configured BIOS and NVRAM paths, initrd range, bootargs, indexed drive paths
and modes, network mode, and guest MAC to stderr before boot.

UART output goes to stdout. Kestrel forwards stdin to the guest UART by
default. When stdin is a terminal, Kestrel puts it in raw mode. Press
`Ctrl-A p` to signal the PL061 power button and let the guest handle graceful
shutdown. The GPIO pulse latches an IRQ, and guests that sample the pin
after the pulse can miss the pressed state. Press `Ctrl-A x` to stop the VM
immediately, or press `Ctrl-A` twice to send one literal `Ctrl-A` to the
guest. Use `--no-stdin` to disable input forwarding.

Repeat `--drive <path[:ro|:rw]>` to attach up to eight existing raw disk
images in command-line order. An unsuffixed path opens read/write by default.
`--drive-readonly` changes that default to read-only, and an explicit suffix
takes precedence. Read-only drives advertise read-only media and reject guest
writes. Guest writes update read/write images in place, and a guest flush calls
`fsync`. Capacity counts complete 512-byte sectors. Each drive supports read,
write, and flush requests on one split virtqueue with up to 256 descriptors.

Networking defaults to `--net none`. Use `--net user` for shared NAT through
Apple's vmnet framework and `--net loopback` to reflect frames back to the
guest in memory. Shared NAT requires host vmnet permission, such as running
the ad-hoc signed executable with `sudo`. Loopback runs as a regular user.
Set the guest's Ethernet address with `--mac <xx:xx:xx:xx:xx:xx>`. The default
is `52:54:00:4B:53:01`.

Kestrel exposes PSCI 1.1 through `HVC #0` by default. With `--el2`, the FDT
advertises `SMC #0` for PSCI. An HVC enters the guest EL2 vector table, where
the guest hypervisor can handle the call or forward it via SMC. Kestrel implements `PSCI_VERSION`,
`PSCI_FEATURES`, `CPU_ON`, `SYSTEM_OFF`, and `SYSTEM_RESET`. Both shutdown and reset
terminate the CLI with status 0. Failures report to stderr and exit with
status 1.

With `CPU_ON` (`0xC400_0003`), a secondary starts at the supplied entry point
with the caller’s context ID in `X0` and its own stack. The GICv2 distributor
routes software-generated interrupts between cores. Each core acknowledges
its virtual timer interrupt (PPI 27) through `GICC_IAR`. Writing 27 to
`GICC_EOIR` lets the hypervisor unmask that core’s timer before guest execution
resumes.

With GICv3, Kestrel creates every vCPU and sets its affinity before CPU 0
executes the first instruction. Secondary threads park until `CPU_ON` or
shutdown. The FDT describes the distributor and redistributors in the
`arm,gic-v3` node. Guests route SPIs by affinity and use `ICC_IAR1_EL1`
and `ICC_EOIR1_EL1` for Group 1 interrupts. The native controller delivers
each virtual timer interrupt to its owning vCPU.

## Debug a guest with GDB or LLDB

```sh
.build/debug/kestrel --kernel ./kernel.bin --gdb 1234 --freeze
```

`--gdb <port>` starts a zero-dependency GDB Remote Serial Protocol server
on `127.0.0.1`. Add `--freeze` to pause at guest entry until the debugger
resumes. The server supports AArch64 software breakpoints, hardware
instruction stepping, and register and memory reads and writes. Memory and
breakpoint addresses refer to guest physical RAM. The commands below use
an instruction four bytes past the default raw image entry address.

In LLDB:

```text
(lldb) gdb-remote 127.0.0.1:1234
(lldb) breakpoint set --address 0x40080004
(lldb) continue
(lldb) register read x4 pc
(lldb) thread step-inst
```

In a GDB build with AArch64 target support:

```text
(gdb) set architecture aarch64
(gdb) target remote 127.0.0.1:1234
(gdb) break *0x40080004
(gdb) continue
(gdb) info registers x4 pc
(gdb) stepi
```

## Guest exception diagnostics

Unhandled guest exceptions, including unmapped MMIO aborts and `BRK`
without the GDB stub enabled, print an architectural crash dump to stderr.
The dump identifies the vCPU and exception class, decodes `EC` and `ISS`
from `ESR_EL2`, and shows the fault IPA, `PC`, `CPSR`, `SP_EL1`,
`ELR_EL1`, `ESR_EL1`, and all 31 general-purpose registers.

## License

Kestrel is distributed under the [MIT License](LICENSE).
