import Darwin
import Foundation

public final class VirtIOBlockDevice: MMIODevice, @unchecked Sendable {
    public static let defaultBaseAddress: UInt64 = 0x0a00_0000
    public static let defaultSize: UInt64 = 0x1000
    public static let defaultIRQIntID: UInt32 = 48
    public let baseAddress: UInt64
    public let irqIntID: UInt32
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
    private let queue = VirtQueue(queueNumMax: 256)
    private let storage: (any BlockStorage)?
    private var memory: GuestMemory?
    private var registers = Registers()
    private var interruptCallback: (@Sendable () -> Void)?

    public init(
        memory: GuestMemory, storage: (any BlockStorage)?,
        baseAddress: UInt64 = VirtIOBlockDevice.defaultBaseAddress,
        irqIntID: UInt32 = VirtIOBlockDevice.defaultIRQIntID
    ) {
        self.baseAddress = baseAddress
        self.irqIntID = irqIntID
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
        case 0: VirtQueue.featureIndirectDesc | (1 << 9) | (storage?.isReadOnly == true ? 1 << 5 : 0)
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
            case 0x034: return registers.queueSel == 0 && storage != nil ? UInt64(queue.queueNumMax) : 0
            case 0x044: return registers.queueSel == 0 && queue.ready ? 1 : 0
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
                    queue.reset()
                } else {
                    registers.status = word
                    if registers.driverFeatures[1] != 1 || registers.driverFeatures[0] & ~features(0) != 0 {
                        registers.status &= ~8 // FEATURES_OK
                    }
                }
            default:
                if registers.queueSel == 0 && storage != nil {
                    queue.configure(offset: offset, value: word)
                }
            }
            return nil
        }
        callback?()
    }

    private func processQueue(_ memory: GuestMemory, _ storage: any BlockStorage) -> Bool {
        guard registers.status & 0xcc == 0x0c else { return false }
        let allowIndirect = registers.driverFeatures[0] & VirtQueue.featureIndirectDesc != 0
        var completed = false
        do {
            while let chain = try queue.popAvailableChain(memory: memory, allowIndirect: allowIndirect) {
                let length = (try? complete(chain.buffers, memory, storage)) ?? 0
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

    private func complete(_ buffers: [VirtQueueBuffer], _ memory: GuestMemory, _ storage: any BlockStorage) throws -> UInt32 {
        var writable = buffers.filter { $0.isDeviceWritable && $0.length > 0 }
        guard let last = writable.popLast() else { throw POSIXError(.EINVAL) }
        _ = try memory.checkedOffset(ipa: last.address, count: Int(last.length))
        let statusAddress = last.address + UInt64(last.length - 1)
        if last.length > 1 {
            writable.append(VirtQueueBuffer(address: last.address, length: last.length - 1, isDeviceWritable: true))
        }
        let capacity = writable.reduce(0) { $0 + Int($1.length) }

        var result: UInt8 = 0
        var written: UInt32 = 1
        do {
            var requestBytes = Data()
            for buffer in buffers where !buffer.isDeviceWritable && buffer.length > 0 {
                let length = Int(buffer.length)
                guard length <= memory.size - requestBytes.count else { throw POSIXError(.EINVAL) }
                requestBytes.append(try memory.readBytes(atIPA: buffer.address, count: length))
            }
            guard requestBytes.count >= 16 else { throw POSIXError(.EINVAL) }
            let (type, sector) = requestBytes.withUnsafeBytes { bytes in
                // SAFETY: requestBytes contains the 16-byte header and the loads allow unaligned data.
                (
                    UInt32(littleEndian: bytes.loadUnaligned(as: UInt32.self)),
                    UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
                )
            }
            let payload = requestBytes.dropFirst(16)
            switch type {
            case 0:
                guard payload.isEmpty, capacity <= memory.size, capacity < Int(UInt32.max) else {
                    throw POSIXError(.EINVAL)
                }
                let count = try sectorCount(for: capacity, startingAt: sector, in: storage)
                for buffer in writable {
                    _ = try memory.checkedOffset(ipa: buffer.address, count: Int(buffer.length))
                }
                let data = try storage.readSectors(startSector: sector, count: count)
                guard data.count == capacity else { throw POSIXError(.EIO) }
                var start = data.startIndex
                for buffer in writable {
                    let end = start + Int(buffer.length)
                    try memory.write(data: data[start..<end], atIPA: buffer.address)
                    start = end
                }
                written += UInt32(capacity)
            case 1:
                guard capacity == 0, !storage.isReadOnly else { throw POSIXError(.EINVAL) }
                _ = try sectorCount(for: payload.count, startingAt: sector, in: storage)
                try storage.writeSectors(startSector: sector, data: payload)
            case 4:
                guard payload.isEmpty, capacity == 0 else { throw POSIXError(.EINVAL) }
                try storage.flush()
            default:
                result = 2 // VIRTIO_BLK_S_UNSUPP
            }
        } catch {
            result = 1 // VIRTIO_BLK_S_IOERR
        }
        try memory.write(data: Data([result]), atIPA: statusAddress)
        return written
    }

    private func sectorCount(for length: Int, startingAt sector: UInt64, in storage: any BlockStorage) throws -> Int {
        let count = length / 512
        guard length.isMultiple(of: 512), sector <= storage.sectorCount,
              UInt64(count) <= storage.sectorCount - sector else { throw POSIXError(.EINVAL) }
        return count
    }
}
