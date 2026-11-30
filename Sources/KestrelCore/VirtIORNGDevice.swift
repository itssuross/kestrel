import Darwin
import Foundation

public final class VirtIORNGDevice: MMIODevice, @unchecked Sendable {
    public static let defaultBaseAddress: UInt64 = 0x0a00_1000
    public static let defaultSize: UInt64 = 0x1000
    public static let defaultIRQIntID: UInt32 = 49
    public let baseAddress = defaultBaseAddress
    public let size = defaultSize

    private struct Registers {
        var deviceFeaturesSel: UInt32 = 0
        var driverFeaturesSel: UInt32 = 0
        var driverFeatures: [UInt32] = [0, 0]
        var queueSel: UInt32 = 0
        var interruptStatus: UInt32 = 0
        var status: UInt32 = 0
    }

    private let lock = NSLock()
    private let queue = VirtQueue(queueNumMax: 64)
    private var memory: GuestMemory?
    private var registers = Registers()
    private var interruptCallback: (@Sendable () -> Void)?

    public init(memory: GuestMemory) {
        self.memory = memory
    }

    public var onInterrupt: (@Sendable () -> Void)? {
        get { lock.withLock { interruptCallback } }
        set { lock.withLock { interruptCallback = newValue } }
    }

    func detachMemory() {
        lock.withLock { memory = nil }
    }

    private func features(_ selector: UInt32) -> UInt32 {
        switch selector {
        case 0: VirtQueue.featureIndirectDesc
        case 1: 1
        default: 0
        }
    }

    public func read(offset: UInt64, accessSize: Int) -> UInt64 {
        guard accessSize == 4 else { return 0 }
        return lock.withLock {
            switch offset {
            case 0x000: return 0x7472_6976
            case 0x004: return 2
            case 0x008: return 4
            case 0x00c: return 0x4b53_544c
            case 0x010: return UInt64(features(registers.deviceFeaturesSel))
            case 0x034: return registers.queueSel == 0 ? UInt64(queue.queueNumMax) : 0
            case 0x044: return registers.queueSel == 0 && queue.ready ? 1 : 0
            case 0x060: return UInt64(registers.interruptStatus)
            case 0x070: return UInt64(registers.status)
            default: return 0
            }
        }
    }

    public func write(offset: UInt64, accessSize: Int, value: UInt64) {
        guard accessSize == 4 else { return }
        let word = UInt32(truncatingIfNeeded: value)
        let callback: (@Sendable () -> Void)? = lock.withLock {
            switch offset {
            case 0x014: registers.deviceFeaturesSel = word
            case 0x020:
                if registers.driverFeaturesSel < 2 {
                    registers.driverFeatures[Int(registers.driverFeaturesSel)] = word
                }
            case 0x024: registers.driverFeaturesSel = word
            case 0x030: registers.queueSel = word
            case 0x050:
                if word == 0, let memory, processQueue(memory) {
                    return interruptCallback
                }
            case 0x064: registers.interruptStatus &= ~word
            case 0x070:
                if word == 0 {
                    registers = Registers()
                    queue.reset()
                } else {
                    registers.status = word | (registers.status & 0x40)
                    if registers.driverFeatures[1] != 1 || registers.driverFeatures[0] & ~features(0) != 0 {
                        registers.status &= ~8 // FEATURES_OK
                    }
                }
            default:
                if registers.queueSel == 0 { queue.configure(offset: offset, value: word) }
            }
            return nil
        }
        callback?()
    }

    private func processQueue(_ memory: GuestMemory) -> Bool {
        guard registers.status & 0xcc == 0x0c else { return false }
        let allowIndirect = registers.driverFeatures[0] & VirtQueue.featureIndirectDesc != 0
        var completed = false
        do {
            while let chain = try queue.popAvailableChain(memory: memory, allowIndirect: allowIndirect) {
                let length = (try? fillChain(chain.buffers, memory)) ?? 0
                try queue.pushUsed(headIndex: chain.headIndex, bytesWritten: length, memory: memory)
                registers.interruptStatus |= 1
                completed = true
            }
        } catch {
            registers.status |= 0x40 // DEVICE_NEEDS_RESET
            registers.interruptStatus |= 2
            return true
        }
        return completed
    }

    private func fillChain(_ buffers: [VirtQueueBuffer], _ memory: GuestMemory) throws -> UInt32 {
        let writable = buffers.filter { $0.isDeviceWritable && $0.length > 0 }
        var total = 0
        for buffer in writable {
            let length = Int(buffer.length)
            _ = try memory.checkedOffset(ipa: buffer.address, count: length)
            total += length
            guard total <= Int(UInt32.max) else { throw POSIXError(.EINVAL) }
        }

        var entropy = Data(count: min(total, 64 * 1024))
        for buffer in writable {
            var written = 0
            while written < Int(buffer.length) {
                let length = min(Int(buffer.length) - written, entropy.count)
                entropy.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                    // SAFETY: length is positive and bounded by the writable buffer size.
                    Darwin.arc4random_buf(bytes.baseAddress!, length)
                }
                try memory.write(data: entropy.prefix(length), atIPA: buffer.address + UInt64(written))
                written += length
            }
        }
        return UInt32(total)
    }
}
