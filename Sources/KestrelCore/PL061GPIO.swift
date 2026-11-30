import Foundation
import os

public final class PL061GPIO: MMIODevice, @unchecked Sendable {
    public static let defaultBaseAddress: UInt64 = 0x0903_0000
    public static let defaultSize: UInt64 = 0x1000
    public static let defaultIRQIntID: UInt32 = 39
    public static let powerButtonPin: UInt8 = 3

    public static let defaultDebounceMilliseconds: UInt32 = 10

    public let baseAddress = defaultBaseAddress
    public let size = defaultSize

    private let lock = OSAllocatedUnfairLock()
    private var interruptCallback: (@Sendable () -> Void)?
    private var pressGeneration: UInt64 = 0
    private var data: UInt8 = 0
    private var direction: UInt8 = 0
    private var interruptSense: UInt8 = 0
    private var interruptBothEdges: UInt8 = 0
    private var interruptEvent: UInt8 = 0
    private var interruptEnable: UInt8 = 0
    private var edgeStatus: UInt8 = 0
    private var rawInterruptStatus: UInt8 {
        let activeLevels = ~(data ^ interruptEvent) & interruptSense
        return (edgeStatus & ~interruptSense) | activeLevels
    }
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
            let pending = rawInterruptStatus & interruptEnable
            switch offset {
            case 0x000...0x3fc:
                let mask = UInt8((offset >> 2) & 0xff) & direction
                data = (data & ~mask) | (byte & mask)
            case 0x400: direction = byte
            case 0x404: interruptSense = byte
            case 0x408: interruptBothEdges = byte
            case 0x40c: interruptEvent = byte
            case 0x410: interruptEnable = byte
            case 0x41c: edgeStatus &= ~byte
            case 0x420: alternateFunction = byte
            default: break
            }
            return rawInterruptStatus & interruptEnable & ~pending != 0 ? interruptCallback : nil
        }
        callback?()
    }

    public func pressPowerButton(holdMilliseconds: UInt32 = 15) {
        let (generation, callback) = lock.withLock {
            pressGeneration &+= 1
            return (pressGeneration, setPowerButton(high: true))
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(Int(holdMilliseconds))) { [weak self] in
            guard let self else { return }
            let callback = lock.withLock {
                generation == pressGeneration ? setPowerButton(high: false) : nil
            }
            callback?()
        }
        callback?()
    }

    private func setPowerButton(high: Bool) -> (@Sendable () -> Void)? {
        let pin: UInt8 = 1 << Self.powerButtonPin
        let changed = (data & pin != 0) != high
        data = high ? data | pin : data & ~pin
        let active = (interruptEvent & pin != 0) == high
        guard changed else { return nil }
        if interruptSense & pin == 0 {
            guard interruptBothEdges & pin != 0 || active else { return nil }
            edgeStatus |= pin
        }
        return rawInterruptStatus & interruptEnable & pin != 0 ? interruptCallback : nil
    }
}
