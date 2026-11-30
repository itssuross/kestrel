import Foundation
import Hypervisor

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
    public let gic: GICv2
    public private(set) var pflash: PFlashDevice?
    public private(set) var initrdRange: Range<UInt64>?
    public private(set) var debugController: DebugController?
    public private(set) var gdbServer: GDBStubServer?
    public var bootargs: String?
    private let mmio = MMIODispatcher()
    private let condition = NSCondition()
    private var threads: [Int: Thread] = [:]
    private var finished = 0
    private var running = false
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
        ramSize: Int, cpuCount: Int = 1,
        blockStorage: (any BlockStorage)? = nil, networkBackend: (any NetworkBackend)? = nil,
        uartSink: (@Sendable (UInt8) -> Void)? = nil
    ) throws(HypervisorError) {
        try self.init(
            ramSizeBytes: ramSize, cpuCount: cpuCount, blockStorage: blockStorage,
            networkBackend: networkBackend, uartSink: uartSink
        )
    }

    public convenience init(
        ramSizeBytes: Int = 64 * 1024 * 1024, cpuCount: Int = 1,
        blockStorage: (any BlockStorage)?, networkBackend: (any NetworkBackend)? = nil,
        uartSink: (@Sendable (UInt8) -> Void)? = nil
    ) throws(HypervisorError) {
        try self.init(
            ramSizeBytes: ramSizeBytes, cpuCount: cpuCount,
            blockStorages: blockStorage.map { [$0] } ?? [], networkBackend: networkBackend, uartSink: uartSink
        )
    }

    public init(
        ramSizeBytes: Int = 64 * 1024 * 1024, cpuCount: Int = 1,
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
        self.networkBackend = networkBackend
        gic = GICv2(cpuCount: cpuCount)
        vcpus = (0..<cpuCount).map(VirtualCPU.init(cpuIndex:))
        uart = PL011UART(sink: uartSink)
        try hvCheck(hv_vm_create(nil), context: "hv_vm_create")
        do {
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
            device.onInterrupt = { [gic, irqIntID = device.irqIntID] in
                gic.setPending(intID: irqIntID, onCPU: 0)
            }
            mmio.register(device)
        }
        uart.onInterrupt = { [gic] in
            gic.setPending(intID: PL011UART.defaultIRQIntID, onCPU: 0)
        }
        gpio.onInterrupt = { [gic] in
            gic.setPending(intID: PL061GPIO.defaultIRQIntID, onCPU: 0)
        }
        virtioRNG.onInterrupt = { [gic] in
            gic.setPending(intID: VirtIORNGDevice.defaultIRQIntID, onCPU: 0)
        }
        virtioNet.onInterrupt = { [gic] in
            gic.setPending(intID: VirtIONetDevice.defaultIRQIntID, onCPU: 0)
        }
        mmio.register(virtioRNG)
        mmio.register(virtioNet)
        mmio.register(uart)
        mmio.register(rtc)
        mmio.register(gpio)
        mmio.register(gic.distributorDevice)
        mmio.register(gic.cpuInterfaceDevice)
        gic.onPendingChanged = { [vcpus] cpu in vcpus[cpu].kick() }
        gic.onEndOfInterrupt = { [vcpus] cpu, id in
            if id == 27 { vcpus[cpu].endVirtualTimerInterrupt() }
        }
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
            pflash = nil
            memory = nil
            _ = hv_vm_destroy()
        }
    }

    public func loadFirmware(_ biosData: Data, nvramPath: String? = nil) throws {
        try condition.withLock {
            guard !running else {
                throw HypervisorError.framework(code: hv_return_t(HV_BUSY), context: "loadFirmware")
            }
            guard pflash == nil else {
                throw HypervisorError.framework(code: hv_return_t(HV_BUSY), context: "PFlash already loaded")
            }
            let flash = try PFlashDevice(biosData: biosData, nvramPath: nvramPath)
            mmio.register(flash.codeFlashMMIO)
            pflash = flash
            loadedEntryPC = PFlashDevice.bank0BaseIPA
        }
    }

    public func enableGDBStub(port: UInt16, freezeOnStart: Bool = false) throws -> UInt16 {
        try condition.withLock {
            guard !running, gdbServer == nil else {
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
            debugController = controller
            gdbServer = server
            return server.boundPort
        }
    }

    @discardableResult
    public func loadKernel(
        _ image: Data, atIPA loadIPA: UInt64 = GuestMemory.defaultKernelLoadIPA
    ) throws -> LoadedKernelImage {
        condition.lock()
        defer { condition.unlock() }
        guard !running else { throw HypervisorError.framework(code: hv_return_t(HV_BUSY), context: "loadKernel") }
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
        guard !running else { throw .framework(code: hv_return_t(HV_BUSY), context: "loadInitrd") }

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
        initrdRange = range
        return range
    }

    public func run(entryPC: UInt64? = nil) throws(HypervisorError) -> VMExitStatus {
        condition.lock()
        guard !running else {
            condition.unlock()
            throw .framework(code: hv_return_t(HV_BUSY), context: "run")
        }
        running = true
        var startedNetwork = false
        defer {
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
                self.debugController = nil
                self.gdbServer = nil
            }
            try? pflash?.flushNVRAM()
            running = false
            stopRequested = false
            result = nil
            condition.unlock()
        }
        if let result { return try result.get() }
        let kaslrSeed = UInt64.random(in: 0...UInt64.max)
        let dtb = DeviceTreeBuilder.buildVirtDTB(
            ramBase: memory.baseIPA, ramSize: UInt64(memory.size), cpuCount: vcpus.count,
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
        startLocked(cpu: 0, entry: entryPC ?? loadedEntryPC, x0: dtbIPA)
        while finished < threads.count { condition.wait() }
        for thread in threads.values {
            while !thread.isFinished { Thread.sleep(forTimeInterval: 0.0001) }
        }
        threads.removeAll()
        return try result!.get()
    }

    public func psciCPUOn(targetMPIDR: UInt64, entryPoint: UInt64, contextID: UInt64) -> Int64 {
        let cpu = Int(targetMPIDR & 0xff)
        condition.lock()
        defer { condition.unlock() }
        guard vcpus.indices.contains(cpu) else { return -2 }
        guard (memory.baseIPA..<(memory.baseIPA + UInt64(memory.size))).contains(entryPoint) else { return -9 }
        guard threads[cpu] == nil else { return -4 }
        guard running, result == nil else { return -3 }
        startLocked(cpu: cpu, entry: entryPoint, x0: contextID)
        return 0
    }

    private func startLocked(cpu: Int, entry: UInt64, x0: UInt64) {
        let stack = dtbIPA - UInt64(cpu) * Self.reservationSize
        let thread = Thread { [self] in
            runCPU(cpu, entry: entry, stack: stack, x0: x0)
            condition.withLock {
                finished += 1
                condition.signal()
            }
        }
        threads[cpu] = thread
        thread.start()
    }

    private func runCPU(_ cpu: Int, entry: UInt64, stack: UInt64, x0: UInt64) {
        do {
            _ = try vcpus[cpu].executeOnCurrentThread(
                entryPC: entry, stackPointer: stack, x0: x0, mmio: mmio, gic: gic, psciHandler: self,
                debugController: debugController,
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
            guard (running || allowBeforeRun), result == nil else { return }
            result = terminal
            stopRequested = true
            debugController?.detachAndResume()
            debugController?.notifyVMExited(statusCode: 0)
            for cpu in vcpus { cpu.kick() }
        }
    }

    func readGuestBytes(atIPA ipa: UInt64, count: Int) throws(HypervisorError) -> Data {
        condition.lock()
        defer { condition.unlock() }
        guard !running else { throw .framework(code: hv_return_t(HV_BUSY), context: "readGuestBytes") }
        return try memory.readBytes(atIPA: ipa, count: count)
    }
}
