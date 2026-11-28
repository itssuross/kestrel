public struct DataAbortSyndrome {
    public let accessSize: Int
    public let isSignExtending: Bool
    public let registerIndex: Int
    public let uses64BitRegister: Bool
    public let isWrite: Bool

    public init(esr: UInt64) throws(HypervisorError) {
        // ESR_EL2 Data Abort ISS: ISV, SAS, SSE, SRT, SF and WnR.
        guard esr & (1 << 24) != 0 else {
            throw .invalidDataAbortSyndrome(esr)
        }
        accessSize = 1 << Int((esr >> 22) & 0b11)
        isSignExtending = esr & (1 << 21) != 0
        registerIndex = Int((esr >> 16) & 0b1_1111)
        uses64BitRegister = esr & (1 << 15) != 0
        isWrite = esr & (1 << 6) != 0
    }
}

public final class MMIODispatcher {
    private var devices: [any MMIODevice] = []

    public init() {}

    public func register(_ device: any MMIODevice) {
        devices.append(device)
    }

    public func read(atIPA ipa: UInt64, accessSize: Int) throws(HypervisorError) -> UInt64 {
        let (device, offset) = try resolve(ipa: ipa, accessSize: accessSize)
        return device.read(offset: offset, accessSize: accessSize)
    }

    public func write(atIPA ipa: UInt64, accessSize: Int, value: UInt64) throws(HypervisorError) {
        let (device, offset) = try resolve(ipa: ipa, accessSize: accessSize)
        device.write(offset: offset, accessSize: accessSize, value: value)
    }

    private func resolve(
        ipa: UInt64,
        accessSize: Int
    ) throws(HypervisorError) -> (any MMIODevice, UInt64) {
        guard accessSize > 0 else {
            throw .unmappedMMIO(ipa: ipa, accessSize: accessSize)
        }
        let span = UInt64(accessSize)
        for device in devices where ipa >= device.baseAddress && span <= device.size {
            let offset = ipa - device.baseAddress
            if offset <= device.size - span {
                return (device, offset)
            }
        }
        throw .unmappedMMIO(ipa: ipa, accessSize: accessSize)
    }
}
