import Foundation

public protocol MMIODevice {
    var baseAddress: UInt64 { get }
    var size: UInt64 { get }

    func read(offset: UInt64, accessSize: Int) -> UInt64
    func write(offset: UInt64, accessSize: Int, value: UInt64)
}

public final class PL011UART: MMIODevice {
    public let baseAddress: UInt64 = 0x0900_0000
    public let size: UInt64 = 0x1000

    private let sink: @Sendable (UInt8) -> Void
    private var controlRegisters: [UInt64: UInt32] = [:]

    public init(sink: (@Sendable (UInt8) -> Void)? = nil) {
        self.sink = sink ?? { byte in
            try? FileHandle.standardOutput.write(contentsOf: Data([byte]))
        }
    }

    public func read(offset: UInt64, accessSize: Int) -> UInt64 {
        switch offset {
        case 0x018:
            0x0000_0090 // UARTFR: TXFE (bit 7) and RXFE (bit 4).
        default:
            UInt64(controlRegisters[offset, default: 0])
        }
    }

    public func write(offset: UInt64, accessSize: Int, value: UInt64) {
        switch offset {
        case 0x000:
            sink(UInt8(truncatingIfNeeded: value))
        case 0x024, 0x028, 0x02C, 0x030, 0x038:
            controlRegisters[offset] = UInt32(truncatingIfNeeded: value)
        default:
            break
        }
    }
}
