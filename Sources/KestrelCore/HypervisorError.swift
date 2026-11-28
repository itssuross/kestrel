import Hypervisor

public enum HypervisorError: Error, CustomStringConvertible, Sendable {
    case framework(code: hv_return_t, context: StaticString)
    case invalidMemorySize(Int)
    case unalignedMemoryAddress(ipa: UInt64, alignment: Int)
    case memoryOutOfBounds(ipa: UInt64, count: Int)
    case memoryAllocationFailed(size: Int, code: Int32)
    case invalidRegisterIndex(Int)
    case invalidDataAbortSyndrome(UInt64)
    case unmappedMMIO(ipa: UInt64, accessSize: Int)
    case missingVCPUExitState
    case unsupportedExitReason(UInt32)
    case unsupportedExceptionClass(UInt64)

    public var description: String {
        switch self {
        case let .framework(code, context):
            "\(context) failed with \(Self.statusName(code))"
        case let .invalidMemorySize(size):
            "Invalid guest RAM size \(size) bytes"
        case let .unalignedMemoryAddress(ipa, alignment):
            "Guest RAM IPA 0x\(String(ipa, radix: 16)) must be aligned to \(alignment) bytes"
        case let .memoryOutOfBounds(ipa, count):
            "Guest RAM access at IPA 0x\(String(ipa, radix: 16)) with length \(count) is out of bounds"
        case let .memoryAllocationFailed(size, code):
            "posix_memalign failed with code \(code) while allocating \(size) bytes of guest RAM"
        case let .invalidRegisterIndex(index):
            "Invalid AArch64 general-purpose register index \(index)"
        case let .invalidDataAbortSyndrome(esr):
            "Invalid Data Abort syndrome 0x\(String(esr, radix: 16))"
        case let .unmappedMMIO(ipa, accessSize):
            "Unmapped MMIO access at IPA 0x\(String(ipa, radix: 16)) with size \(accessSize)"
        case .missingVCPUExitState:
            "hv_vcpu_create returned no exit state"
        case let .unsupportedExitReason(reason):
            "Unsupported vCPU exit reason \(reason)"
        case let .unsupportedExceptionClass(exceptionClass):
            "Unsupported exception class 0x\(String(exceptionClass, radix: 16))"
        }
    }

    private static func statusName(_ code: hv_return_t) -> String {
        switch Int(code) {
        case HV_ERROR: "HV_ERROR"
        case HV_BUSY: "HV_BUSY"
        case HV_BAD_ARGUMENT: "HV_BAD_ARGUMENT"
        case HV_NO_RESOURCES: "HV_NO_RESOURCES"
        case HV_NO_DEVICE: "HV_NO_DEVICE"
        case HV_DENIED: "HV_DENIED"
        case HV_UNSUPPORTED: "HV_UNSUPPORTED"
        default: "unknown Hypervisor.framework status \(code)"
        }
    }
}

public func hvCheck(
    _ status: hv_return_t,
    context: StaticString = #function
) throws(HypervisorError) {
    guard status == hv_return_t(HV_SUCCESS) else {
        throw .framework(code: status, context: context)
    }
}
