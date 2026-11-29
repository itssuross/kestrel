import Darwin
import Foundation

public final class VirtIOBlockDevice: MMIODevice, @unchecked Sendable {
    public static let defaultBaseAddress: UInt64 = 0x0a00_0000
    public static let defaultSize: UInt64 = 0x1000
    public static let defaultIRQIntID: UInt32 = 48
    public let baseAddress = defaultBaseAddress
    public let size = defaultSize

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

    private struct Descriptor {
        let address: UInt64
        let length: Int
        let writable: Bool
    }

    private let lock = NSLock()
    private let storage: (any BlockStorage)?
    private var memory: GuestMemory?
    private var registers = Registers()
    private var interruptCallback: (@Sendable () -> Void)?

    public init(memory: GuestMemory, storage: (any BlockStorage)?) {
        self.memory = memory
        self.storage = storage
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
        case 0: (1 << 9) | (storage?.isReadOnly == true ? 1 << 5 : 0)
        case 1: 1
        default: 0
        }
    }

    public func read(offset: UInt64, accessSize: Int) -> UInt64 {
        lock.withLock {
            if (0x100..<0x108).contains(offset), [1, 2, 4, 8].contains(accessSize),
               offset + UInt64(accessSize) <= 0x108 {
                let capacity = storage?.sectorCount ?? 0
                let mask = UInt64.max >> (64 - accessSize * 8)
                return (capacity >> ((offset - 0x100) * 8)) & mask
            }
            guard accessSize == 4 else { return 0 }
            switch offset {
            case 0x000: return 0x7472_6976
            case 0x004: return 2
            case 0x008: return storage == nil ? 0 : 2
            case 0x00c: return 0x4b53_544c
            case 0x010: return UInt64(features(registers.deviceFeaturesSel))
            case 0x034: return registers.queueSel == 0 && storage != nil ? 256 : 0
            case 0x044: return registers.queueSel == 0 && registers.ready ? 1 : 0
            case 0x060: return UInt64(registers.interruptStatus)
            case 0x070: return UInt64(registers.status)
            case 0x0fc: return 0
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
                if word == 0, let memory, let storage, processQueue(memory, storage) {
                    return interruptCallback
                }
            case 0x064: registers.interruptStatus &= ~word
            case 0x070:
                if word == 0 {
                    registers = Registers()
                } else {
                    registers.status = word
                    if registers.driverFeatures[1] != 1 || registers.driverFeatures[0] & ~features(0) != 0 {
                        registers.status &= ~8 // FEATURES_OK
                    }
                }
            default:
                if registers.queueSel == 0 && storage != nil { configureQueue(offset, word) }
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
            registers.queueNum = word <= 256 && word.nonzeroBitCount == 1 ? UInt16(word) : 0
        case 0x080, 0x084: registers.desc = address(registers.desc)
        case 0x090, 0x094: registers.driver = address(registers.driver)
        case 0x0a0, 0x0a4: registers.device = address(registers.device)
        default: break
        }
    }

    private func processQueue(_ memory: GuestMemory, _ storage: any BlockStorage) -> Bool {
        let count = registers.queueNum
        guard registers.ready, registers.status & 0xcc == 0x0c else { return false }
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
                let length = (try? complete(head, memory, storage)) ?? 0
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

    private func chain(_ head: UInt16, _ memory: GuestMemory) throws -> [Descriptor] {
        var index = head
        var descriptors: [Descriptor] = []
        while index < registers.queueNum && descriptors.count < Int(registers.queueNum) {
            let entry = registers.desc + UInt64(index) * 16
            let flags = try memory.readUInt16(atIPA: entry + 12)
            guard flags & ~3 == 0 else { break }
            descriptors.append(Descriptor(
                address: try memory.readUInt64(atIPA: entry),
                length: Int(try memory.readUInt32(atIPA: entry + 8)),
                writable: flags & 2 != 0
            ))
            if flags & 1 == 0 { return descriptors }
            index = try memory.readUInt16(atIPA: entry + 14)
        }
        throw POSIXError(.EINVAL)
    }

    private func complete(_ head: UInt16, _ memory: GuestMemory, _ storage: any BlockStorage) throws -> UInt32 {
        let descriptors = try chain(head, memory)
        guard descriptors.count >= 2, let header = descriptors.first, let status = descriptors.last,
              status.writable, status.length >= 1 else { throw POSIXError(.EINVAL) }
        _ = try memory.checkedOffset(ipa: status.address, count: 1)
        var result: UInt8 = 0
        var written: UInt32 = 1
        do {
            guard !header.writable, header.length >= 16 else { throw POSIXError(.EINVAL) }
            _ = try memory.checkedOffset(ipa: header.address, count: 16)
            let type = try memory.readUInt32(atIPA: header.address)
            let sector = try memory.readUInt64(atIPA: header.address + 8)
            let buffers = descriptors.dropFirst().dropLast()
            switch type {
            case 0, 1:
                written += try transfer(buffers, sector: sector, reading: type == 0, memory: memory, storage: storage)
            case 4:
                guard buffers.isEmpty else { throw POSIXError(.EINVAL) }
                try storage.flush()
            default:
                result = 2 // VIRTIO_BLK_S_UNSUPP
            }
        } catch {
            result = 1 // VIRTIO_BLK_S_IOERR
        }
        try memory.write(data: Data([result]), atIPA: status.address)
        return written
    }

    private func transfer(
        _ buffers: ArraySlice<Descriptor>, sector: UInt64, reading: Bool,
        memory: GuestMemory, storage: any BlockStorage
    ) throws -> UInt32 {
        var total = 0
        for buffer in buffers {
            guard buffer.writable == reading else { throw POSIXError(.EINVAL) }
            _ = try memory.checkedOffset(ipa: buffer.address, count: buffer.length)
            total += buffer.length
        }
        guard total <= memory.size, total < Int(UInt32.max), total.isMultiple(of: 512),
              sector <= storage.sectorCount, UInt64(total / 512) <= storage.sectorCount - sector else {
            throw POSIXError(.EINVAL)
        }
        if reading {
            let data = try storage.readSectors(startSector: sector, count: total / 512)
            guard data.count == total else { throw POSIXError(.EIO) }
            var start = data.startIndex
            for buffer in buffers {
                let end = start + buffer.length
                try memory.write(data: data[start..<end], atIPA: buffer.address)
                start = end
            }
            return UInt32(total)
        }
        guard !storage.isReadOnly else { throw POSIXError(.EROFS) }
        var data = Data()
        data.reserveCapacity(total)
        for buffer in buffers {
            data.append(try memory.readBytes(atIPA: buffer.address, count: buffer.length))
        }
        try storage.writeSectors(startSector: sector, data: data)
        return 0
    }
}
