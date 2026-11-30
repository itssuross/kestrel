import Foundation

public struct GuestCrashReport: Sendable, CustomStringConvertible {
    public let cpuIndex: Int
    public let esrEL2: UInt64
    public let farIPA: UInt64
    public let pc: UInt64
    public let cpsr: UInt64
    public let spEL1: UInt64
    public let elrEL1: UInt64
    public let esrEL1: UInt64
    public let x: [UInt64]

    public init(
        cpuIndex: Int, esrEL2: UInt64, farIPA: UInt64, pc: UInt64, cpsr: UInt64,
        spEL1: UInt64, elrEL1: UInt64, esrEL1: UInt64, x: [UInt64]
    ) {
        precondition(x.count == 31)
        self.cpuIndex = cpuIndex
        self.esrEL2 = esrEL2
        self.farIPA = farIPA
        self.pc = pc
        self.cpsr = cpsr
        self.spEL1 = spEL1
        self.elrEL1 = elrEL1
        self.esrEL1 = esrEL1
        self.x = x
    }

    public var ec: UInt64 { (esrEL2 >> 26) & 0x3F }
    public var iss: UInt64 { esrEL2 & 0x01FF_FFFF }

    public var exceptionClass: String {
        switch ec {
        case 0x00, 0x0E: "Unknown/Illegal"
        case 0x01: "Trapped WFI/WFE"
        case 0x16: "HVC64"
        case 0x17: "SMC64"
        case 0x18: "Trapped MSR/MRS"
        case 0x20, 0x21: "Instruction Abort"
        case 0x22: "PC Alignment"
        case 0x24, 0x25: "Data Abort"
        case 0x26: "SP Alignment"
        case 0x30, 0x31, 0x3C: "Breakpoint"
        case 0x32, 0x33: "Software Step"
        default: String(format: "EC 0x%02llX", ec)
        }
    }

    public var description: String {
        var lines = [
            "vCPU \(cpuIndex) guest exception: \(exceptionClass) "
                + String(format: "(EC=0x%02llx ISS=0x%07llx ESR_EL2=0x%016llx)", ec, iss, esrEL2),
            "PC=\(hex(pc)) CPSR=\(hex(cpsr)) SP_EL1=\(hex(spEL1))",
            "ELR_EL1=\(hex(elrEL1)) ESR_EL1=\(hex(esrEL1)) FAR_IPA=\(hex(farIPA))",
        ]
        for start in stride(from: 0, to: x.count, by: 4) {
            let row = (start..<min(start + 4, x.count)).map { index in
                let name = index < 10 ? " X\(index)" : "X\(index)"
                return "\(name)=\(hex(x[index]))"
            }
            lines.append(row.joined(separator: "  "))
        }
        return lines.joined(separator: "\n")
    }

    private func hex(_ value: UInt64) -> String {
        String(format: "0x%016llx", value)
    }
}
