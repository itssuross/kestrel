import Foundation

public final class PL061GPIO: MMIODevice, @unchecked Sendable {
    public static let defaultBaseAddress: UInt64 = 0x0903_0000
    public static let defaultSize: UInt64 = 0x1000
    public static let defaultIRQIntID: UInt32 = 39
    public static let powerButtonPin: UInt8 = 3

    public let baseAddress = defaultBaseAddress
    public let size = defaultSize

    private let lock = NSLock()
    private var interruptCallback: (@Sendable () -> Void)?
    private var data: UInt8 = 0
    private var direction: UInt8 = 0
    private var interruptSense: UInt8 = 0
    private var interruptBothEdges: UInt8 = 0
    private var interruptEvent: UInt8 = 0
    private var interruptEnable: UInt8 = 0
    private var rawInterruptStatus: UInt8 = 0
    private var alternateFunction: UInt8 = 0

    public init() {}

    public var onInterrupt: (@Sendable () -> Void)? {
        get { lock.withLock { interruptCallback } }
        set { lock.withLock { interruptCallback = newValue } }
    }

    public func read(offset: UInt64, accessSize: Int) -> UInt64 {
        lock.withLock {
            switch offset {
            case 0x000...0x3fc: return UInt64(data & UInt8((offset >> 2) & 0xff))
            case 0x400: return UInt64(direction)
            case 0x404: return UInt64(interruptSense)
            case 0x408: return UInt64(interruptBothEdges)
            case 0x40c: return UInt64(interruptEvent)
            case 0x410: return UInt64(interruptEnable)
            case 0x414: return UInt64(rawInterruptStatus)
            case 0x418: return UInt64(rawInterruptStatus & interruptEnable)
            case 0x420: return UInt64(alternateFunction)
            case 0xfe0: return 0x61
            case 0xfe4: return 0x10
            case 0xfe8: return 0x04
            case 0xfec: return 0x00
            case 0xff0: return 0x0d
            case 0xff4: return 0xf0
            case 0xff8: return 0x05
            case 0xffc: return 0xb1
            default: return 0
            }
        }
    }

    public func write(offset: UInt64, accessSize: Int, value: UInt64) {
        let byte = UInt8(truncatingIfNeeded: value)
        let callback = lock.withLock { () -> (@Sendable () -> Void)? in
            switch offset {
            case 0x000...0x3fc:
                let mask = UInt8((offset >> 2) & 0xff) & direction
                data = (data & ~mask) | (byte & mask)
            case 0x400: direction = byte
            case 0x404: interruptSense = byte
            case 0x408: interruptBothEdges = byte
            case 0x40c: interruptEvent = byte
            case 0x410:
                let wasPending = rawInterruptStatus & interruptEnable != 0
                interruptEnable = byte
                if !wasPending && rawInterruptStatus & interruptEnable != 0 { return interruptCallback }
            case 0x41c: rawInterruptStatus &= ~byte
            case 0x420: alternateFunction = byte
            default: break
            }
            return nil
        }
        callback?()
    }

    public func pressPowerButton() {
        let callback = lock.withLock {
            let pin: UInt8 = 1 << Self.powerButtonPin
            data |= pin
            rawInterruptStatus |= pin
            let pending = rawInterruptStatus & interruptEnable != 0
            data &= ~pin
            return pending ? interruptCallback : nil
        }
        callback?()
    }
}
