# Guest debugging

## Attach LLDB or GDB

Start a guest with the GDB Remote Serial Protocol (RSP) server on IPv4
loopback. `--freeze` pauses at guest entry until the debugger resumes it.
Omit `--freeze` to let the guest run before attaching.

```sh
kestrel --kernel ./kernel.bin --gdb 1234 --freeze
```

In LLDB, connect and set a breakpoint four bytes past the default raw image
entry. The numeric address in this example assumes the guest executes from
its physical RAM address.

```text
(lldb) gdb-remote 127.0.0.1:1234
(lldb) breakpoint set --address 0x40080004
(lldb) continue
(lldb) register read x4 pc
(lldb) thread step-inst
```

With `aarch64-elf-gdb` or another GDB build with AArch64 support, use the same
address. `target remote :1234` connects to the local server.

```text
(gdb) set architecture aarch64
(gdb) target remote 127.0.0.1:1234
(gdb) break *0x40080004
(gdb) continue
(gdb) info registers x4 pc
(gdb) stepi
```

The stub accepts one client at a time. `DebugController` parks executing
vCPUs on a stop and handles register access on each vCPU's owning thread.
RSP memory and breakpoint addresses are guest physical RAM IPAs. If the
kernel uses virtual addresses, translate addresses before using them with
the stub.

## RSP commands

| Commands | Operation |
| --- | --- |
| `?`, raw `Ctrl-C` (`0x03`) | Request the stop reason or interrupt the guest. |
| `qSupported`, `QStartNoAckMode` | Negotiate capabilities and disable packet acknowledgments. |
| `qXfer:features:read:target.xml:<offset>,<size>` | Read the AArch64 target description. |
| `qfThreadInfo`, `qsThreadInfo`, `qC`, `T`, `Hg`, `Hc` | Enumerate, query, and select vCPU threads. |
| `g` / `G`, `p` / `P` | Read or write all core registers or one register on the selected vCPU. |
| `m` / `M` | Read or write guest physical RAM. |
| `Z0` / `z0` | Insert or remove a four-byte software breakpoint. |
| `c`, `s`, `vCont?`, `vCont;c`, `vCont;s` | Continue the VM or step one vCPU. |
| `D`, `k` | Detach and resume, or shut down the VM. |

Software breakpoints replace aligned AArch64 instruction words with `BRK #0`
(`0xD420_0000`). The `EC = 0x3C` exit reports the breakpoint with `PC` at
that instruction. Kestrel saves the original word and restores it when the
breakpoint is removed or the debugger detaches. Instruction stepping sets
`MDSCR_EL1.SS` (bit 0) and `CPSR.SS` (bit 21) on the selected vCPU. A
software-step exception from a lower EL uses `EC = 0x32`.

## Crash reports

Unhandled guest exceptions, including unmapped MMIO and `BRK` with the stub
disabled, produce a `GuestCrashReport` on stderr. The dump names the vCPU
and exception class. It shows `ESR_EL2` and its decoded `EC` and `ISS`, the
fault IPA (`FAR_IPA`), `PC`, `CPSR`, `SP_EL1`, `ELR_EL1`, `ESR_EL1`, and
`X0` through `X30`. Use `PC` to locate the trapping instruction in the guest
image. For a data abort, compare `FAR_IPA` with the [memory map](MEMORY_MAP.md).

## Serial console controls

When stdin is a terminal, Kestrel switches it to raw mode and forwards it to
the PL011 UART. UART output goes to stdout.

| Key sequence | Result |
| --- | --- |
| `Ctrl-A x` | Requests immediate VM exit through the host shutdown path. |
| `Ctrl-A p` | Presses the virtual PL061 power button so the guest can shut down gracefully. |
| `Ctrl-A Ctrl-A` | Sends one literal `0x01` byte. |
| `Ctrl-A a` | Sends `0x01` followed by the literal `a`. |

Piped stdin is forwarded as bytes without interpreting the shortcuts. Use
`--no-stdin` to disable forwarding in automated or non-interactive runs.
