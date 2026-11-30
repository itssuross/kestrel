import Darwin
import Foundation
import Hypervisor

public enum VMExitStatus: Equatable, Sendable {
    case systemOff
    case systemReset
    case canceled
}

public protocol PSCIHandler: AnyObject, Sendable {
    func psciCPUOn(targetMPIDR: UInt64, entryPoint: UInt64, contextID: UInt64) -> Int64
    func psciSystemOff()
    func psciSystemReset()
}

public final class VirtualCPU: @unchecked Sendable {
    public let cpuIndex: Int
    private let lock = NSLock()
    private var activeHandle: hv_vcpu_t?
    private var needsVTimerUnmask = false

    public init(cpuIndex: Int = 0) {
        self.cpuIndex = cpuIndex
    }

    public func kick() {
        lock.withLock {
            guard var handle = activeHandle else { return }
            _ = hv_vcpus_exit(&handle, 1)
        }
    }

    func endVirtualTimerInterrupt() {
        lock.withLock { needsVTimerUnmask = true }
    }

    public func executeOnCurrentThread(
        entryPC: UInt64, stackPointer: UInt64, x0: UInt64, mmio: MMIODispatcher,
        gic: GICv2, psciHandler: any PSCIHandler, debugController: DebugController? = nil, shouldStop: () -> Bool
    ) throws(HypervisorError) -> VMExitStatus {
        var handle: hv_vcpu_t = 0
        var exitPtr: UnsafeMutablePointer<hv_vcpu_exit_t>?
        try hvCheck(hv_vcpu_create(&handle, &exitPtr, nil), context: "hv_vcpu_create")
        defer {
            lock.withLock { activeHandle = nil }
            _ = hv_vcpu_destroy(handle)
        }
        guard let exitPtr else { throw .missingVCPUExitState }
        lock.withLock {
            needsVTimerUnmask = false
            activeHandle = handle
        }
        let state = Execution(vcpu: handle)
        try state.configureBootState(entryPC: entryPC, stackPointer: stackPointer, x0: x0, cpuIndex: cpuIndex)
        try hvCheck(hv_vcpu_set_trap_debug_exceptions(handle, true), context: "hv_vcpu_set_trap_debug_exceptions")
        debugController?.registerVCPU(
            cpuIndex: cpuIndex,
            read: { try? state.readDebugRegisters($0) },
            write: { (try? state.writeDebugRegisters(start: $0, values: $1)) != nil }
        )
        defer { debugController?.unregisterVCPU(cpuIndex: cpuIndex) }
        GICv2.currentCPUIndex = cpuIndex
        while !shouldStop() {
            var shouldSingleStep = false
            if let debugController {
                shouldSingleStep = debugController.waitIfPaused(cpuIndex: cpuIndex, pc: try state.programCounter())
                guard !shouldStop() else { break }
                try state.setSingleStep(shouldSingleStep)
            }
            let unmask = lock.withLock {
                defer { needsVTimerUnmask = false }
                return needsVTimerUnmask
            }
            if unmask {
                try hvCheck(hv_vcpu_set_vtimer_mask(handle, false), context: "hv_vcpu_set_vtimer_mask")
            }
            try hvCheck(hv_vcpu_set_pending_interrupt(handle, HV_INTERRUPT_TYPE_IRQ, gic.hasPendingIRQ(onCPU: cpuIndex)),
                        context: "hv_vcpu_set_pending_interrupt")
            try hvCheck(hv_vcpu_run(handle), context: "hv_vcpu_run")
            // SAFETY: The owning thread reads the framework's exit record before the next run or destruction.
            let exit = exitPtr.pointee
            switch exit.reason {
            case HV_EXIT_REASON_CANCELED: continue
            case HV_EXIT_REASON_VTIMER_ACTIVATED: gic.setPending(intID: 27, onCPU: cpuIndex)
            case HV_EXIT_REASON_EXCEPTION:
                let ec = (exit.exception.syndrome >> 26) & 0x3f
                do throws(HypervisorError) {
                    switch ec {
                    case 0x24:
                        let abort = try DataAbortSyndrome(esr: exit.exception.syndrome)
                        try state.handleMMIO(abort, ipa: exit.exception.physical_address, mmio: mmio)
                        try state.advancePC()
                    case 0x01:
                        try state.advancePC()
                        if !gic.hasPendingIRQ(onCPU: cpuIndex) { usleep(100) }
                    case 0x16:
                        if let status = try state.handleHVC(syndrome: exit.exception.syndrome, handler: psciHandler) {
                            return status
                        }
                    case 0x3C:
                        guard let debugController else { throw .unsupportedExceptionClass(ec) }
                        try state.setSingleStep(false)
                        debugController.onVCPUTrap(
                            cpuIndex: cpuIndex, pc: try state.programCounter(), isStep: false, isBreakpoint: true
                        )
                        continue
                    case 0x32:
                        try state.setSingleStep(false)
                        guard let debugController else { throw .unsupportedExceptionClass(ec) }
                        debugController.onVCPUTrap(
                            cpuIndex: cpuIndex, pc: try state.programCounter(), isStep: true, isBreakpoint: false
                        )
                        continue
                    default: throw .unsupportedExceptionClass(ec)
                    }
                    if shouldSingleStep, let debugController {
                        try state.setSingleStep(false)
                        debugController.onVCPUTrap(
                            cpuIndex: cpuIndex, pc: try state.programCounter(), isStep: true, isBreakpoint: false
                        )
                    }
                } catch {
                    let dump = (try? state.crashReport(
                        cpuIndex: cpuIndex, esrEL2: exit.exception.syndrome, farIPA: exit.exception.physical_address
                    ))?.description ?? "vCPU \(cpuIndex) guest exception (EC=0x\(String(ec, radix: 16))): \(error)"
                    try? FileHandle.standardError.write(contentsOf: Data((dump + "\n").utf8))
                    throw error
                }
            default: throw .unsupportedExitReason(exit.reason.rawValue)
            }
        }
        return .canceled
    }
}

private struct Execution {
    private enum PSCIFunction: UInt64 {
        case version = 0x8400_0000
        case systemOff = 0x8400_0008
        case systemReset = 0x8400_0009
        case cpuOn = 0xC400_0003
        case cpuOn32 = 0x8400_0003
        case features = 0x8400_000A
    }

    let vcpu: hv_vcpu_t

    func configureBootState(
        entryPC: UInt64,
        stackPointer: UInt64,
        x0: UInt64, cpuIndex: Int
    ) throws(HypervisorError) {
        try hvCheck(hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_MPIDR_EL1, 0x8000_0000 | UInt64(cpuIndex)),
                    context: "hv_vcpu_set_sys_reg(MPIDR_EL1)")
        try setRegister(HV_REG_CPSR, value: 0x3c5)
        try setRegister(HV_REG_PC, value: entryPC)
        try setRegister(HV_REG_X0, value: x0)
        try setRegister(HV_REG_X1, value: 0)
        try setRegister(HV_REG_X2, value: 0)
        try setRegister(HV_REG_X3, value: 0)
        try hvCheck(
            hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_SP_EL1, stackPointer),
            context: "hv_vcpu_set_sys_reg(SP_EL1)"
        )
        try hvCheck(
            hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, 0x00C5_0838),
            context: "hv_vcpu_set_sys_reg(SCTLR_EL1)"
        )
        try hvCheck(
            hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_CPACR_EL1, 0x0030_0000),
            context: "hv_vcpu_set_sys_reg(CPACR_EL1)"
        )
    }

    private func getX(_ index: Int) throws(HypervisorError) -> UInt64 {
        guard let register = try generalPurposeRegister(index) else { return 0 }
        return try getRegister(register)
    }

    private func setX(_ index: Int, value: UInt64) throws(HypervisorError) {
        guard let register = try generalPurposeRegister(index) else { return }
        try setRegister(register, value: value)
    }

    func advancePC() throws(HypervisorError) {
        try setRegister(HV_REG_PC, value: getRegister(HV_REG_PC) &+ 4)
    }

    func programCounter() throws(HypervisorError) -> UInt64 {
        try getRegister(HV_REG_PC)
    }

    func setSingleStep(_ enabled: Bool) throws(HypervisorError) {
        let mdscr = try getSystemRegister(HV_SYS_REG_MDSCR_EL1)
        let cpsr = try getRegister(HV_REG_CPSR)
        // MDSCR_EL1.SS is bit 0 and PSTATE.SS is bit 21.
        let nextMDSCR = enabled ? mdscr | 1 : mdscr & ~1
        let nextCPSR = enabled ? cpsr | 0x0020_0000 : cpsr & ~0x0020_0000
        if nextMDSCR != mdscr { try setSystemRegister(HV_SYS_REG_MDSCR_EL1, value: nextMDSCR) }
        if nextCPSR != cpsr { try setRegister(HV_REG_CPSR, value: nextCPSR) }
    }

    func readDebugRegisters(_ range: Range<Int>) throws(HypervisorError) -> [UInt64] {
        try range.map { index throws(HypervisorError) in
            switch index {
            case 31: try getSystemRegister(HV_SYS_REG_SP_EL1)
            case 32: try programCounter()
            case 33: try getRegister(HV_REG_CPSR)
            default: try getX(index)
            }
        }
    }

    func writeDebugRegisters(start: Int, values: [UInt64]) throws(HypervisorError) {
        for (offset, value) in values.enumerated() {
            switch start + offset {
            case 31: try setSystemRegister(HV_SYS_REG_SP_EL1, value: value)
            case 32: try setRegister(HV_REG_PC, value: value)
            case 33: try setRegister(HV_REG_CPSR, value: value)
            default: try setX(start + offset, value: value)
            }
        }
    }

    func crashReport(cpuIndex: Int, esrEL2: UInt64, farIPA: UInt64) throws(HypervisorError) -> GuestCrashReport {
        try GuestCrashReport(
            cpuIndex: cpuIndex, esrEL2: esrEL2, farIPA: farIPA, pc: programCounter(),
            cpsr: getRegister(HV_REG_CPSR), spEL1: getSystemRegister(HV_SYS_REG_SP_EL1),
            elrEL1: getSystemRegister(HV_SYS_REG_ELR_EL1), esrEL1: getSystemRegister(HV_SYS_REG_ESR_EL1),
            x: readDebugRegisters(0..<31)
        )
    }

    func handleHVC(syndrome: UInt64, handler: any PSCIHandler) throws(HypervisorError) -> VMExitStatus? {
        guard syndrome & 0xFFFF == 0 else {
            try setX(0, value: UInt64.max)
            return nil
        }
        switch PSCIFunction(rawValue: try getX(0)) {
        case .version:
            try setX(0, value: 0x0001_0001)
        case .systemOff:
            handler.psciSystemOff()
            return .systemOff
        case .systemReset:
            handler.psciSystemReset()
            return .systemReset
        case .cpuOn, .cpuOn32:
            let result = try handler.psciCPUOn(targetMPIDR: getX(1), entryPoint: getX(2), contextID: getX(3))
            try setX(0, value: UInt64(bitPattern: result))
        case .features:
            let supported = PSCIFunction(rawValue: try getX(1)) != nil
            try setX(0, value: supported ? 0 : UInt64.max)
        case nil:
            try setX(0, value: UInt64.max)
        }
        return nil
    }

    func handleMMIO(
        _ abort: DataAbortSyndrome,
        ipa: UInt64,
        mmio: MMIODispatcher
    ) throws(HypervisorError) {
        let shift = 64 - abort.accessSize * 8
        let mask = UInt64.max >> shift
        if abort.isWrite {
            let value = try getX(abort.registerIndex) & mask
            try mmio.write(atIPA: ipa, accessSize: abort.accessSize, value: value)
        } else {
            var value = try mmio.read(atIPA: ipa, accessSize: abort.accessSize) & mask
            if abort.isSignExtending {
                value = UInt64(bitPattern: Int64(bitPattern: value << shift) >> shift)
            }
            if !abort.uses64BitRegister {
                value = UInt64(UInt32(truncatingIfNeeded: value))
            }
            try setX(abort.registerIndex, value: value)
        }
    }

    private func generalPurposeRegister(_ index: Int) throws(HypervisorError) -> hv_reg_t? {
        guard (0...31).contains(index) else { throw .invalidRegisterIndex(index) }
        guard index != 31 else { return nil }
        return hv_reg_t(rawValue: HV_REG_X0.rawValue + UInt32(index))
    }

    private func getRegister(_ register: hv_reg_t) throws(HypervisorError) -> UInt64 {
        var value: UInt64 = 0
        try hvCheck(hv_vcpu_get_reg(vcpu, register, &value), context: "hv_vcpu_get_reg")
        return value
    }

    private func setRegister(_ register: hv_reg_t, value: UInt64) throws(HypervisorError) {
        try hvCheck(hv_vcpu_set_reg(vcpu, register, value), context: "hv_vcpu_set_reg")
    }

    private func getSystemRegister(_ register: hv_sys_reg_t) throws(HypervisorError) -> UInt64 {
        var value: UInt64 = 0
        try hvCheck(hv_vcpu_get_sys_reg(vcpu, register, &value), context: "hv_vcpu_get_sys_reg")
        return value
    }

    private func setSystemRegister(_ register: hv_sys_reg_t, value: UInt64) throws(HypervisorError) {
        try hvCheck(hv_vcpu_set_sys_reg(vcpu, register, value), context: "hv_vcpu_set_sys_reg")
    }
}
