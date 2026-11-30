# Boot protocol

The CLI requires `--kernel`, `--bios`, or both. Kestrel probes a kernel
payload for ELF64 first, then for a Linux ARM64 `Image`, and otherwise
loads it as a flat binary. When firmware and a kernel are supplied together,
Kestrel loads the kernel into RAM and retains the firmware boot entry.

## Payload formats

### AArch64 ELF64

`ELF64Loader` accepts little-endian ELF64 with `e_machine = EM_AARCH64`
(`0x00B7`). `ET_EXEC` and `ET_DYN` use the same fixed-address loading path.
The loader reads program headers directly and applies no dynamic relocations
or load bias. It imposes no `e_type` filter.

For each `PT_LOAD` with nonzero `p_memsz`, the loader copies `p_filesz`
bytes from `p_offset` to `p_paddr`, falling back to `p_vaddr` if `p_paddr`
is zero. It zeroes the remaining `p_memsz - p_filesz` bytes, including BSS.
It validates the program header table, each segment's file extent, and each
segment's guest RAM extent. At least one nonempty `PT_LOAD` is required,
and `e_entry` must be inside a loaded segment. The initial `PC` is `e_entry`.

### Linux ARM64 Image

`ARM64ImageLoader` recognizes a 64-byte header with `ARM\x64` magic
(`0x644d5241` as a little-endian word) at offset `0x38`.

| Header offset | Field | Handling |
| --- | --- | --- |
| `0x08` | `text_offset` | Load and enter at RAM base plus this offset. Zero selects `0x80000`. |
| `0x10` | `image_size` | Reserve the larger of this size and the file size. Zero-fill any bytes beyond the file up to `image_size`. |
| `0x18` | `flags` | Bit 0 must be clear for a little-endian kernel. |

### Flat binary

The CLI loads the bytes at `0x4008_0000` and sets the initial `PC` to that
address. Link or assemble the payload for this entry point.

### PFlash firmware

`--bios <path>` maps a 1-byte to 64 MiB firmware image into a zero-padded,
64 MiB read-only executable bank at `0x0000_0000`. The boot CPU starts there.
Stores to bank 0 trap and are absorbed, including writes from CFI probe
sequences. The flash model provides mapped bytes and store absorption for
bank 0. Bank 1 behaves as memory-backed NVRAM.

Bank 1 is a 64 MiB read/write mapping at `0x0400_0000`. With
`--nvram <path>`, Kestrel initializes a missing file, pads a short file with
zeros, and atomically writes the bank when `VirtualMachine.run` ends. Without
`--nvram`, changes are volatile. The FDT exposes both banks in `/flash@0`
with `compatible = "cfi-flash"` and `bank-width = <4>`.

## Device tree handoff

Kestrel builds an FDT v17 blob at `dtbIPA = ramEnd - 0x10000`, using the
page-aligned RAM size. The boot CPU receives `dtbIPA` in `X0`. The `/chosen`
node has these properties.

| Property | Value |
| --- | --- |
| `stdout-path` | `/pl011@9000000` |
| `bootargs` | Nonempty command line passed with `--append` |
| `linux,initrd-start` | Inclusive start IPA when an initrd is supplied |
| `linux,initrd-end` | Exclusive end IPA when an initrd is supplied |
| `kaslr-seed` | Random 64-bit value generated for each VM run |

The initrd addresses and the seed each occupy two 32-bit cells, most
significant cell first. See the [guest RAM layout](MEMORY_MAP.md#ram-layout)
for stack and initrd placement.

## Initial CPU state

`--el2` requires host support as reported by `KestrelVersion.isEL2Supported()`.
Kestrel enables guest EL2 in the VM configuration before creating the VM.
Both modes start with DAIF masked and `X1` through `X3` set to zero.

| Register | Default EL1h | `--el2` EL2h |
| --- | --- | --- |
| `CPSR` | `0x3c5` | `0x3c9` |
| `X0` on CPU 0 | `dtbIPA` | `dtbIPA` |
| Stack pointer on CPU 0 | `SP_EL1 = dtbIPA` | `SP_EL2 = dtbIPA` |
| `SCTLR_EL1` | `0x00C5_0838` | — |
| `CPACR_EL1` | `0x0030_0000`, enabling FP and Advanced SIMD at EL0 and EL1 | — |
| `HCR_EL2` | — | `0x8000_0000` |
| `SCTLR_EL2` | — | `0x30C5_0830` |
| `CPTR_EL2` | — | `0x0000_33FF` |
| `CNTHCTL_EL2` | — | `0x3` |

## PSCI 1.1

The `/psci` FDT node selects `hvc` in the default mode and `smc` with
`--el2`. The boot guest invokes `HVC #0` in EL1 or `SMC #0` in EL2, with
the function ID in `X0`. With guest EL2 enabled, a guest HVC enters the
guest's EL2 vector table for handling by the guest hypervisor.

| Function ID | Call | Result |
| --- | --- | --- |
| `0x8400_0000` | `PSCI_VERSION` | Returns `0x0001_0001` in `X0`. |
| `0x8400_000A` | `PSCI_FEATURES` | Returns zero in `X0` if the function ID in `X1` is implemented, or `-1` otherwise. |
| `0xC400_0003`, `0x8400_0003` | `CPU_ON` | Uses the low byte of `X1` to select a vCPU, takes its entry IPA from `X2`, and passes the context in `X3` as the secondary's initial `X0`. Returns zero on success. |
| `0x8400_0008` | `SYSTEM_OFF` | Ends the run with `.systemOff`. |
| `0x8400_0009` | `SYSTEM_RESET` | Ends the run with `.systemReset`. |

Unknown function IDs and nonzero HVC or SMC immediates return `-1` in `X0`.
For `CPU_ON`, the secondary starts with its own reserved stack. Both
`SYSTEM_OFF` and `SYSTEM_RESET` terminate the CLI with status 0.
