import Foundation
import Hypervisor
import os

public final class VirtualMachine: PSCIHandler, @unchecked Sendable {
    public static let maxBlockDevices = 8
    private static let reservationSize: UInt64 = 0x10000

    private var memory: GuestMemory!
    private let vcpus: [VirtualCPU]
    private let virtioBlockSlots: [(baseAddress: UInt64, spi: UInt32)]
    private let networkBackend: (any NetworkBackend)?
    public let uart: PL011UART
    public let rtc = PL031RTC()
    public let gpio = PL061GPIO()
    public let virtioBlocks: [VirtIOBlockDevice]
    public var virtioBlock: VirtIOBlockDevice { virtioBlocks[0] }
    public let virtioRNG: VirtIORNGDevice
    public let virtioNet: VirtIONetDevice
    public let gicVersion: Int
    public let el2Enabled: Bool
    public private(set) var hardwareGICv3: HardwareGICv3?
    public let gic: GICv2
    private struct Configuration {
        var pflash: PFlashDevice?
        var initrdRange: Range<UInt64>?
        var debugController: DebugController?
        var gdbServer: GDBStubServer?
        var bootargs: String?
        var isRunning = false
    }

    private let configuration = OSAllocatedUnfairLock(uncheckedState: Configuration())
    public var pflash: PFlashDevice? { configuration.withLockUnchecked { $0.pflash } }
    public var initrdRange: Range<UInt64>? { configuration.withLock { $0.initrdRange } }
    public var debugController: DebugController? { configuration.withLock { $0.debugController } }
    public var gdbServer: GDBStubServer? { configuration.withLock { $0.gdbServer } }
    public var isRunning: Bool { configuration.withLock { $0.isRunning } }
    public var bootargs: String? {
        get { configuration.withLock { $0.bootargs } }
        set { configuration.withLock { if !$0.isRunning { $0.bootargs = newValue } } }
    }
    private let mmio = MMIODispatcher()
    private let condition = NSCondition()
    private var threads: [Int: Thread] = [:]
    private typealias BootTarget = (entryPC: UInt64, x0: UInt64)
    private var bootTargets: [Int: BootTarget] = [:]
    private var createdVCPUs = 0
    private var finished = 0
    private var stopRequested = false
    private var result: Result<VMExitStatus, HypervisorError>?
    private var loadedEntryPC = GuestMemory.defaultKernelLoadIPA
    private var loadedKernelEndIPA: UInt64 = GuestMemory.defaultKernelLoadIPA

    public var dtbIPA: UInt64 {
        memory.baseIPA + UInt64(memory.size) - Self.reservationSize
    }

    private var stacksBottomIPA: UInt64 {
        dtbIPA - UInt64(vcpus.count) * Self.reservationSize
    }

    public convenience init(
        ramSize: Int, cpuCount: Int = 1, gicVersion: Int = 2, el2Enabled: Bool = false,
        blockStorage: (any BlockStorage)? = nil, networkBackend: (any NetworkBackend)? = nil,
        uartSink: (@Sendable (UInt8) -> Void)? = nil
    ) throws(HypervisorError) {
        try self.init(
            ramSizeBytes: ramSize, cpuCount: cpuCount, gicVersion: gicVersion, el2Enabled: el2Enabled,
            blockStorage: blockStorage,
            networkBackend: networkBackend, uartSink: uartSink
        )
    }

    public convenience init(
        ramSizeBytes: Int = 64 * 1024 * 1024, cpuCount: Int = 1, gicVersion: Int = 2, el2Enabled: Bool = false,
        blockStorage: (any BlockStorage)?, networkBackend: (any NetworkBackend)? = nil,
        uartSink: (@Sendable (UInt8) -> Void)? = nil
    ) throws(HypervisorError) {
        try self.init(
            ramSizeBytes: ramSizeBytes, cpuCount: cpuCount, gicVersion: gicVersion, el2Enabled: el2Enabled,
            blockStorages: blockStorage.map { [$0] } ?? [], networkBackend: networkBackend, uartSink: uartSink
        )
    }

    public init(
        ramSizeBytes: Int = 64 * 1024 * 1024, cpuCount: Int = 1, gicVersion: Int = 2, el2Enabled: Bool = false,
        blockStorages: [any BlockStorage] = [], networkBackend: (any NetworkBackend)? = nil,
        uartSink: (@Sendable (UInt8) -> Void)? = nil
    ) throws(HypervisorError) {
        guard blockStorages.count <= Self.maxBlockDevices else {
            throw .framework(
                code: hv_return_t(HV_BAD_ARGUMENT), context: "blockStorages supports at most 8 block devices"
            )
        }
        guard (1...8).contains(cpuCount) else {
            throw .framework(code: hv_return_t(HV_BAD_ARGUMENT), context: "cpuCount must be in 1...8")
        }
        guard ramSizeBytes > Int(Self.reservationSize) * (cpuCount + 1) else {
            throw .invalidMemorySize(ramSizeBytes)
        }
        guard gicVersion == 2 || gicVersion == 3 else {
            throw .framework(code: hv_return_t(HV_BAD_ARGUMENT), context: "gicVersion must be 2 or 3")
        }
        self.gicVersion = gicVersion
        self.el2Enabled = el2Enabled
        self.networkBackend = networkBackend
        gic = GICv2(cpuCount: cpuCount)
        vcpus = (0..<cpuCount).map(VirtualCPU.init(cpuIndex:))
        uart = PL011UART(sink: uartSink)
        if el2Enabled {
            guard KestrelVersion.isEL2Supported() else {
                throw .framework(code: hv_return_t(HV_UNSUPPORTED), context: "Guest EL2 on this host")
            }
            let vmConfig = hv_vm_config_create()
            try hvCheck(hv_vm_config_set_el2_enabled(vmConfig, true), context: "hv_vm_config_set_el2_enabled")
            try hvCheck(hv_vm_create(vmConfig), context: "hv_vm_create")
        } else {
            try hvCheck(hv_vm_create(nil), context: "hv_vm_create")
        }
        do {
            if gicVersion == 3 { hardwareGICv3 = try HardwareGICv3() }
            let ram = try GuestMemory(size: ramSizeBytes)
            memory = ram
            let attached = blockStorages.enumerated().map { index, storage in
                if index == 0 { return VirtIOBlockDevice(memory: ram, storage: storage) }
                return VirtIOBlockDevice(
                    memory: ram, storage: storage,
                    baseAddress: 0x0a00_2000 + UInt64(index - 1) * VirtIOBlockDevice.defaultSize,
                    irqIntID: 50 + UInt32(index - 1)
                )
            }
            virtioBlocks = attached.isEmpty ? [VirtIOBlockDevice(memory: ram, storage: nil)] : attached
            virtioBlockSlots = attached.map { ($0.baseAddress, $0.irqIntID - 32) }
            virtioRNG = VirtIORNGDevice(memory: ram)
            virtioNet = VirtIONetDevice(memory: ram, backend: networkBackend)
        } catch {
            _ = hv_vm_destroy()
            throw error
        }
        for device in virtioBlocks {
            device.onInterrupt = register(device, intID: device.irqIntID, statusOffset: 0x60)
        }
        uart.onInterrupt = register(uart, intID: PL011UART.defaultIRQIntID, statusOffset: 0x40)
        rtc.onInterrupt = register(rtc, intID: PL031RTC.defaultIRQIntID, statusOffset: 0x18)
        gpio.onInterrupt = register(gpio, intID: PL061GPIO.defaultIRQIntID, statusOffset: 0x418)
        virtioRNG.onInterrupt = register(virtioRNG, intID: VirtIORNGDevice.defaultIRQIntID, statusOffset: 0x60)
        virtioNet.onInterrupt = register(virtioNet, intID: VirtIONetDevice.defaultIRQIntID, statusOffset: 0x60)
        guard hardwareGICv3 == nil else { return }
        mmio.register(gic.distributorDevice)
        mmio.register(gic.cpuInterfaceDevice)
        gic.onPendingChanged = { [vcpus] cpu in vcpus[cpu].kick() }
        gic.onEndOfInterrupt = { [vcpus] cpu, id in
            if id == 27 { vcpus[cpu].endVirtualTimerInterrupt() }
        }
    }

    private func register(
        _ device: any MMIODevice & Sendable, intID: UInt32, statusOffset: UInt64
    ) -> @Sendable () -> Void {
        if let hardwareGICv3 {
            let input = NativeInterruptDevice(device, gic: hardwareGICv3, intID: intID, statusOffset: statusOffset)
            mmio.register(input)
            return { [weak self, weak input] in
                guard let self else { return }
                withExtendedLifetime(self) { input?.updateInterrupt(pulse: true) }
            }
        }
        mmio.register(device)
        return { [gic] in gic.setPending(intID: intID, onCPU: 0) }
    }

    deinit {
        debugController?.notifyVMExited(statusCode: 0)
        gdbServer?.stop()
        debugController?.releaseMemory()
        if memory != nil {
            for device in virtioBlocks { device.detachMemory() }
            virtioRNG.detachMemory()
            virtioNet.detachMemory()
            pflash?.unmap()
            configuration.withLock { $0.pflash = nil }
            memory = nil
            _ = hv_vm_destroy()
        }
    }

    public func loadFirmware(_ biosData: Data, nvramPath: String? = nil) throws {
        try condition.withLock {
            guard !isRunning else {
                throw HypervisorError.framework(code: hv_return_t(HV_BUSY), context: "loadFirmware")
            }
            guard pflash == nil else {
                throw HypervisorError.framework(code: hv_return_t(HV_BUSY), context: "PFlash already loaded")
            }
            let flash = try PFlashDevice(biosData: biosData, nvramPath: nvramPath)
            mmio.register(flash.codeFlashMMIO)
            configuration.withLockUnchecked { $0.pflash = flash }
            loadedEntryPC = PFlashDevice.bank0BaseIPA
        }
    }

    public func enableGDBStub(port: UInt16, freezeOnStart: Bool = false) throws -> UInt16 {
        try condition.withLock {
            guard !isRunning, gdbServer == nil else {
                throw HypervisorError.framework(code: hv_return_t(HV_BUSY), context: "enableGDBStub")
            }
            let controller = DebugController(memory: memory, freezeOnStart: freezeOnStart)
            controller.setVMCallbacks(
                wake: { [vcpus] in vcpus.forEach { $0.kick() } },
                shutdown: { [weak self] in
                    Thread.detachNewThread { [weak self] in self?.requestShutdown() }
                }
            )
            let server = try GDBStubServer(port: port, cpuCount: vcpus.count, controller: controller)
            configuration.withLock {
                $0.debugController = controller
                $0.gdbServer = server
            }
            return server.boundPort
        }
    }

    @discardableResult
    public func loadKernel(
        _ image: Data, atIPA loadIPA: UInt64 = GuestMemory.defaultKernelLoadIPA
    ) throws -> LoadedKernelImage {
        condition.lock()
        defer { condition.unlock() }
        guard !isRunning else { throw HypervisorError.framework(code: hv_return_t(HV_BUSY), context: "loadKernel") }
        let loaded = try ARM64ImageLoader.load(
            image, into: memory, rawLoadIPA: loadIPA,
            upperBoundIPA: initrdRange?.lowerBound ?? stacksBottomIPA
        )
        if pflash == nil { loadedEntryPC = loaded.entryPoint }
        loadedKernelEndIPA = loaded.endIPA
        return loaded
    }

    public func loadInitrd(_ data: Data) throws(HypervisorError) -> Range<UInt64> {
        condition.lock()
        defer { condition.unlock() }
        guard !isRunning else { throw .framework(code: hv_return_t(HV_BUSY), context: "loadInitrd") }

        let alignedSize = (UInt64(data.count) + 4095) & ~UInt64(4095)
        let stacksBottomIPA = self.stacksBottomIPA
        guard alignedSize <= stacksBottomIPA - memory.baseIPA else {
            throw .memoryOutOfBounds(ipa: memory.baseIPA, count: data.count)
        }
        let startIPA = (stacksBottomIPA - alignedSize) & ~UInt64(4095)
        guard startIPA >= memory.baseIPA, startIPA >= loadedKernelEndIPA else {
            throw .memoryOutOfBounds(ipa: startIPA, count: data.count)
        }
        let range = startIPA..<(startIPA + UInt64(data.count))
        try memory.write(data: data, atIPA: startIPA)
        configuration.withLock { $0.initrdRange = range }
        return range
    }

    public func flushNVRAM() throws {
        try condition.withLock {
            guard !isRunning else {
                throw HypervisorError.framework(code: hv_return_t(HV_BUSY), context: "flushNVRAM")
            }
            try pflash?.flushNVRAM()
        }
    }

    public func run(entryPC: UInt64? = nil) throws -> VMExitStatus {
        condition.lock()
        guard !isRunning else {
            condition.unlock()
            throw HypervisorError.framework(code: hv_return_t(HV_BUSY), context: "run")
        }
        configuration.withLock { $0.isRunning = true }
        var startedNetwork = false
        let execution = Result { try executeLocked(entryPC: entryPC, startedNetwork: &startedNetwork) }
        if startedNetwork {
            condition.unlock()
            networkBackend?.stop()
            condition.lock()
        }
        if let debugController, let gdbServer {
            debugController.notifyVMExited(statusCode: 0)
            condition.unlock()
            gdbServer.stop()
            debugController.releaseMemory()
            condition.lock()
            configuration.withLock {
                $0.debugController = nil
                $0.gdbServer = nil
            }
        }
        let persistence = Result { try pflash?.flushNVRAM() }
        stopRequested = false
        result = nil
        configuration.withLock { $0.isRunning = false }
        condition.unlock()
        let status = try execution.get()
        try persistence.get()
        return status
    }

    private func executeLocked(entryPC: UInt64?, startedNetwork: inout Bool) throws(HypervisorError) -> VMExitStatus {
        if let result { return try result.get() }
        let kaslrSeed = UInt64.random(in: 0...UInt64.max)
        let dtb = DeviceTreeBuilder.buildVirtDTB(
            ramBase: memory.baseIPA, ramSize: UInt64(memory.size), cpuCount: vcpus.count,
            gicVersion: gicVersion, hardwareGICv3: hardwareGICv3, el2Enabled: el2Enabled,
            virtioBlockSlots: virtioBlockSlots, hasVirtIONet: networkBackend != nil, hasFlash: pflash != nil,
            bootargs: bootargs, initrdRange: initrdRange, kaslrSeed: kaslrSeed
        )
        try memory.write(data: dtb, atIPA: dtbIPA)
        if let networkBackend {
            condition.unlock()
            do {
                defer { condition.lock() }
                try networkBackend.start(onFrameReceived: virtioNet.deliverIncomingFrame)
                startedNetwork = true
            } catch let error as HypervisorError {
                throw error
            } catch {
                throw .framework(code: hv_return_t(HV_ERROR), context: "NetworkBackend.start")
            }
        }
        if let result { return try result.get() }
        finished = 0
        createdVCPUs = 0
        bootTargets = [0: (entryPC ?? loadedEntryPC, dtbIPA)]
        startLocked(cpu: 0)
        if hardwareGICv3 != nil {
            for cpu in vcpus.indices.dropFirst() {
                while createdVCPUs < cpu && !stopRequested { condition.wait() }
                if stopRequested { break }
                startLocked(cpu: cpu)
            }
        }
        while finished < threads.count { condition.wait() }
        for thread in threads.values {
            while !thread.isFinished { Thread.sleep(forTimeInterval: 0.0001) }
        }
        threads.removeAll()
        bootTargets.removeAll()
        return try result!.get()
    }

    public func psciCPUOn(targetMPIDR: UInt64, entryPoint: UInt64, contextID: UInt64) -> Int64 {
        let cpu = Int(targetMPIDR & 0xff)
        condition.lock()
        defer { condition.unlock() }
        guard vcpus.indices.contains(cpu) else { return -2 }
        guard (memory.baseIPA..<(memory.baseIPA + UInt64(memory.size))).contains(entryPoint) else { return -9 }
        guard bootTargets[cpu] == nil else { return -4 }
        guard isRunning, threads[0] != nil, result == nil else { return -3 }
        bootTargets[cpu] = (entryPoint, contextID)
        if hardwareGICv3 == nil {
            startLocked(cpu: cpu)
        } else {
            condition.broadcast()
        }
        return 0
    }

    private func startLocked(cpu: Int) {
        let stack = dtbIPA - UInt64(cpu) * Self.reservationSize
        let thread = Thread { [self] in
            runCPU(cpu, stack: stack)
            condition.withLock {
                finished += 1
                condition.broadcast()
            }
        }
        threads[cpu] = thread
        thread.start()
    }

    private func runCPU(_ cpu: Int, stack: UInt64) {
        do {
            _ = try vcpus[cpu].executeOnCurrentThread(
                entryPC: 0, stackPointer: stack, x0: 0, mmio: mmio, gic: gic, psciHandler: self,
                debugController: debugController, useHardwareGICv3: hardwareGICv3 != nil, el2Enabled: el2Enabled,
                onVCPUCreated: {
                    self.condition.withLock {
                        self.createdVCPUs += 1
                        self.condition.broadcast()
                    }
                },
                waitForBootTarget: {
                    self.condition.withLock {
                        while !self.stopRequested {
                            let ready = self.hardwareGICv3 == nil || self.createdVCPUs == self.vcpus.count
                            if ready, let target = self.bootTargets[cpu] { return target }
                            self.condition.wait()
                        }
                        return nil
                    }
                },
                shouldStop: { self.condition.withLock { self.stopRequested } }
            )
        } catch {
            stop(.failure(error))
        }
    }

    public func psciSystemOff() { stop(.success(.systemOff)) }
    public func psciSystemReset() { stop(.success(.systemReset)) }

    public func pressPowerButton() {
        gpio.pressPowerButton()
    }

    public func requestShutdown() {
        stop(.success(.systemOff), allowBeforeRun: true)
    }

    private func stop(_ terminal: Result<VMExitStatus, HypervisorError>, allowBeforeRun: Bool = false) {
        condition.withLock {
            guard (isRunning || allowBeforeRun), result == nil else { return }
            result = terminal
            stopRequested = true
            condition.broadcast()
            debugController?.detachAndResume()
            debugController?.notifyVMExited(statusCode: 0)
            for cpu in vcpus { cpu.kick() }
        }
    }

    func readGuestBytes(atIPA ipa: UInt64, count: Int) throws(HypervisorError) -> Data {
        condition.lock()
        defer { condition.unlock() }
        guard !isRunning else { throw .framework(code: hv_return_t(HV_BUSY), context: "readGuestBytes") }
        return try memory.readBytes(atIPA: ipa, count: count)
    }
}

private final class NativeInterruptDevice: MMIODevice, Sendable {
    private let device: any MMIODevice & Sendable
    private let gic: HardwareGICv3
    private let intID: UInt32
    private let statusOffset: UInt64
    private let asserted = OSAllocatedUnfairLock(initialState: false)

    var baseAddress: UInt64 { device.baseAddress }
    var size: UInt64 { device.size }

    init(_ device: any MMIODevice & Sendable, gic: HardwareGICv3, intID: UInt32, statusOffset: UInt64) {
        self.device = device
        self.gic = gic
        self.intID = intID
        self.statusOffset = statusOffset
    }

    func updateInterrupt(pulse: Bool) {
        asserted.withLock { high in
            guard high || pulse else { return }
            let pending = device.read(offset: statusOffset, accessSize: 4) != 0
            if pending && pulse {
                gic.pulseSPI(intID: intID)
            } else if high && !pending {
                _ = hv_gic_set_spi(intID, false)
            }
            high = pending
        }
    }

    func read(offset: UInt64, accessSize: Int) -> UInt64 {
        let value = device.read(offset: offset, accessSize: accessSize)
        updateInterrupt(pulse: false)
        return value
    }

    func write(offset: UInt64, accessSize: Int, value: UInt64) {
        device.write(offset: offset, accessSize: accessSize, value: value)
        updateInterrupt(pulse: false)
    }
}
