import Foundation

extension PL011UART {
    public static let defaultBaseAddress = PL011UART().baseAddress
    public static let defaultSize = PL011UART().size
}

public enum DeviceTreeBuilder {
    public static func buildVirtDTB(
        ramBase: UInt64,
        ramSize: UInt64,
        uartBase: UInt64 = PL011UART.defaultBaseAddress,
        uartSize: UInt64 = PL011UART.defaultSize,
        cpuCount: Int = 1,
        gicVersion: Int = 2,
        hardwareGICv3: HardwareGICv3? = nil,
        el2Enabled: Bool = false,
        virtioBlockSlots: [(baseAddress: UInt64, spi: UInt32)] = [],
        hasVirtIONet: Bool = false,
        hasFlash: Bool = false,
        bootargs: String? = nil,
        initrdRange: Range<UInt64>? = nil,
        kaslrSeed: UInt64 = 0
    ) -> Data {
        precondition((1...8).contains(cpuCount))
        let uartNode = "pl011@\(String(uartBase, radix: 16))"
        var tree = Structure()
        tree.beginNode("")
        tree.property("#address-cells", [2])
        tree.property("#size-cells", [2])
        tree.property("compatible", "linux,dummy-virt")
        tree.property("interrupt-parent", [1])
        tree.property("model", "Kestrel ARM64 Virtual Machine")

        tree.beginNode("chosen")
        tree.property("stdout-path", "/\(uartNode)")
        if let bootargs, !bootargs.isEmpty {
            tree.property("bootargs", bootargs)
        }
        if let initrdRange {
            tree.property("linux,initrd-start", cells(initrdRange.lowerBound))
            tree.property("linux,initrd-end", cells(initrdRange.upperBound))
        }
        tree.property("kaslr-seed", cells(kaslrSeed))
        tree.endNode()

        tree.beginNode("cpus")
        tree.property("#address-cells", [1])
        tree.property("#size-cells", [0])
        for i in 0..<cpuCount {
            tree.beginNode("cpu@\(i)")
            tree.property("device_type", "cpu")
            tree.property("compatible", "arm,arm-v8")
            tree.property("reg", [UInt32(i)])
            tree.property("enable-method", "psci")
            tree.endNode()
        }
        tree.endNode()

        tree.beginNode("memory@\(String(ramBase, radix: 16))")
        tree.property("device_type", "memory")
        tree.property("reg", cells(ramBase) + cells(ramSize))
        tree.endNode()

        if hasFlash {
            let bankSize = cells(UInt64(PFlashDevice.bankSize))
            tree.beginNode("flash@0")
            tree.property("compatible", "cfi-flash")
            tree.property("reg", cells(PFlashDevice.bank0BaseIPA) + bankSize + cells(PFlashDevice.bank1BaseIPA) + bankSize)
            tree.property("bank-width", [4])
            tree.endNode()
        }

        precondition(gicVersion == 2 || gicVersion == 3)
        tree.beginNode("intc@8000000")
        if gicVersion == 3 {
            let distSize = hardwareGICv3?.distributorSize ?? 0x10000
            let redistSize = hardwareGICv3?.redistributorRegionSize ?? (0x20000 * cpuCount)
            tree.property("compatible", "arm,gic-v3")
            tree.property("#interrupt-cells", [3])
            tree.property("#address-cells", [2])
            tree.property("#size-cells", [2])
            tree.property("ranges", [])
            if el2Enabled { tree.property("interrupts", [1, 9, 4]) }
            tree.property("interrupt-controller", [])
            tree.property("phandle", [1])
            tree.property("reg", cells(HardwareGICv3.distributorBaseAddress) + cells(UInt64(distSize))
                + cells(HardwareGICv3.redistributorBaseAddress) + cells(UInt64(redistSize)))
        } else {
            tree.property("compatible", "arm,cortex-a15-gic")
            tree.property("#interrupt-cells", [3])
            tree.property("interrupt-controller", [])
            tree.property("phandle", [1])
            tree.property("reg", cells(GICv2.distributorBaseAddress) + cells(GICv2.distributorSize)
                + cells(GICv2.cpuInterfaceBaseAddress) + cells(GICv2.cpuInterfaceSize))
        }
        tree.endNode()

        let timerFlags: UInt32 = gicVersion == 2 ? UInt32(((1 << cpuCount) - 1) << 8) | 8 : 4
        tree.beginNode("timer")
        tree.property("compatible", "arm,armv8-timer")
        tree.property("always-on", [])
        tree.property("interrupts", [1, 13, timerFlags, 1, 14, timerFlags, 1, 11, timerFlags, 1, 10, timerFlags])
        tree.endNode()

        let apbClock: UInt32 = 2
        tree.beginNode("apb-pclk")
        tree.property("compatible", "fixed-clock")
        tree.property("#clock-cells", [0])
        tree.property("clock-frequency", [24_000_000])
        tree.property("phandle", [apbClock])
        tree.endNode()

        tree.beginNode(uartNode)
        tree.property("interrupts", [0, PL011UART.defaultIRQIntID - 32, 4])
        tree.property("compatible", "arm,pl011\0arm,primecell")
        tree.property("reg", cells(uartBase) + cells(uartSize))
        tree.property("clocks", [apbClock, apbClock])
        tree.property("clock-names", "uartclk\0apb_pclk")
        tree.endNode()

        let rtcBase = PL031RTC.defaultBaseAddress
        tree.beginNode("pl031@\(String(rtcBase, radix: 16))")
        tree.property("compatible", "arm,pl031\0arm,primecell")
        tree.property("reg", cells(rtcBase) + cells(PL031RTC.defaultSize))
        tree.property("interrupts", [0, PL031RTC.defaultIRQIntID - 32, 4])
        tree.property("clocks", [apbClock])
        tree.property("clock-names", "apb_pclk")
        tree.endNode()

        let gpioPhandle: UInt32 = 3
        let gpioBase = PL061GPIO.defaultBaseAddress
        tree.beginNode("pl061@\(String(gpioBase, radix: 16))")
        tree.property("compatible", "arm,pl061\0arm,primecell")
        tree.property("reg", cells(gpioBase) + cells(PL061GPIO.defaultSize))
        tree.property("interrupts", [0, PL061GPIO.defaultIRQIntID - 32, 4])
        tree.property("gpio-controller", [])
        tree.property("#gpio-cells", [2])
        tree.property("interrupt-controller", [])
        tree.property("#interrupt-cells", [2])
        tree.property("clocks", [apbClock])
        tree.property("clock-names", "apb_pclk")
        tree.property("phandle", [gpioPhandle])
        tree.endNode()

        tree.beginNode("gpio-keys")
        tree.property("compatible", "gpio-keys")
        tree.property("#address-cells", [1])
        tree.property("#size-cells", [0])
        tree.beginNode("poweroff")
        tree.property("debounce-interval", [PL061GPIO.defaultDebounceMilliseconds])
        tree.property("label", "GPIO Key Poweroff")
        tree.property("linux,code", [116])
        tree.property("gpios", [gpioPhandle, UInt32(PL061GPIO.powerButtonPin), 0])
        tree.endNode()
        tree.endNode()

        for (baseAddress, spi) in virtioBlockSlots {
            addVirtIONode(to: &tree, base: baseAddress, size: VirtIOBlockDevice.defaultSize, spi: spi)
        }
        addVirtIONode(
            to: &tree, base: VirtIORNGDevice.defaultBaseAddress,
            size: VirtIORNGDevice.defaultSize, spi: VirtIORNGDevice.defaultIRQIntID - 32
        )

        if hasVirtIONet {
            addVirtIONode(
                to: &tree, base: VirtIONetDevice.defaultBaseAddress,
                size: VirtIONetDevice.defaultSize, spi: VirtIONetDevice.defaultIRQIntID - 32
            )
        }

        tree.beginNode("psci")
        tree.property("compatible", "arm,psci-1.0\0arm,psci-0.2")
        tree.property("method", el2Enabled ? "smc" : "hvc")
        tree.endNode()

        tree.endNode()
        tree.finish()

        let headerSize: UInt32 = 40
        let reservations = Data(repeating: 0, count: 16)
        let structureOffset = headerSize + UInt32(reservations.count)
        let stringsOffset = structureOffset + UInt32(tree.bytes.count)
        let header: [UInt32] = [
            0xD00D_FEED,
            stringsOffset + UInt32(tree.strings.count),
            structureOffset,
            stringsOffset,
            headerSize,
            17,
            16,
            0,
            UInt32(tree.strings.count),
            UInt32(tree.bytes.count),
        ]
        var blob = Data()
        for word in header {
            append(word, to: &blob)
        }
        blob.append(reservations)
        blob.append(tree.bytes)
        blob.append(tree.strings)
        return blob
    }

    public static func buildVirtDTB(
        ramBase: UInt64,
        ramSize: UInt64,
        uartBase: UInt64 = PL011UART.defaultBaseAddress,
        uartSize: UInt64 = PL011UART.defaultSize,
        cpuCount: Int = 1,
        gicVersion: Int = 2,
        hardwareGICv3: HardwareGICv3? = nil,
        el2Enabled: Bool = false,
        hasVirtIOBlock: Bool,
        hasVirtIONet: Bool = false,
        hasFlash: Bool = false,
        bootargs: String? = nil,
        initrdRange: Range<UInt64>? = nil,
        kaslrSeed: UInt64 = 0
    ) -> Data {
        let slots = hasVirtIOBlock ? [(VirtIOBlockDevice.defaultBaseAddress, VirtIOBlockDevice.defaultIRQIntID - 32)] : []
        return buildVirtDTB(
            ramBase: ramBase, ramSize: ramSize, uartBase: uartBase, uartSize: uartSize,
            cpuCount: cpuCount, gicVersion: gicVersion, hardwareGICv3: hardwareGICv3, el2Enabled: el2Enabled,
            virtioBlockSlots: slots, hasVirtIONet: hasVirtIONet, hasFlash: hasFlash,
            bootargs: bootargs, initrdRange: initrdRange, kaslrSeed: kaslrSeed
        )
    }

    private static func addVirtIONode(to tree: inout Structure, base: UInt64, size: UInt64, spi: UInt32) {
        tree.beginNode("virtio_mmio@\(String(base, radix: 16))")
        tree.property("compatible", "virtio,mmio")
        tree.property("reg", cells(base) + cells(size))
        tree.property("interrupts", [0, spi, 1])
        tree.property("dma-coherent", [])
        tree.endNode()
    }

    private static func cells(_ value: UInt64) -> [UInt32] {
        [UInt32(value >> 32), UInt32(truncatingIfNeeded: value)]
    }

    private static func append(_ word: UInt32, to bytes: inout Data) {
        withUnsafeBytes(of: word.bigEndian) { bytes.append(contentsOf: $0) }
    }

    private enum Token: UInt32 {
        case beginNode = 1
        case endNode = 2
        case property = 3
        case nop = 4
        case end = 9
    }

    private struct Structure {
        private(set) var bytes = Data()
        private(set) var strings = Data()
        private var nameOffsets: [String: UInt32] = [:]

        mutating func beginNode(_ name: String) {
            appendToken(.beginNode)
            bytes.append(contentsOf: name.utf8)
            bytes.append(0)
            align()
        }

        mutating func endNode() {
            appendToken(.endNode)
        }

        mutating func property(_ name: String, _ value: String) {
            var data = Data(value.utf8)
            data.append(0)
            property(name, data)
        }

        mutating func property(_ name: String, _ value: [UInt32]) {
            var data = Data()
            for word in value {
                DeviceTreeBuilder.append(word, to: &data)
            }
            property(name, data)
        }

        mutating func finish() {
            appendToken(.end)
        }

        private mutating func property(_ name: String, _ value: Data) {
            let offset = stringOffset(for: name)
            appendToken(.property)
            DeviceTreeBuilder.append(UInt32(value.count), to: &bytes)
            DeviceTreeBuilder.append(offset, to: &bytes)
            bytes.append(value)
            align()
        }

        private mutating func stringOffset(for name: String) -> UInt32 {
            if let offset = nameOffsets[name] { return offset }
            let offset = UInt32(strings.count)
            strings.append(contentsOf: name.utf8)
            strings.append(0)
            nameOffsets[name] = offset
            return offset
        }

        private mutating func appendToken(_ token: Token) {
            DeviceTreeBuilder.append(token.rawValue, to: &bytes)
        }

        private mutating func align() {
            bytes.append(Data(repeating: 0, count: (4 - bytes.count % 4) % 4))
        }
    }
}
