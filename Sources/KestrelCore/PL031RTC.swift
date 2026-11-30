import Foundation
import os

public final class PL031RTC: MMIODevice, @unchecked Sendable {
    public static let defaultBaseAddress: UInt64 = 0x0901_0000
    public static let defaultSize: UInt64 = 0x1000
    public static let defaultIRQIntID: UInt32 = 34
    public let baseAddress = defaultBaseAddress
    public let size = defaultSize

    private let lock = OSAllocatedUnfairLock()
    private var offsetSeconds: Int64 = 0
    private var matchValue: UInt32 = 0
    private var control: UInt32 = 1
    private var imsc: UInt32 = 0
    private var ris: UInt32 = 0

    private var interruptCallback: (@Sendable () -> Void)?
    private var alarm: DispatchSourceTimer?

    public var onInterrupt: (@Sendable () -> Void)? {
        get { lock.withLock { interruptCallback } }
        set { lock.withLock { interruptCallback = newValue } }
    }

    private var timestamp: UInt32 {
        UInt32(truncatingIfNeeded: Int64(Date().timeIntervalSince1970) + offsetSeconds)
    }

    public init() {}

    public func read(offset: UInt64, accessSize: Int) -> UInt64 {
        lock.withLock {
            switch offset {
            case 0x000:
                return UInt64(timestamp)
            case 0x004: return UInt64(matchValue)
            case 0x00c: return UInt64(control)
            case 0x010: return UInt64(imsc)
            case 0x014: return UInt64(ris)
            case 0x018: return UInt64(ris & imsc)
            case 0xfe0: return 0x31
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
        let word = UInt32(truncatingIfNeeded: value)
        let callback = lock.withLock { () -> (@Sendable () -> Void)? in
            let wasPending = ris & imsc != 0
            switch offset {
            case 0x004:
                matchValue = word
                if word != 0 { ris = 1 }
            case 0x008: offsetSeconds = Int64(word) - Int64(Date().timeIntervalSince1970)
            case 0x00c: control = word
            case 0x010: imsc = word & 1
            case 0x01c:
                ris &= ~word
                return nil
            default: return nil
            }
            alarm?.cancel()
            alarm = nil
            if matchValue != 0 && imsc != 0 {
                if timestamp >= matchValue {
                    ris = 1
                } else {
                    let timer = DispatchSource.makeTimerSource()
                    let deadline = time_t(matchValue) - Int(offsetSeconds)
                    timer.schedule(wallDeadline: DispatchWallTime(timespec: timespec(tv_sec: deadline, tv_nsec: 0)))
                    timer.setEventHandler { [weak self] in self?.matchAlarm() }
                    alarm = timer
                    timer.resume()
                }
            }
            return !wasPending && ris & imsc != 0 ? interruptCallback : nil
        }
        callback?()
    }

    private func matchAlarm() {
        let callback = lock.withLock { () -> (@Sendable () -> Void)? in
            guard matchValue != 0, timestamp >= matchValue, imsc != 0, ris == 0 else { return nil }
            ris = 1
            return interruptCallback
        }
        callback?()
    }
}
