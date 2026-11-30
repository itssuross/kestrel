# Device reference

See the [memory map](MEMORY_MAP.md) for register windows and interrupt
assignments. The FDT describes the devices present in each VM.

## PrimeCell peripherals

PL011, PL031, and PL061 share the FDT's 24 MHz fixed APB clock with phandle
`2`. PL011 uses it for both `uartclk` and `apb_pclk`.

### PL011 UART

Reads from `UARTDR` consume the oldest byte in the 4096-byte RX FIFO. Writes
send the low byte directly to the host sink, which defaults to stdout. The
transmit FIFO is reported empty. `UARTFR` also exposes RX-empty and RX-full
flags. Receive data sets the RX interrupt flag (bit 4). When enabled in
`UARTIMSC`, it raises SPI 1 (INTID 33). Reading the last byte clears the RX
interrupt source.

### PL031 RTC

`RTCDR` reports 32-bit Unix epoch seconds. A guest write to `RTCLR` adjusts
the guest clock's offset relative to host wall time. `RTCMR` sets the alarm
match value, and `RTCIMSC` masks the alarm on SPI 2 (INTID 34). A nonzero
write to `RTCMR` also sets raw status immediately. Kestrel schedules a host
wall-clock timer for an unmasked future match. `RTCICR` clears raw status.

### PL061 GPIO

The `GPIODATA` window uses address bits 9:2 as a pin mask. Reads return the
selected bits and writes affect selected output pins. `GPIOIS`, `GPIOIBE`,
and `GPIOIEV` select edge or level detection and its polarity or edge mode.
`GPIOIE` masks delivery, `GPIORIS` and `GPIOMIS` report status, and `GPIOIC`
clears latched edges. GPIO interrupts use SPI 7 (INTID 39).

`/gpio-keys/poweroff` references active-high pin 3 on `/pl061@9030000` and
advertises `KEY_POWER` (`116`) with a `10 ms` `debounce-interval`. The console's
`Ctrl-A p` raises the pin for `15 ms`. Guests can detect both edges when
configured to do so. The guest handles the resulting power request and can
call PSCI `SYSTEM_OFF`.

## Interrupt controllers and virtual timer

`--gic 2` selects the software GICv2. Each vCPU has banked SGI and PPI state
and sees its own MMIO CPU interface state. SPIs are shared and can be routed
through the distributor. The guest acknowledges interrupts with `GICC_IAR`
and ends them with `GICC_EOIR`.

`--gic 3` uses the Apple Silicon in-kernel GICv3 via `hv_gic_create`. The
framework handles distributor and redistributor accesses and delivers IRQs to
the vCPUs. Device callbacks update SPI lines through `hv_gic_set_spi`. Guest
MMIO that clears a device interrupt source lowers its line. Guests route SPIs
by affinity and use `ICC_IAR1_EL1` and `ICC_EOIR1_EL1` for Group 1 interrupts.

The ARMv8 Generic Virtual Timer delivers INTID 27 (PPI 11 in the FDT) to the
owning vCPU. With GICv2, a timer exit sets the pending PPI, and writing 27 to
`GICC_EOIR` schedules the framework timer unmask. With GICv3, the native
redistributor delivers the interrupt.

## VirtIO-MMIO v2

The block, entropy, and Ethernet devices share `VirtIOMMIOTransport` for
feature negotiation, queue selection, device status, and interrupt status and
acknowledgment. Drivers negotiate `VIRTIO_F_VERSION_1`. The transport clears
`FEATURES_OK` if the feature set is unsupported. Queue processing requires
`FEATURES_OK` and `DRIVER_OK`, with `FAILED` and `DEVICE_NEEDS_RESET` clear.
Queue failures latch `DEVICE_NEEDS_RESET` and signal a configuration interrupt.
Writing zero to device status resets the transport and queues.

`VirtQueue` reads the descriptor table and available ring in guest RAM and
publishes completions to the used ring. The drivers can negotiate
`VIRTIO_F_INDIRECT_DESC` (`1 << 28`) to submit an indirect table through a
single descriptor. The transport sets used-buffer interrupt status on
completion. The guest acknowledges it through the MMIO interrupt-ack register.

| Device | Queues and operation |
| --- | --- |
| `VirtIOBlockDevice` | Up to eight raw disk images in attachment order with `--drive <path[:ro\|:rw]>`. Each disk has one queue of up to 256 descriptors and uses 512-byte sectors. Read/write disks update the backing file in place, and flush calls `fsync`. Read-only disks advertise that capability and reject writes. |
| `VirtIORNGDevice` | One queue of up to 64 descriptors. Fills device-writable buffers with host entropy from `arc4random_buf`. |
| `VirtIONetDevice` | RX queue 0 and TX queue 1, each with up to 256 descriptors. Frames carry a 12-byte `virtio_net_hdr_v1` header. The FDT exposes the network transport when a backend is attached. |

`--net user` connects VirtIO-Net to Apple vmnet.framework in shared NAT mode
and requires host vmnet access. `--net loopback` reflects transmitted frames
to the guest in memory. See the [privilege model](../SECURITY.md#privilege-model).

## PFlash

PFlash provides firmware execute-in-place and a separate bank for variables.
See [PFlash firmware](BOOT_PROTOCOL.md#pflash-firmware) for mapping and
persistence details.
