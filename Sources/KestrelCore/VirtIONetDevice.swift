import Foundation

public final class VirtIONetDevice: MMIODevice, @unchecked Sendable {
    public static let defaultBaseAddress: UInt64 = 0x0a00_9000
    public static let defaultSize: UInt64 = 0x1000
    public static let defaultIRQIntID: UInt32 = 57
    public static let headerLength = 12
    public let baseAddress = defaultBaseAddress
    public let size = defaultSize

    private static let maxFrameLength = Int(UInt16.max)
    private static let maxPendingFrames = 256

    private struct Registers {
        var deviceFeaturesSel: UInt32 = 0
        var driverFeaturesSel: UInt32 = 0
        var driverFeatures: [UInt32] = [0, 0]
        var queueSel: UInt32 = 0
        var interruptStatus: UInt32 = 0
        var status: UInt32 = 0
    }

    private let lock = NSLock()
    private let rxQueue = VirtQueue(queueNumMax: 256)
    private let txQueue = VirtQueue(queueNumMax: 256)
    private let backend: (any NetworkBackend)?
    private let configSpace: [UInt8]
    private var memory: GuestMemory?
    private var registers = Registers()
    private var interruptCallback: (@Sendable () -> Void)?
    private var pendingFrames: [[UInt8]] = []

    public init(memory: GuestMemory, backend: (any NetworkBackend)? = nil) {
        self.memory = memory
        self.backend = backend
        configSpace = (backend?.macAddress ?? .defaultGuest).array + [1, 0] // VIRTIO_NET_S_LINK_UP
    }

    public var onInterrupt: (@Sendable () -> Void)? {
        get { lock.withLock { interruptCallback } }
        set { lock.withLock { interruptCallback = newValue } }
    }

    func detachMemory() {
        lock.withLock {
            memory = nil
            pendingFrames.removeAll()
        }
    }

    private var selectedQueue: VirtQueue? {
        switch registers.queueSel {
        case 0: rxQueue
        case 1: txQueue
        default: nil
        }
    }

    private var driverReady: Bool { registers.status & 0xcc == 0x0c }
    private var allowIndirect: Bool { registers.driverFeatures[0] & VirtQueue.featureIndirectDesc != 0 }

    private func features(_ selector: UInt32) -> UInt32 {
        switch selector {
        case 0: (1 << 5) | (1 << 16) | VirtQueue.featureIndirectDesc // MAC, STATUS, INDIRECT_DESC
        case 1: 1 // VERSION_1
        default: 0
        }
    }

    public func read(offset: UInt64, accessSize: Int) -> UInt64 {
        if (0x100..<0x108).contains(offset) {
            let start = Int(offset - 0x100)
            guard [1, 2, 4, 8].contains(accessSize), start + accessSize <= configSpace.count else { return 0 }
            var value: UInt64 = 0
            for index in 0..<accessSize {
                value |= UInt64(configSpace[start + index]) << (8 * index)
            }
            return value
        }
        guard accessSize == 4 else { return 0 }
        return lock.withLock {
            switch offset {
            case 0x000: return 0x7472_6976
            case 0x004: return 2
            case 0x008: return backend == nil ? 0 : 1
            case 0x00c: return 0x4b53_544c
            case 0x010: return UInt64(features(registers.deviceFeaturesSel))
            case 0x034: return UInt64(selectedQueue?.queueNumMax ?? 0)
            case 0x044: return selectedQueue?.ready == true ? 1 : 0
            case 0x060: return UInt64(registers.interruptStatus)
            case 0x070: return UInt64(registers.status)
            default: return 0
            }
        }
    }

    public func write(offset: UInt64, accessSize: Int, value: UInt64) {
        guard accessSize == 4, let backend else { return }
        let word = UInt32(truncatingIfNeeded: value)
        if offset == 0x050, word == 1 {
            var batch: (frames: [[UInt8]], callback: (@Sendable () -> Void)?, mayHaveMore: Bool)
            repeat {
                batch = lock.withLock { processTX() }
                for frame in batch.frames { try? backend.sendFrame(frame) }
                batch.callback?()
            } while batch.mayHaveMore
            return
        }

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
                if word == 0 { return drainRX() }
            case 0x064: registers.interruptStatus &= ~word
            case 0x070:
                if word == 0 {
                    registers = Registers()
                    rxQueue.reset()
                    txQueue.reset()
                    pendingFrames.removeAll()
                } else {
                    registers.status = word | (registers.status & 0x40) // DEVICE_NEEDS_RESET
                    if registers.driverFeatures[1] != 1 || registers.driverFeatures[0] & ~features(0) != 0 {
                        registers.status &= ~8 // FEATURES_OK
                    }
                    return drainRX()
                }
            default: selectedQueue?.configure(offset: offset, value: word)
            }
            return nil
        }
        callback?()
    }

    public func deliverIncomingFrame(_ frame: [UInt8]) {
        guard backend != nil, frame.count <= Self.maxFrameLength else { return }
        let callback: (@Sendable () -> Void)? = lock.withLock {
            guard memory != nil else { return nil }
            if pendingFrames.count < Self.maxPendingFrames { pendingFrames.append(frame) }
            return drainRX()
        }
        callback?()
    }

    private func drainRX() -> (@Sendable () -> Void)? {
        guard driverReady, let memory else { return nil }
        var completed = false
        do {
            while !pendingFrames.isEmpty,
                  let chain = try rxQueue.popAvailableChain(memory: memory, allowIndirect: allowIndirect) {
                let frame = pendingFrames.removeFirst()
                let length = (try? writeFrame(frame, to: chain.buffers, memory: memory)) ?? 0
                try rxQueue.pushUsed(headIndex: chain.headIndex, bytesWritten: length, memory: memory)
                registers.interruptStatus |= 1
                completed = true
            }
        } catch {
            return queueFailed()
        }
        return completed ? interruptCallback : nil
    }

    private func processTX() -> (frames: [[UInt8]], callback: (@Sendable () -> Void)?, mayHaveMore: Bool) {
        let limit = txQueue.queueNum
        guard driverReady, limit > 0, let memory else { return ([], nil, false) }
        var frames: [[UInt8]] = []
        var completed: UInt32 = 0
        do {
            while completed < limit,
                  let chain = try txQueue.popAvailableChain(memory: memory, allowIndirect: allowIndirect) {
                let frame = try? readFrame(from: chain.buffers, memory: memory)
                try txQueue.pushUsed(headIndex: chain.headIndex, bytesWritten: 0, memory: memory)
                if let frame { frames.append(frame) }
                registers.interruptStatus |= 1
                completed += 1
            }
        } catch {
            return (frames, queueFailed(), false)
        }
        return (frames, completed > 0 ? interruptCallback : nil, completed == limit)
    }

    private func queueFailed() -> (@Sendable () -> Void)? {
        registers.status |= 0x40 // DEVICE_NEEDS_RESET
        registers.interruptStatus |= 2 // Configuration change
        return interruptCallback
    }

    private func readFrame(from buffers: [VirtQueueBuffer], memory: GuestMemory) throws -> [UInt8]? {
        var bytes: [UInt8] = []
        for buffer in buffers where !buffer.isDeviceWritable && buffer.length > 0 {
            let length = Int(buffer.length)
            guard length <= Self.headerLength + Self.maxFrameLength - bytes.count else { return nil }
            bytes.append(contentsOf: try memory.readBytes(atIPA: buffer.address, count: length))
        }
        guard bytes.count >= Self.headerLength else { return nil }
        return Array(bytes.dropFirst(Self.headerLength))
    }

    private func writeFrame(_ frame: [UInt8], to buffers: [VirtQueueBuffer], memory: GuestMemory) throws -> UInt32 {
        var packet = Data(count: Self.headerLength)
        packet[10] = 1 // num_buffers, little endian
        packet.append(contentsOf: frame)
        var written = 0
        for buffer in buffers where buffer.isDeviceWritable && buffer.length > 0 {
            let length = min(Int(buffer.length), packet.count - written)
            try memory.write(data: packet[written..<(written + length)], atIPA: buffer.address)
            written += length
            if written == packet.count { break }
        }
        return UInt32(written)
    }
}
