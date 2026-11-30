import Darwin
import Foundation
import os

public final class VirtIORNGDevice: MMIODevice, @unchecked Sendable {
    public static let defaultBaseAddress: UInt64 = 0x0a00_1000
    public static let defaultSize: UInt64 = 0x1000
    public static let defaultIRQIntID: UInt32 = 49
    public let baseAddress = defaultBaseAddress
    public let size = defaultSize

    private let lock = OSAllocatedUnfairLock()
    private let queue = VirtQueue(queueNumMax: 64)
    private var memory: GuestMemory?
    private let transport: VirtIOMMIOTransport
    private var interruptCallback: (@Sendable () -> Void)?

    public init(memory: GuestMemory) {
        transport = VirtIOMMIOTransport(
            queues: [queue],
            features: VirtQueue.featureIndirectDesc
        )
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
            default: return transport.read(offset: offset)
            }
        }
    }

    public func write(offset: UInt64, accessSize: Int, value: UInt64) {
        guard accessSize == 4 else { return }
        let word = UInt32(truncatingIfNeeded: value)
        let callback: (@Sendable () -> Void)? = lock.withLock {
            if offset == 0x050 {
                if word == 0, let memory, processQueue(memory) { return interruptCallback }
            } else {
                transport.write(offset: offset, value: word)
            }
            return nil
        }
        callback?()
    }

    private func processQueue(_ memory: GuestMemory) -> Bool {
        guard transport.driverReady else { return false }
        var completed = false
        do {
            while let chain = try queue.popAvailableChain(memory: memory, allowIndirect: transport.allowIndirect) {
                let length = (try? fillChain(chain.buffers, memory)) ?? 0
                try queue.pushUsed(headIndex: chain.headIndex, bytesWritten: length, memory: memory)
                transport.signalUsed()
                completed = true
            }
        } catch {
            transport.signalFailure()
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
