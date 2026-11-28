import Foundation
import Hypervisor

public final class VirtualMachine {
    private var memory: GuestMemory!
    private var cpu: VirtualCPU!
    private let mmio: MMIODispatcher

    public init(
        ramSize: Int = 64 * 1024 * 1024,
        uartSink: (@Sendable (UInt8) -> Void)? = nil
    ) throws(HypervisorError) {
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

    public func loadKernel(
        _ image: Data,
        atIPA loadIPA: UInt64 = GuestMemory.defaultKernelLoadIPA
    ) throws(HypervisorError) {
        try memory.write(data: image, atIPA: loadIPA)
    }

    public func run(
        entryPC: UInt64 = GuestMemory.defaultKernelLoadIPA
    ) throws(HypervisorError) -> VMExitStatus {
        try cpu.configureBootState(
            entryPC: entryPC,
            stackPointer: memory.baseIPA + UInt64(memory.size)
        )
        return try cpu.run(mmio: mmio)
    }
}
