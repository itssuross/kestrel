import Darwin
import Foundation

public final class VirtIORNGDevice: MMIODevice, @unchecked Sendable {
    public static let defaultBaseAddress: UInt64 = 0x0a00_1000
    public static let defaultSize: UInt64 = 0x1000
    public static let defaultIRQIntID: UInt32 = 49
    public let baseAddress = defaultBaseAddress
    public let size = defaultSize

    private static let queueNumMax: UInt32 = 64

    private struct Registers {
        var deviceFeaturesSel: UInt32 = 0
        var driverFeaturesSel: UInt32 = 0
        var driverFeatures: [UInt32] = [0, 0]
        var queueSel: UInt32 = 0
        var queueNum: UInt16 = 0
        var ready = false
        var desc: UInt64 = 0
        var driver: UInt64 = 0
        var device: UInt64 = 0
        var lastAvailIdx: UInt16 = 0
        var usedIdx: UInt16 = 0
        var interruptStatus: UInt32 = 0
        var status: UInt32 = 0
    }

    private struct Buffer {
        let address: UInt64
        let length: Int
    }

    private let lock = NSLock()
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

    public func read(offset: UInt64, accessSize: Int) -> UInt64 {
        guard accessSize == 4 else { return 0 }
        return lock.withLock {
            switch offset {
            case 0x000: return 0x7472_6976
            case 0x004: return 2
            case 0x008: return 4
            case 0x00c: return 0x4b53_544c
            case 0x010: return registers.deviceFeaturesSel == 1 ? 1 : 0
            case 0x034: return registers.queueSel == 0 ? UInt64(Self.queueNumMax) : 0
            case 0x044: return registers.queueSel == 0 && registers.ready ? 1 : 0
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
                } else {
                    registers.status = word | (registers.status & 0x40)
                    if registers.driverFeatures != [0, 1] {
                        registers.status &= ~8 // FEATURES_OK
                    }
                }
            default:
                if registers.queueSel == 0 { configureQueue(offset, word) }
            }
            return nil
        }
        callback?()
    }

    private func configureQueue(_ offset: UInt64, _ word: UInt32) {
        if offset == 0x044 {
            registers.ready = word == 1 && registers.queueNum != 0
            return
        }
        guard !registers.ready else { return }

        func address(_ old: UInt64) -> UInt64 {
            if offset & 4 == 0 { return (old & 0xffff_ffff_0000_0000) | UInt64(word) }
            return (UInt64(word) << 32) | (old & 0xffff_ffff)
        }

        switch offset {
        case 0x038:
            registers.queueNum = word <= Self.queueNumMax && word.nonzeroBitCount == 1 ? UInt16(word) : 0
        case 0x080, 0x084: registers.desc = address(registers.desc)
        case 0x090, 0x094: registers.driver = address(registers.driver)
        case 0x0a0, 0x0a4: registers.device = address(registers.device)
        default: break
        }
    }

    private func processQueue(_ memory: GuestMemory) -> Bool {
        guard registers.ready, registers.status & 0xcc == 0x0c else { return false }
        let count = registers.queueNum
        do {
            _ = try memory.checkedOffset(ipa: registers.desc, count: Int(count) * 16)
            _ = try memory.checkedOffset(ipa: registers.driver, count: 4 + Int(count) * 2)
            _ = try memory.checkedOffset(ipa: registers.device, count: 4 + Int(count) * 8)
            let available = try memory.readUInt16(atIPA: registers.driver + 2)
            guard available != registers.lastAvailIdx else { return false }
            guard available &- registers.lastAvailIdx <= count else { throw POSIXError(.EINVAL) }
            OSMemoryBarrier()
            while registers.lastAvailIdx != available {
                let slot = UInt64(registers.lastAvailIdx % count)
                let head = try memory.readUInt16(atIPA: registers.driver + 4 + slot * 2)
                let length = (try? fillChain(head, memory)) ?? 0
                let used = registers.device + 4 + UInt64(registers.usedIdx % count) * 8
                try memory.writeUInt32(UInt32(head), atIPA: used)
                try memory.writeUInt32(length, atIPA: used + 4)
                registers.usedIdx &+= 1
                OSMemoryBarrier()
                try memory.writeUInt16(registers.usedIdx, atIPA: registers.device + 2)
                registers.lastAvailIdx &+= 1
            }
            registers.interruptStatus |= 1
        } catch {
            registers.status |= 0x40 // DEVICE_NEEDS_RESET
            registers.interruptStatus |= 2
        }
        return true
    }

    private func fillChain(_ head: UInt16, _ memory: GuestMemory) throws -> UInt32 {
        var index = head
        var visited: UInt64 = 0
        var buffers: [Buffer] = []
        var total = 0
        while true {
            guard index < registers.queueNum, visited & (1 << index) == 0 else { throw POSIXError(.EINVAL) }
            visited |= 1 << index
            let entry = registers.desc + UInt64(index) * 16
            let flags = try memory.readUInt16(atIPA: entry + 12)
            guard flags & ~3 == 0 else { throw POSIXError(.EINVAL) }
            if flags & 2 != 0 {
                let length = Int(try memory.readUInt32(atIPA: entry + 8))
                if length > 0 {
                    let address = try memory.readUInt64(atIPA: entry)
                    _ = try memory.checkedOffset(ipa: address, count: length)
                    total += length
                    guard total <= Int(UInt32.max) else { throw POSIXError(.EINVAL) }
                    buffers.append(Buffer(address: address, length: length))
                }
            }
            if flags & 1 == 0 { break }
            index = try memory.readUInt16(atIPA: entry + 14)
        }

        var entropy = Data(count: min(total, 64 * 1024))
        for buffer in buffers {
            var written = 0
            while written < buffer.length {
                let length = min(buffer.length - written, entropy.count)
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
