import Foundation
import Hypervisor

public final class VirtualMachine {
    private static let dtbReservationSize: UInt64 = 0x10000

    private var memory: GuestMemory!
    private var cpu: VirtualCPU!
    private let mmio: MMIODispatcher
    private var loadedEntryPC = GuestMemory.defaultKernelLoadIPA

    public var dtbIPA: UInt64 {
        memory.baseIPA + UInt64(memory.size) - Self.dtbReservationSize
    }

    public init(
        ramSize: Int = 64 * 1024 * 1024,
        uartSink: (@Sendable (UInt8) -> Void)? = nil
    ) throws(HypervisorError) {
        guard ramSize > Int(Self.dtbReservationSize) else {
            throw .invalidMemorySize(ramSize)
        }
        try hvCheck(hv_vm_create(nil), context: "hv_vm_create")
        do {
            let memory = try GuestMemory(size: ramSize)
            let mmio = MMIODispatcher()
            mmio.register(PL011UART(sink: uartSink))
            let cpu = try VirtualCPU()

            self.memory = memory
            self.cpu = cpu
            self.mmio = mmio
        } catch {
            _ = hv_vm_destroy()
            throw error
        }
    }

    deinit {
        cpu = nil
        memory = nil
        _ = hv_vm_destroy()
    }

    @discardableResult
    public func loadKernel(
        _ image: Data,
        atIPA loadIPA: UInt64 = GuestMemory.defaultKernelLoadIPA
    ) throws -> LoadedKernelImage {
        let loaded = try ELF64Loader.load(
            image, into: memory, rawLoadIPA: loadIPA, upperBoundIPA: dtbIPA
        )
        loadedEntryPC = loaded.entryPoint
        return loaded
    }

    public func run(
        entryPC: UInt64? = nil
    ) throws(HypervisorError) -> VMExitStatus {
        let dtb = DeviceTreeBuilder.buildVirtDTB(ramBase: memory.baseIPA, ramSize: UInt64(memory.size))
        try memory.write(data: dtb, atIPA: dtbIPA)
        try cpu.configureBootState(
            entryPC: entryPC ?? loadedEntryPC,
            stackPointer: dtbIPA,
            dtbAddress: dtbIPA
        )
        return try cpu.run(mmio: mmio)
    }

    func readGuestBytes(atIPA ipa: UInt64, count: Int) throws(HypervisorError) -> Data {
        try memory.readBytes(atIPA: ipa, count: count)
    }
}
