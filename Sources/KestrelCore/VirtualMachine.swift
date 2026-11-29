import Foundation
import Hypervisor

public final class VirtualMachine: PSCIHandler, @unchecked Sendable {
    private static let reservationSize: UInt64 = 0x10000

    private var memory: GuestMemory!
    private let vcpus: [VirtualCPU]
    private let hasVirtIOBlock: Bool
    public let virtioBlock: VirtIOBlockDevice
    public let gic: GICv2
    private let mmio = MMIODispatcher()
    private let condition = NSCondition()
    private var threads: [Int: Thread] = [:]
    private var finished = 0
    private var running = false
    private var result: Result<VMExitStatus, HypervisorError>?
    private var loadedEntryPC = GuestMemory.defaultKernelLoadIPA

    public var dtbIPA: UInt64 {
        memory.baseIPA + UInt64(memory.size) - Self.reservationSize
    }

    public convenience init(
        ramSizeBytes: Int, cpuCount: Int = 1,
        blockStorage: (any BlockStorage)? = nil, uartSink: (@Sendable (UInt8) -> Void)? = nil
    ) throws(HypervisorError) {
        try self.init(ramSize: ramSizeBytes, cpuCount: cpuCount, blockStorage: blockStorage, uartSink: uartSink)
    }

    public init(
        ramSize: Int = 64 * 1024 * 1024, cpuCount: Int = 1,
        blockStorage: (any BlockStorage)? = nil, uartSink: (@Sendable (UInt8) -> Void)? = nil
    ) throws(HypervisorError) {
        guard (1...8).contains(cpuCount) else {
            throw .framework(code: hv_return_t(HV_BAD_ARGUMENT), context: "cpuCount must be in 1...8")
        }
        guard ramSize > Int(Self.reservationSize) * (cpuCount + 1) else {
            throw .invalidMemorySize(ramSize)
        }
        gic = GICv2(cpuCount: cpuCount)
        vcpus = (0..<cpuCount).map(VirtualCPU.init(cpuIndex:))
        try hvCheck(hv_vm_create(nil), context: "hv_vm_create")
        do {
            let ram = try GuestMemory(size: ramSize)
            memory = ram
            virtioBlock = VirtIOBlockDevice(memory: ram, storage: blockStorage)
            hasVirtIOBlock = blockStorage != nil
        } catch {
            _ = hv_vm_destroy()
            throw error
        }
        virtioBlock.onInterrupt = { [gic] in
            gic.setPending(intID: VirtIOBlockDevice.defaultIRQIntID, onCPU: 0)
        }
        mmio.register(virtioBlock)
        mmio.register(SerialPort(uart: PL011UART(sink: uartSink)))
        mmio.register(gic.distributorDevice)
        mmio.register(gic.cpuInterfaceDevice)
        gic.onPendingChanged = { [vcpus] cpu in vcpus[cpu].kick() }
        gic.onEndOfInterrupt = { [vcpus] cpu, id in
            if id == 27 { vcpus[cpu].endVirtualTimerInterrupt() }
        }
    }

    deinit {
        if memory != nil {
            virtioBlock.detachMemory()
            memory = nil
            _ = hv_vm_destroy()
        }
    }

    @discardableResult
    public func loadKernel(
        _ image: Data, atIPA loadIPA: UInt64 = GuestMemory.defaultKernelLoadIPA
    ) throws -> LoadedKernelImage {
        condition.lock()
        defer { condition.unlock() }
        guard !running else { throw HypervisorError.framework(code: hv_return_t(HV_BUSY), context: "loadKernel") }
        let loaded = try ELF64Loader.load(
            image, into: memory, rawLoadIPA: loadIPA,
            upperBoundIPA: dtbIPA - UInt64(vcpus.count) * Self.reservationSize
        )
        loadedEntryPC = loaded.entryPoint
        return loaded
    }

    public func run(entryPC: UInt64? = nil) throws(HypervisorError) -> VMExitStatus {
        condition.lock()
        defer { condition.unlock() }
        guard !running else { throw .framework(code: hv_return_t(HV_BUSY), context: "run") }
        let dtb = DeviceTreeBuilder.buildVirtDTB(
            ramBase: memory.baseIPA, ramSize: UInt64(memory.size), cpuCount: vcpus.count,
            hasVirtIOBlock: hasVirtIOBlock
        )
        try memory.write(data: dtb, atIPA: dtbIPA)
        running = true
        finished = 0
        result = nil
        startLocked(cpu: 0, entry: entryPC ?? loadedEntryPC, x0: dtbIPA)
        while finished < threads.count { condition.wait() }
        for thread in threads.values {
            while !thread.isFinished { Thread.sleep(forTimeInterval: 0.0001) }
        }
        threads.removeAll()
        running = false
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
                shouldStop: { self.condition.withLock { self.result != nil } }
            )
        } catch {
            stop(.failure(error))
        }
    }

    public func psciSystemOff() { stop(.success(.systemOff)) }
    public func psciSystemReset() { stop(.success(.systemReset)) }

    private func stop(_ terminal: Result<VMExitStatus, HypervisorError>) {
        condition.withLock {
            guard running, result == nil else { return }
            result = terminal
            for cpu in vcpus { cpu.kick() }
        }
    }

    func readGuestBytes(atIPA ipa: UInt64, count: Int) throws(HypervisorError) -> Data {
        condition.lock()
        defer { condition.unlock() }
        guard !running else { throw .framework(code: hv_return_t(HV_BUSY), context: "readGuestBytes") }
        return try memory.readBytes(atIPA: ipa, count: count)
    }

    private struct SerialPort: MMIODevice {
        let uart: PL011UART
        let lock = NSLock()
        var baseAddress: UInt64 { uart.baseAddress }
        var size: UInt64 { uart.size }

        func read(offset: UInt64, accessSize: Int) -> UInt64 {
            lock.withLock { uart.read(offset: offset, accessSize: accessSize) }
        }

        func write(offset: UInt64, accessSize: Int, value: UInt64) {
            lock.withLock { uart.write(offset: offset, accessSize: accessSize, value: value) }
        }
    }
}
