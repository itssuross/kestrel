# Kestrel

Kestrel (`itssuross/kestrel`) is a native macOS 26+ hypervisor for Apple Silicon
(ARM64). Use Swift 6, Apple's Hypervisor.framework and vmnet.framework,
Foundation, and Darwin.
Keep `dependencies: []` in Package.swift. Tests use XCTest.
`--version` and `-V` print `kestrel` and `KestrelVersion.current` without a boot image.

## Build and test

Run `./scripts/build.sh test` from the repository root. It runs
`swift build --build-tests` and ad-hoc signs `.build/debug/kestrel` and the
generated XCTest bundle (`.build/debug/KestrelPackageTests.xctest` or
`.build/debug/KestrelTests.xctest`) with `Kestrel.entitlements`.
It supplies a signed local XCTest runner to the boot test through
`swift test --skip-build`. Never run bare `swift test` without signing.
Require zero compiler warnings. Keep `Kestrel.entitlements` limited to
`com.apple.security.hypervisor` so ad-hoc signed binaries launch.

## Guest physical memory map

The layout follows QEMU `virt`.

| Address or register | Purpose or initial value |
| --- | --- |
| `0x0000_0000` | PFlash bank 0, 64 MiB read-only firmware XIP and boot entry with `--bios` |
| `0x0400_0000` | PFlash bank 1, 64 MiB read/write NVRAM with optional `--nvram` backing file |
| `0x0800_0000` | GICv2 distributor (64 KiB) or native GICv3 distributor |
| `0x0801_0000` | GICv2 CPU interface, size `0x10000` |
| `0x080A_0000` | Native GICv3 redistributor region, sized by Hypervisor.framework |
| `0x0900_0000` | PL011UART RX/TX, size `0x1000`, RX SPI 1 (INTID 33) |
| `0x0901_0000` | PL031RTC, size `0x1000`, alarm on SPI 2 (INTID 34) |
| `0x0903_0000` | PL061GPIO, size `0x1000`, SPI 7 (INTID 39), power button on pin 3 |
| `0x0a00_0000` | VirtIO-MMIO v2 block slot 0, size `0x1000`, SPI 16 (INTID 48) |
| `0x0a00_1000` | VirtIORNGDevice, size `0x1000`, SPI 17 (INTID 49) |
| `0x0a00_2000`–`0x0a00_8000` | Block slots 1–7, stride and size `0x1000`, SPIs 18–24 (INTIDs 50–56) |
| `0x0a00_9000` | VirtIONetDevice, size `0x1000`, SPI 25 (INTID 57) |
| `0x4000_0000` | Guest RAM base, mapped with `HV_MEMORY_READ \| HV_MEMORY_WRITE \| HV_MEMORY_EXEC` |
| `0x4008_0000` | Default raw kernel load address and entry point |
| Below the reserved stacks | Optional initrd, starting on a 4 KiB boundary |
| `dtbIPA` | `ramBase + ramSize - 0x10000`, using the page-aligned size |
| Boot CPU `X0`, `SP_EL1` (EL2h uses `SP_EL2`) | `dtbIPA` |
| `X1`, `X2`, `X3` | Zero |
| `CPSR` | `0x3c5` at EL1h (default) or `0x3c9` at EL2h, with DAIF masked |
| `SCTLR_EL1` | `0x00C5_0838`, RES1 bits set with MMU and caches disabled |
| `CPACR_EL1` | `0x0030_0000`, FP and Advanced SIMD enabled at EL0 and EL1 |

`ARM64ImageLoader` checks ELF first and delegates to `ELF64Loader`, which
loads little-endian AArch64 `PT_LOAD` segments at `p_paddr` (or `p_vaddr` if
zero), zero-fills BSS, and enters at `e_entry`. The Linux ARM64 `Image` has
a 64-byte header with `ARM\x64` magic at offset `0x38`. It loads at RAM
base plus `text_offset` (`0x80000` if zero) and zero-fills any remaining
bytes up to `image_size`. Other images load as raw binaries.

Firmware boot keeps the entry at bank 0 when a kernel is also loaded into
RAM. Stores to bank 0 trap and are discarded. The VM flushes a configured
NVRAM file atomically when `run` ends. The FDT exposes both banks in
`/flash@0` during firmware boot.

The VM reserves the top 64 KiB of RAM for the generated FDT v17 blob and
64 KiB per vCPU below it for descending stacks. CPU i starts with
its boot stack at `dtbIPA - i * 0x10000`. The initrd fits below the stacks and
starts at or above the end of the loaded kernel.

The FDT `/chosen` node includes `stdout-path` and a random 64-bit
`kaslr-seed`. It carries `bootargs` when a nonempty command line is
configured, and `linux,initrd-start` and `linux,initrd-end` for the initrd's
inclusive start and exclusive end. Each address and the seed use two
32-bit cells.

Each vCPU owns one Foundation.Thread for its full Hypervisor.framework
lifetime. Create, configure, inject IRQs, unmask the timer, run, and destroy
on that OS thread. Cross-thread wakeups use
`hv_vcpus_exit(&handle, 1)`.

`--gic 2` (default) uses GICv2. It banks interrupts 0–31 per CPU and shares SPIs 32–63. A virtual timer
exit sets PPI 27 pending on its CPU. A guest write of 27 to `GICC_EOIR`
requests a virtual timer unmask on the owning thread before its next run.

`--gic 3` creates `HardwareGICv3` after VM creation and before RAM or vCPUs.
All vCPUs set `MPIDR_EL1` before the first guest instruction. Secondary
threads park until PSCI `CPU_ON` supplies their entry and context or the VM
stops. Device callbacks pulse SPIs with `hv_gic_set_spi`. Guest MMIO that
clears the interrupt source lowers its line. Redistributors deliver PPI 27.

`--el2` requires `KestrelVersion.isEL2Supported()`. The VM enables guest EL2
before creation and boots in EL2h with `CPSR = 0x3c9` and `SP_EL2` set.
The FDT selects the SMC conduit for PSCI at EL2. HVC enters the guest's EL2
exception vector, where a guest hypervisor can handle nested calls.

`PL011UART` buffers up to 4096 RX bytes. Pending unmasked RX raises SPI 1.
`PL031RTC` exposes Unix time in seconds with a guest-adjustable offset.
`PL061GPIO` signals the power button through pin 3 and is described by
`/pl061@9030000` and `/gpio-keys/poweroff`. In an interactive terminal,
`Ctrl-A p` latches the pin interrupt for guest handling.
`VirtIORNGDevice` fills writable buffers with entropy on a queue of up to 64
descriptors. VirtIO-Blk supports up to eight drives in attachment order.
Each drive has a queue of up to 256 descriptors and uses 512-byte sectors.
A flush synchronizes its backing store. The FDT exposes one `virtio,mmio` node
per attached drive and always exposes the RNG node. VirtIO used-ring
interrupts target CPU 0 by default.

`VirtIONetDevice` uses RX queue 0 and TX queue 1 with 12-byte
`virtio_net_hdr_v1` headers. The FDT exposes the Ethernet node when a
`NetworkBackend` is attached. `--net user` uses vmnet shared NAT and requires
host vmnet access. `--net loopback` reflects frames in memory.

VirtIO-Blk, VirtIO-RNG, and VirtIO-Net share the `VirtQueue` split-ring engine
and advertise `VIRTIO_F_INDIRECT_DESC` (bit 28) for indirect descriptor tables.

## vCPU traps

- `EC = 0x24` is a Data Abort from a lower EL. Decode `ISV` (bit 24),
  `SAS` (bits 23:22), `SRT` (bits 20:16, 31 is XZR), and `WNR` (bit 6).
  Dispatch MMIO using `exit.exception.physical_address` and advance
  `HV_REG_PC` by 4 after handling the access.
- `EC = 0x16` is an AArch64 HVC. For `HVC #0`, dispatch PSCI by `X0`.
  Leave `PC` alone because hardware already placed `PC + 4` in `ELR_EL2`.
- `EC = 0x17` is an AArch64 SMC. In EL2 mode, advance PC by 4 and dispatch PSCI.
- `hv_vcpu_set_trap_debug_exceptions` routes debug exceptions to the host.
  `EC = 0x3C` is an AArch64 `BRK` and leaves `PC` at the instruction.
  `EC = 0x32` is a software-step exception from a lower EL. Arm the step with
  `MDSCR_EL1.SS` (bit 0) and `CPSR.SS` (bit 21) on the selected vCPU.
- Unhandled exceptions and unmapped MMIO aborts print a `GuestCrashReport`
  to stderr with the syndrome, fault IPA, EL1 state, and `X0` through `X30`.

## Guest debugging

`--gdb <port>` starts `GDBStubServer` on IPv4 loopback. Add `--freeze` to
pause at guest entry. `DebugController` parks active vCPUs on a stop and
runs register requests on each vCPU's owning thread. Memory requests use
guest RAM IPAs. Software breakpoints patch aligned AArch64 instructions
with `BRK #0` and restore the original words on removal or detach.

## PSCI

| Function ID | PSCI call | Result |
| --- | --- | --- |
| `0x8400_0000` | `PSCI_VERSION` | Returns `0x0001_0001` in `X0` |
| `0xC400_0003`, `0x8400_0003` | `CPU_ON` | Starts CPU `X1` at `X2` with context `X3` in its `X0` |
| `0x8400_0008` | `SYSTEM_OFF` | Stops the VM with `.systemOff` |
| `0x8400_0009` | `SYSTEM_RESET` | Stops the VM with `.systemReset` |
| `0x8400_000A` | `PSCI_FEATURES` | Returns zero in `X0` if `X1` is one of these function IDs |

Unsupported HVC calls and PSCI feature queries return `0xFFFF_FFFF_FFFF_FFFF`
in `X0`.

## Git and code

- Commit exactly one file at a time. Stage the exact path and use
  Conventional Commits with `feat`, `fix`, `test`, `build`, `docs`, or `refactor`.
- Restrict code comments to `// SAFETY:` invariants for unsafe pointers and FFI
  and brief hardware register, bitfield, or `ESR_EL2` notes.
