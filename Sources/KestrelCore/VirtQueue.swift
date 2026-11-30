import Darwin
import Foundation
import os

public struct VirtQueueBuffer: Sendable {
    public let address: UInt64
    public let length: UInt32
    public let isDeviceWritable: Bool
}

public struct VirtQueueChain: Sendable {
    public let headIndex: UInt16
    public let buffers: [VirtQueueBuffer]
}

public final class VirtQueue: @unchecked Sendable {
    public static let flagNext: UInt16 = 0x1
    public static let flagWrite: UInt16 = 0x2
    public static let flagIndirect: UInt16 = 0x4
    public static let featureIndirectDesc: UInt32 = 1 << 28

    public let queueNumMax: UInt32

    private struct State {
        var queueNum: UInt32 = 0
        var ready = false
        var descAddr: UInt64 = 0
        var driverAddr: UInt64 = 0
        var deviceAddr: UInt64 = 0
        var lastAvailIdx: UInt16 = 0
    }

    private let lock = OSAllocatedUnfairLock()
    private var state = State()

    public init(queueNumMax: UInt32) {
        precondition(queueNumMax > 0 && queueNumMax <= UInt32(UInt16.max))
        self.queueNumMax = queueNumMax
    }

    public var queueNum: UInt32 { lock.withLock { state.queueNum } }
    public var ready: Bool { lock.withLock { state.ready } }

    public func reset() {
        lock.withLock { state = State() }
    }

    public func configure(offset: UInt64, value: UInt32) {
        lock.withLock {
            if offset == 0x044 {
                state.ready = value == 1 && state.queueNum != 0
                return
            }
            guard !state.ready else { return }

            func address(_ old: UInt64) -> UInt64 {
                if offset & 4 == 0 { return (old & 0xffff_ffff_0000_0000) | UInt64(value) }
                return (UInt64(value) << 32) | (old & 0xffff_ffff)
            }

            switch offset {
            case 0x038:
                state.queueNum = value <= queueNumMax && value.nonzeroBitCount == 1 ? value : 0
            case 0x080, 0x084: state.descAddr = address(state.descAddr)
            case 0x090, 0x094: state.driverAddr = address(state.driverAddr)
            case 0x0a0, 0x0a4: state.deviceAddr = address(state.deviceAddr)
            default: break
            }
        }
    }

    public func popAvailableChain(memory: GuestMemory) throws -> VirtQueueChain? {
        try popAvailableChain(memory: memory, allowIndirect: true)
    }

    func popAvailableChain(memory: GuestMemory, allowIndirect: Bool) throws -> VirtQueueChain? {
        try lock.withLockUnchecked {
            guard state.ready, state.queueNum > 0 else { return nil }
            let count = UInt16(state.queueNum)
            _ = try memory.checkedOffset(ipa: state.driverAddr, count: 4 + Int(count) * 2)
            let availIdx = try memory.readUInt16(atIPA: state.driverAddr + 2)
            guard state.lastAvailIdx != availIdx else { return nil }
            guard availIdx &- state.lastAvailIdx <= count else { throw POSIXError(.EINVAL) }
            _ = try memory.checkedOffset(ipa: state.descAddr, count: Int(count) * 16)
            _ = try memory.checkedOffset(ipa: state.deviceAddr, count: 4 + Int(count) * 8)
            OSMemoryBarrier()

            let slot = UInt64(state.lastAvailIdx % count)
            let headIndex = try memory.readUInt16(atIPA: state.driverAddr + 4 + slot * 2)
            var buffers: [VirtQueueBuffer] = []
            try appendBuffers(
                to: &buffers, memory: memory, table: state.descAddr, count: state.queueNum,
                head: headIndex, stepLimit: state.queueNum, allowIndirect: allowIndirect
            )
            state.lastAvailIdx &+= 1
            return VirtQueueChain(headIndex: headIndex, buffers: buffers)
        }
    }

    private func appendBuffers(
        to buffers: inout [VirtQueueBuffer], memory: GuestMemory, table: UInt64, count: UInt32,
        head: UInt16, stepLimit: UInt32, allowIndirect: Bool
    ) throws {
        var index = head
        for _ in 0..<stepLimit {
            guard UInt32(index) < count else { break }
            let entry = table + UInt64(index) * 16
            let address = try memory.readUInt64(atIPA: entry)
            let length = try memory.readUInt32(atIPA: entry + 8)
            let flags = try memory.readUInt16(atIPA: entry + 12)
            guard flags & ~(Self.flagNext | Self.flagWrite | Self.flagIndirect) == 0 else { break }
            if flags & Self.flagIndirect != 0 {
                guard allowIndirect, flags & Self.flagNext == 0, length > 0, length.isMultiple(of: 16)
                else { break }
                _ = try memory.checkedOffset(ipa: address, count: Int(length))
                let subCount = length / 16
                try appendBuffers(
                    to: &buffers, memory: memory, table: address, count: subCount,
                    head: 0, stepLimit: min(subCount, 1024), allowIndirect: false
                )
                return
            }
            buffers.append(VirtQueueBuffer(
                address: address, length: length, isDeviceWritable: flags & Self.flagWrite != 0
            ))
            if flags & Self.flagNext == 0 { return }
            index = try memory.readUInt16(atIPA: entry + 14)
        }
        throw POSIXError(.EINVAL)
    }

    public func pushUsed(headIndex: UInt16, bytesWritten: UInt32, memory: GuestMemory) throws {
        try lock.withLockUnchecked {
            guard state.ready, state.queueNum > 0 else { throw POSIXError(.EINVAL) }
            let count = UInt16(state.queueNum)
            _ = try memory.checkedOffset(ipa: state.deviceAddr, count: 4 + Int(count) * 8)
            let usedIdx = try memory.readUInt16(atIPA: state.deviceAddr + 2)
            let entry = state.deviceAddr + 4 + UInt64(usedIdx % count) * 8
            try memory.writeUInt32(UInt32(headIndex), atIPA: entry)
            try memory.writeUInt32(bytesWritten, atIPA: entry + 4)
            OSMemoryBarrier()
            try memory.writeUInt16(usedIdx &+ 1, atIPA: state.deviceAddr + 2)
        }
    }
}

public final class VirtIOMMIOTransport: Sendable {
    private struct Registers: Sendable {
        var deviceFeaturesSel: UInt32 = 0
        var driverFeaturesSel: UInt32 = 0
        var driverFeatures: [UInt32] = [0, 0]
        var queueSel: UInt32 = 0
        var interruptStatus: UInt32 = 0
        var status: UInt32 = 0
    }

    private let registers = OSAllocatedUnfairLock(initialState: Registers())
    private let queues: [VirtQueue]
    private let features: UInt32
    private let configGeneration: UInt32 = 0

    init(queues: [VirtQueue], features: UInt32) {
        self.queues = queues
        self.features = features
    }

    var driverReady: Bool { registers.withLock { $0.status & 0xcc == 0x0c } }
    var allowIndirect: Bool { registers.withLock { $0.driverFeatures[0] & VirtQueue.featureIndirectDesc != 0 } }

    func signalUsed() { registers.withLock { $0.interruptStatus |= 1 } }

    func signalFailure() {
        registers.withLock {
            $0.status |= 0x40 // DEVICE_NEEDS_RESET
            $0.interruptStatus |= 2
        }
    }

    private func queue(_ selector: UInt32) -> VirtQueue? {
        queues.indices.contains(Int(selector)) ? queues[Int(selector)] : nil
    }

    func read(offset: UInt64) -> UInt64 {
        registers.withLock { state in
            switch offset {
            case 0x010:
                switch state.deviceFeaturesSel {
                case 0: return UInt64(features)
                case 1: return 1 // VIRTIO_F_VERSION_1
                default: return 0
                }
            case 0x034: return UInt64(queue(state.queueSel)?.queueNumMax ?? 0)
            case 0x044: return queue(state.queueSel)?.ready == true ? 1 : 0
            case 0x060: return UInt64(state.interruptStatus)
            case 0x070: return UInt64(state.status)
            case 0x0fc: return UInt64(configGeneration)
            default: return 0
            }
        }
    }

    func write(offset: UInt64, value: UInt32) {
        registers.withLock { state in
            switch offset {
            case 0x014: state.deviceFeaturesSel = value
            case 0x020:
                if state.driverFeaturesSel < 2 { state.driverFeatures[Int(state.driverFeaturesSel)] = value }
            case 0x024: state.driverFeaturesSel = value
            case 0x030: state.queueSel = value
            case 0x064: state.interruptStatus &= ~value
            case 0x070 where value == 0:
                state = Registers()
                for queue in queues { queue.reset() }
            case 0x070:
                state.status = value | (state.status & 0x40)
                if state.driverFeatures[1] != 1 || state.driverFeatures[0] & ~features != 0 {
                    state.status &= ~8 // FEATURES_OK
                }
            default: queue(state.queueSel)?.configure(offset: offset, value: value)
            }
        }
    }
}
