# Guest physical memory map

Kestrel uses QEMU `virt` base addresses for its AArch64 guest physical address
space. Addresses below are intermediate physical addresses (IPAs).

## Address ranges

| Base IPA | Size | Use |
| --- | --- | --- |
| `0x0000_0000` | 64 MiB | PFlash bank 0 with `--bios`. Read-only execute-in-place firmware and boot entry. |
| `0x0400_0000` | 64 MiB | PFlash bank 1. Read/write NVRAM with optional `--nvram` file backing. |
| `0x0800_0000` | `0x10000` for GICv2, framework-reported for GICv3 | Interrupt distributor for the selected GIC. |
| `0x0801_0000` | `0x10000` | GICv2 CPU interface. |
| `0x080A_0000` | Framework-reported redistributor region size | Native GICv3 redistributors. |
| `0x0900_0000` | `0x1000` | PL011 UART. |
| `0x0901_0000` | `0x1000` | PL031 RTC. |
| `0x0903_0000` | `0x1000` | PL061 GPIO. |
| `0x0a00_0000` | `0x1000` | VirtIO-Blk slot 0. |
| `0x0a00_1000` | `0x1000` | VirtIO-RNG. |
| `0x0a00_2000`–`0x0a00_8000` | `0x1000` per slot, `0x1000` stride | VirtIO-Blk slots 1–7. |
| `0x0a00_9000` | `0x1000` | VirtIO-Net. |
| `0x4000_0000` and above | Configured RAM rounded up to the host page size | Guest RAM, mapped read/write/execute. |

The FDT describes both flash banks when firmware is loaded, one block node
per attached disk, and the Ethernet node when a network backend is attached.

## RAM layout

```text
Higher IPA
ramEnd                                 Exclusive end of mapped RAM
  ┌──────────────────────────────────┐
  │ FDT v17 blob and reserved space  │ 64 KiB
  ├──────────────────────────────────┤ dtbIPA = ramEnd - 0x10000
  │ CPU 0 stack, grows downward      │ 64 KiB
  │ Subsequent vCPU stacks           │ 64 KiB each, in CPU index order
  ├──────────────────────────────────┤ dtbIPA - (cpuCount * 0x10000)
  │ Optional initrd, 4 KiB aligned   │ Placed just below the stacks
  │ Free RAM                         │
  │ Kernel bytes and zero-fill      │ Default load IPA 0x4008_0000
  └──────────────────────────────────┘ RAM base 0x4000_0000
Lower IPA
```

CPU `i` starts with its stack pointer at `dtbIPA - i * 0x10000`. The initrd
reservation rounds the file size up to 4 KiB and its start must be at or
above the end of the loaded kernel. The initrd range in the FDT counts the
actual file bytes. ELF64 segments start at their declared IPAs and zero-fill
BSS. A Linux `Image` uses its `text_offset`, defaulting to `0x80000`, and
zero-fills any declared in-memory tail beyond the file. See the
[boot protocol](BOOT_PROTOCOL.md) for entry-point details.

## Interrupt assignments

The GIC device-tree binding numbers PPIs from INTID 16 and SPIs from INTID 32.
The architectural virtual timer is PPI 11 in that numbering and INTID 27.

| Source | GIC interrupt | INTID | Delivery |
| --- | --- | --- | --- |
| Software-generated interrupts | SGI 0–15 | 0–15 | CPUs selected by the sender |
| ARMv8 Generic Virtual Timer | PPI 11 | 27 | Owning vCPU |
| PL011 UART RX | SPI 1 | 33 | CPU 0 by default |
| PL031 RTC alarm | SPI 2 | 34 | CPU 0 by default |
| PL061 GPIO | SPI 7 | 39 | CPU 0 by default |
| VirtIO-Blk slot 0 | SPI 16 | 48 | CPU 0 by default |
| VirtIO-RNG | SPI 17 | 49 | CPU 0 by default |
| VirtIO-Blk slots 1–7 | SPI 18–24 | 50–56 | CPU 0 by default |
| VirtIO-Net | SPI 25 | 57 | CPU 0 by default |

With software GICv2, INTIDs 0–31 are banked per CPU and INTIDs 32–63 are
shared. With native GICv3, the guest can route SPIs by affinity. See the
[device reference](DEVICES.md) for interrupt handling.
