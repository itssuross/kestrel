import Hypervisor

public enum VMExitStatus: Equatable, Sendable {
    case systemOff
    case systemReset
    case canceled
}

public final class VirtualCPU {
    private enum PSCIFunction: UInt64 {
        case version = 0x8400_0000
        case systemOff = 0x8400_0008
        case systemReset = 0x8400_0009
        case features = 0x8400_000A
    }

    private let vcpu: hv_vcpu_t
    private let exitPtr: UnsafePointer<hv_vcpu_exit_t>

    public init() throws(HypervisorError) {
        var vcpu: hv_vcpu_t = 0
        var exitPtr: UnsafeMutablePointer<hv_vcpu_exit_t>?
        try hvCheck(hv_vcpu_create(&vcpu, &exitPtr, nil), context: "hv_vcpu_create")
        guard let exitPtr else {
            _ = hv_vcpu_destroy(vcpu)
            throw .missingVCPUExitState
        }
        self.vcpu = vcpu
        self.exitPtr = UnsafePointer(exitPtr)
    }

    deinit {
        _ = hv_vcpu_destroy(vcpu)
    }

    public func configureBootState(
        entryPC: UInt64,
        stackPointer: UInt64,
        dtbAddress: UInt64 = 0
    ) throws(HypervisorError) {
        try setRegister(HV_REG_CPSR, value: 0x3c5)
        try setRegister(HV_REG_PC, value: entryPC)
        try setRegister(HV_REG_X0, value: dtbAddress)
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
    }

    public func getX(_ index: Int) throws(HypervisorError) -> UInt64 {
        guard let register = try generalPurposeRegister(index) else { return 0 }
        return try getRegister(register)
    }

    public func setX(_ index: Int, value: UInt64) throws(HypervisorError) {
        guard let register = try generalPurposeRegister(index) else { return }
        try setRegister(register, value: value)
    }

    public func run(mmio: MMIODispatcher) throws(HypervisorError) -> VMExitStatus {
        while true {
            try hvCheck(hv_vcpu_run(vcpu), context: "hv_vcpu_run")
            // SAFETY: Hypervisor owns exitPtr until vCPU destruction and updates it on exit.
            let exit = exitPtr.pointee
            switch exit.reason {
            case HV_EXIT_REASON_CANCELED:
                return .canceled
            case HV_EXIT_REASON_EXCEPTION:
                let exceptionClass = (exit.exception.syndrome >> 26) & 0x3F
                switch exceptionClass {
                case 0x24:
                    let abort = try DataAbortSyndrome(esr: exit.exception.syndrome)
                    try handleMMIO(abort, ipa: exit.exception.physical_address, mmio: mmio)
                    let pc = try getRegister(HV_REG_PC)
                    try setRegister(HV_REG_PC, value: pc &+ 4)
                case 0x16:
                    // HVC sets ELR_EL2 to the next instruction.
                    if let status = try handleHVC(syndrome: exit.exception.syndrome) {
                        return status
                    }
                default:
                    throw .unsupportedExceptionClass(exceptionClass)
                }
            default:
                throw .unsupportedExitReason(exit.reason.rawValue)
            }
        }
    }

    private func handleHVC(syndrome: UInt64) throws(HypervisorError) -> VMExitStatus? {
        guard syndrome & 0xFFFF == 0 else {
            try setX(0, value: UInt64.max)
            return nil
        }
        switch PSCIFunction(rawValue: try getX(0)) {
        case .version:
            try setX(0, value: 0x0001_0001)
        case .systemOff:
            return .systemOff
        case .systemReset:
            return .systemReset
        case .features:
            let supported = PSCIFunction(rawValue: try getX(1)) != nil
            try setX(0, value: supported ? 0 : UInt64.max)
        case nil:
            try setX(0, value: UInt64.max)
        }
        return nil
    }

    private func handleMMIO(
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
}
