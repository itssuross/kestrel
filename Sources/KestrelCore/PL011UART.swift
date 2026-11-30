import Foundation

public protocol MMIODevice {
    var baseAddress: UInt64 { get }
    var size: UInt64 { get }

    func read(offset: UInt64, accessSize: Int) -> UInt64
    func write(offset: UInt64, accessSize: Int, value: UInt64)
}

public final class PL011UART: MMIODevice, @unchecked Sendable {
    public static let defaultIRQIntID: UInt32 = 33
    public let baseAddress: UInt64 = 0x0900_0000
    public let size: UInt64 = 0x1000

    private static let rxCapacity = 4096
    private static let rxInterrupt: UInt32 = 1 << 4

    private let sink: @Sendable (UInt8) -> Void
    private let lock = NSLock()
    private var controlRegisters: [UInt64: UInt32] = [:]
    private var rxQueue: [UInt8] = []
    private var ris: UInt32 = 0
    private var imsc: UInt32 = 0
    private var interruptCallback: (@Sendable () -> Void)?

    public init(sink: (@Sendable (UInt8) -> Void)? = nil) {
        self.sink = sink ?? { byte in
            try? FileHandle.standardOutput.write(contentsOf: Data([byte]))
        }
    }

    public var onInterrupt: (@Sendable () -> Void)? {
        get { lock.withLock { interruptCallback } }
        set { lock.withLock { interruptCallback = newValue } }
    }

    public func pushRXBytes(_ bytes: [UInt8]) {
        let callback = lock.withLock {
            guard !bytes.isEmpty else { return nil as (@Sendable () -> Void)? }
            rxQueue.append(contentsOf: bytes.prefix(Self.rxCapacity - rxQueue.count))
            ris |= Self.rxInterrupt
            return ris & imsc != 0 ? interruptCallback : nil
        }
        callback?()
    }

    public func read(offset: UInt64, accessSize: Int) -> UInt64 {
        lock.withLock {
            switch offset {
            case 0x000:
                guard !rxQueue.isEmpty else { return 0 }
                let byte = rxQueue.removeFirst()
                if rxQueue.isEmpty { ris &= ~Self.rxInterrupt }
                return UInt64(byte)
            case 0x018:
                return 0x80 | (rxQueue.isEmpty ? 0x10 : 0) | (rxQueue.count == Self.rxCapacity ? 0x40 : 0)
            case 0x038: return UInt64(imsc)
            case 0x03c: return UInt64(ris)
            case 0x040: return UInt64(ris & imsc)
            case 0xfe0: return 0x11
            case 0xfe4: return 0x10
            case 0xfe8: return 0x14
            case 0xfec: return 0x00
            case 0xff0: return 0x0d
            case 0xff4: return 0xf0
            case 0xff8: return 0x05
            case 0xffc: return 0xb1
            default: return UInt64(controlRegisters[offset, default: 0])
            }
        }
    }

    public func write(offset: UInt64, accessSize: Int, value: UInt64) {
        if offset == 0x000 {
            sink(UInt8(truncatingIfNeeded: value))
            return
        }

        let callback: (@Sendable () -> Void)? = lock.withLock {
            switch offset {
            case 0x024, 0x028, 0x02c, 0x030:
                controlRegisters[offset] = UInt32(truncatingIfNeeded: value)
                return nil
            case 0x038:
                imsc = UInt32(value & 0x7ff)
            case 0x044:
                ris &= ~UInt32(truncatingIfNeeded: value)
                if !rxQueue.isEmpty { ris |= Self.rxInterrupt }
            default:
                return nil
            }
            return ris & imsc != 0 ? interruptCallback : nil
        }
        callback?()
    }
}
