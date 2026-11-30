# Kestrel v0.13.0

Kestrel is a native macOS hypervisor for Apple Silicon. It runs AArch64
Linux kernels and firmware using Apple's Hypervisor.framework. The runtime
is written in Swift 6 with zero external Swift package dependencies.

- Boot Linux ARM64 `Image`, AArch64 ELF64, and raw binaries, or boot ARM64
  firmware such as QEMU `virt` UEFI from dual-bank PFlash with persistent NVRAM.
- Run up to eight vCPUs with software GICv2 or native GICv3. On supported
  hosts, start a guest hypervisor at EL2.
- Attach VirtIO-MMIO v2 block devices, use the built-in entropy device, and
  connect VirtIO Ethernet through vmnet shared NAT or in-memory loopback.
- Use the interactive PL011 serial console, PL031 RTC, and PL061 GPIO power
  button. Inspect the guest with the GDB stub from LLDB or GDB.

## Install

Kestrel requires an Apple Silicon Mac running macOS 26 or later. Building
from source requires Swift 6.2 or later and the macOS SDK.

### GitHub release archive

Download `kestrel-v0.13.0-arm64-macos.tar.gz` from the
[v0.13.0 release](https://github.com/itssuross/kestrel/releases/tag/v0.13.0).
The archive contains the ad-hoc signed executable, signing entitlements,
license, and README.

```sh
tar -xzf kestrel-v0.13.0-arm64-macos.tar.gz
cd kestrel-v0.13.0-arm64-macos
codesign --verify --strict kestrel
```

If your browser added `com.apple.quarantine`, clear it after verifying the
archive came from the official release, then run the binary.

```sh
xattr -d com.apple.quarantine kestrel
./kestrel --version
```

### Homebrew tap

When the `itssuross/tap` tap publishes a `kestrel` formula, install it with
Homebrew. Until then, use the release archive or build from source.

```sh
brew tap itssuross/tap && brew install kestrel
```

If your installed binary needs to be signed again, use `Kestrel.entitlements`
from the matching release archive or source checkout.

```sh
codesign --entitlements Kestrel.entitlements --force -s - "$(brew --prefix kestrel)/bin/kestrel"
kestrel --version
```

### Build from source

```sh
git clone https://github.com/itssuross/kestrel.git
cd kestrel
./scripts/build.sh
.build/debug/kestrel --version
./scripts/build.sh test
```

The script signs the debug binary and test bundle. Test mode also signs a
local XCTest runner to run the hardware suite. To build a signed release
archive in `.build/dist/`, use `./scripts/package-release.sh`. See the
[contributing guide](CONTRIBUTING.md) for toolchain details.

## Run a guest

Use the `kestrel` executable from your installation. For the archive or
source build, use `./kestrel` or `.build/debug/kestrel`, respectively.

```sh
kestrel --kernel ./kernel.bin
kestrel --kernel ./kernel.elf --cpus 2
kestrel --kernel ./Image --ram-mb 256 --initrd ./initramfs.cpio.gz \
  --append 'console=ttyAMA0 rdinit=/init'
kestrel --bios ./QEMU_EFI.fd --nvram ./QEMU_VARS.fd --ram-mb 256
kestrel --kernel ./Image --cpus 2 --gic 3
kestrel --kernel ./hypervisor.elf --gic 3 --el2
kestrel --kernel ./kernel.bin --gdb 1234 --freeze
```

Repeat `--drive` to attach existing raw disks in command-line order, such
as `--drive ./disk.img:rw --drive ./seed.img:ro`. Use `--net user` for
shared NAT when the host grants vmnet access, or `--net loopback` for
in-memory Ethernet loopback without elevation.

UART output goes to stdout. With an interactive terminal, press `Ctrl-A p`
to signal the guest power button, `Ctrl-A x` to stop the VM, or `Ctrl-A`
twice to send one literal `Ctrl-A` byte.

## CLI options

Use at least one of `--kernel` and `--bios` to boot. `--help`, `--version`,
and `-V` work without a boot image.

| Option | Description |
| --- | --- |
| `--kernel <path>` | Load an AArch64 ELF64, Linux `Image`, or raw ARM64 kernel. |
| `--bios <path>` | Boot ARM64 firmware from PFlash bank 0. With `--kernel`, firmware remains the entry point. |
| `--nvram <path>` | Persist PFlash bank 1 in a 64 MiB file. Requires `--bios` and a separate path. |
| `--initrd <path>` | Load an initial ramdisk into guest RAM. |
| `--append <cmdline>` | Set `/chosen/bootargs`. Quote the command line as one argument. |
| `--ram-mb <mb>` | Guest RAM in MiB. Defaults to 64. |
| `--cpus <count>` | Number of vCPUs, from 1 to 8. Defaults to 1. |
| `--gic <2\|3>` | Select software GICv2 (default) or native GICv3. |
| `--el2` | Boot at EL2h on hosts with guest EL2 support. |
| `--drive <path[:ro\|:rw]>` | Attach an existing raw VirtIO disk. Repeat up to eight times. Unsuffixed paths default to read/write. |
| `--drive-readonly` | Default unsuffixed drives to read-only. Explicit suffixes take precedence. Requires `--drive`. |
| `--net <none\|user\|loopback>` | Select no network (default), vmnet shared NAT, or in-memory loopback. |
| `--mac <xx:xx:xx:xx:xx:xx>` | Set the guest Ethernet MAC. Defaults to `52:54:00:4B:53:01`. |
| `--gdb <port>` | Listen for GDB or LLDB on `127.0.0.1`, port 1–65535. |
| `--freeze` | Pause at guest entry until the debugger resumes. Requires `--gdb`. |
| `--no-stdin` | Disable serial input forwarding. |
| `--verbose` | Print the image format, entry IPA, DTB IPA, and VM configuration to stderr. |
| `--version`, `-V` | Print the Kestrel version and exit. |
| `--help` | Print usage and exit. |

## Documentation

The full manual is also available in the
[v0.13.0 source tree](https://github.com/itssuross/kestrel/tree/v0.13.0/docs).

| Guide | Topics |
| --- | --- |
| [Architecture](docs/ARCHITECTURE.md) | Modules, vCPU thread ownership, and trap dispatch |
| [Memory map](docs/MEMORY_MAP.md) | Guest addresses, RAM layout, and interrupt assignments |
| [Boot protocol](docs/BOOT_PROTOCOL.md) | Kernel formats, firmware handoff, EL1/EL2 state, and PSCI |
| [Device reference](docs/DEVICES.md) | PrimeCell, GIC, virtual timer, PFlash, and VirtIO |
| [Debugging](docs/DEBUGGING.md) | LLDB, GDB, crash diagnostics, and terminal controls |

See [Contributing](CONTRIBUTING.md), the [Security Policy](SECURITY.md), and
the [Code of Conduct](CODE_OF_CONDUCT.md) for project workflows.

## License

Kestrel is distributed under the [MIT License](LICENSE).
