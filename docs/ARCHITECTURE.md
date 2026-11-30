# Architecture

Kestrel runs AArch64 guests on Apple Silicon using Hypervisor.framework on
macOS 26 or later. It uses Swift 6 and Apple system frameworks, with
vmnet.framework providing optional shared networking and zero external Swift
package dependencies. Hypervisor.framework runs guest instructions and maps
guest physical memory. Kestrel supplies the boot environment, emulated devices,
and host console and debugger interfaces.

## Modules

| Location | Responsibility |
| --- | --- |
| [`VirtualMachine.swift`](../Sources/KestrelCore/VirtualMachine.swift), [`GuestMemory.swift`](../Sources/KestrelCore/GuestMemory.swift), [`DeviceTreeBuilder.swift`](../Sources/KestrelCore/DeviceTreeBuilder.swift) | VM lifecycle, guest RAM, protected boot reservations, and FDT generation |
| [`VirtualCPU.swift`](../Sources/KestrelCore/VirtualCPU.swift), [`MMIODispatcher.swift`](../Sources/KestrelCore/MMIODispatcher.swift) | vCPU lifecycle, boot registers, exception dispatch, PSCI, and MMIO routing |
| [`GICv2.swift`](../Sources/KestrelCore/GICv2.swift), [`HardwareGICv3.swift`](../Sources/KestrelCore/HardwareGICv3.swift) | Software GICv2 and configuration of the native GICv3 |
| [`ELF64Loader.swift`](../Sources/KestrelCore/ELF64Loader.swift), [`ARM64ImageLoader.swift`](../Sources/KestrelCore/ARM64ImageLoader.swift), [`PFlashDevice.swift`](../Sources/KestrelCore/PFlashDevice.swift) | Kernel loading and dual-bank firmware flash |
| [`VirtQueue.swift`](../Sources/KestrelCore/VirtQueue.swift), [`VirtIOBlockDevice.swift`](../Sources/KestrelCore/VirtIOBlockDevice.swift), [`VirtIORNGDevice.swift`](../Sources/KestrelCore/VirtIORNGDevice.swift), [`VirtIONetDevice.swift`](../Sources/KestrelCore/VirtIONetDevice.swift) | VirtIO-MMIO v2 transport, split virtqueues, block, entropy, and Ethernet |
| [`BlockStorage.swift`](../Sources/KestrelCore/BlockStorage.swift), [`NetworkBackend.swift`](../Sources/KestrelCore/NetworkBackend.swift) | Backing storage and host networking |
| [`PL011UART.swift`](../Sources/KestrelCore/PL011UART.swift), [`PL031RTC.swift`](../Sources/KestrelCore/PL031RTC.swift), [`PL061GPIO.swift`](../Sources/KestrelCore/PL061GPIO.swift) | PrimeCell UART, RTC, and GPIO |
| [`GDBStubServer.swift`](../Sources/KestrelCore/GDBStubServer.swift), [`GDBSession.swift`](../Sources/KestrelCore/GDBSession.swift), [`GDBPacketCodec.swift`](../Sources/KestrelCore/GDBPacketCodec.swift), [`DebugController.swift`](../Sources/KestrelCore/DebugController.swift) | GDB Remote Serial Protocol, breakpoints, and vCPU stop and register coordination |
| [`GuestCrashReport.swift`](../Sources/KestrelCore/GuestCrashReport.swift), [`HypervisorError.swift`](../Sources/KestrelCore/HypervisorError.swift) | Guest register dumps and framework and emulation errors |
| [`KestrelCLI.swift`](../Sources/kestrel/KestrelCLI.swift), [`TerminalInputBridge.swift`](../Sources/kestrel/TerminalInputBridge.swift) | Argument parsing, VM setup, and host stdin forwarding to the UART |

## Lifecycle and synchronization

Each `hv_vcpu_t` has one owning `Foundation.Thread` for its entire lifetime.
That thread creates, configures, runs, and destroys the vCPU, updates its
interrupt and timer state, and services debugger register requests. Other
threads wake a running vCPU with `hv_vcpus_exit(&handle, 1)`. The VM uses
`NSCondition` to coordinate startup, PSCI boot targets, and shutdown. Devices
such as the RTC, GPIO, and VirtIO queues use `OSAllocatedUnfairLock` to protect
shared state. Shutdown wakes parked threads and kicks running vCPUs, waits for
the vCPU threads to finish, and flushes file-backed NVRAM.

Under `--gic 2`, a secondary vCPU is created on demand through PSCI `CPU_ON`.
Under `--gic 3`, `VirtualMachine` creates the hardware GIC after VM creation and
before mapping RAM or creating vCPUs. All vCPUs are created and set `MPIDR_EL1`
before CPU 0 executes its first instruction. Secondaries park until `CPU_ON`
provides an entry point and context or until the VM shuts down.

## vCPU exits

`VirtualCPU` processes the exit record returned by `hv_vcpu_run` on its owning
thread. For `HV_EXIT_REASON_EXCEPTION`, bits 31:26 of the syndrome select the
exception class (`EC`).

| `EC` | Handling |
| --- | --- |
| `0x24` | Data Abort from a lower EL. Requires `ISV` (bit 24) and decodes `SAS` (bits 23:22), `SSE` (bit 21), `SRT` (bits 20:16), `SF` (bit 15), and `WnR` (bit 6). Dispatches at the exit's physical address, masks stores to the access width, and writes back loads with the specified extension and register width. Register 31 acts as the zero register. Advances `PC` by 4 after a successful access. |
| `0x16` | AArch64 HVC in the default mode. Dispatches PSCI on `HVC #0` using `X0`. Kestrel leaves the returned `PC` as provided by the framework. |
| `0x17` | AArch64 SMC in `--el2` mode. Advances `PC` by 4 and dispatches PSCI on `SMC #0`. |
| `0x3C` | AArch64 `BRK`. The debugger stops at the trapping instruction. |
| `0x32` | Software-step exception from a lower EL. Clears the step state and reports the stop to the debugger. |

Unmapped MMIO and unhandled exceptions terminate the VM after reporting
architectural state to stderr. See the [debugging guide](DEBUGGING.md).

`HV_EXIT_REASON_VTIMER_ACTIVATED` arrives with the virtual timer masked. With
GICv2, Kestrel pends INTID 27 on the owning CPU and unmasks the timer on that
thread before the next run after the guest ends the interrupt via `GICC_EOIR`.
With native GICv3, the redistributor delivers the timer interrupt and Kestrel
unmasks the timer immediately if the framework reports a timer exit.
`HV_EXIT_REASON_CANCELED` returns control to the run loop, which rechecks
shutdown, debugger, and pending interrupt state before entering the guest again.
