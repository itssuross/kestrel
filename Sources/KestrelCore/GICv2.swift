import Foundation
import os

public final class GICv2: @unchecked Sendable {
    public static let distributorBaseAddress: UInt64 = 0x0800_0000
    public static let distributorSize: UInt64 = 0x10000
    public static let cpuInterfaceBaseAddress: UInt64 = 0x0801_0000
    public static let cpuInterfaceSize: UInt64 = 0x10000

    public static var currentCPUIndex: Int {
        get { Thread.current.threadDictionary["Kestrel.GICv2.cpu"] as? Int ?? 0 }
        set { Thread.current.threadDictionary["Kestrel.GICv2.cpu"] = newValue }
    }

    private struct Bank {
        var enabled: UInt32 = 0
        var pending: UInt32 = 0
        var active: UInt32 = 0
        var priority = Array(repeating: UInt8(0), count: 32)
    }

    private struct CPU {
        var bank = Bank(enabled: 0xffff)
        var enabled = false
        var mask: UInt8 = 0
        var activeSPI: UInt32 = 0
    }

    private let lock = OSAllocatedUnfairLock()
    private var cpus: [CPU]
    private var shared = Bank()
    private var targets = Array(repeating: UInt8(1), count: 32)
    private var enabled = false
    private var pendingCallback: (@Sendable (Int) -> Void)?
    private var endCallback: (@Sendable (Int, UInt32) -> Void)?

    private let distributorBaseAddress: UInt64
    private let distributorSize: UInt64
    private let cpuInterfaceBaseAddress: UInt64
    private let cpuInterfaceSize: UInt64

    public init(
        cpuCount: Int = 1,
        distributorBaseAddress: UInt64 = GICv2.distributorBaseAddress,
        distributorSize: UInt64 = GICv2.distributorSize,
        cpuInterfaceBaseAddress: UInt64 = GICv2.cpuInterfaceBaseAddress,
        cpuInterfaceSize: UInt64 = GICv2.cpuInterfaceSize
    ) {
        self.distributorBaseAddress = distributorBaseAddress
        self.distributorSize = distributorSize
        self.cpuInterfaceBaseAddress = cpuInterfaceBaseAddress
        self.cpuInterfaceSize = cpuInterfaceSize
        precondition((1...8).contains(cpuCount))
        cpus = Array(repeating: CPU(), count: cpuCount)
    }

    public var onPendingChanged: (@Sendable (Int) -> Void)? {
        get { lock.withLock { pendingCallback } }
        set { lock.withLock { pendingCallback = newValue } }
    }

    public var onEndOfInterrupt: (@Sendable (Int, UInt32) -> Void)? {
        get { lock.withLock { endCallback } }
        set { lock.withLock { endCallback = newValue } }
    }

    private struct Endpoint: MMIODevice {
        let gic: GICv2
        let distributor: Bool
        var baseAddress: UInt64 { distributor ? gic.distributorBaseAddress : gic.cpuInterfaceBaseAddress }
        var size: UInt64 { distributor ? gic.distributorSize : gic.cpuInterfaceSize }

        func read(offset: UInt64, accessSize: Int) -> UInt64 {
            gic.access(distributor, offset, accessSize, nil)
        }

        func write(offset: UInt64, accessSize: Int, value: UInt64) {
            _ = gic.access(distributor, offset, accessSize, UInt32(truncatingIfNeeded: value))
        }
    }

    public var distributorDevice: any MMIODevice { Endpoint(gic: self, distributor: true) }
    public var cpuInterfaceDevice: any MMIODevice { Endpoint(gic: self, distributor: false) }

    public func setPending(intID: UInt32, onCPU cpuIndex: Int) {
        lock.lock()
        guard cpus.indices.contains(cpuIndex), intID < 64 else {
            lock.unlock()
            return
        }
        let mask: UInt8
        if intID < 32 {
            cpus[cpuIndex].bank.pending |= 1 << intID
            mask = 1 << cpuIndex
        } else {
            shared.pending |= 1 << (intID - 32)
            mask = targets[Int(intID - 32)]
        }
        let callback = pendingCallback
        let indices = cpus.indices
        lock.unlock()
        for cpu in indices where mask & (1 << cpu) != 0 { callback?(cpu) }
    }

    public func hasPendingIRQ(onCPU cpuIndex: Int) -> Bool {
        lock.withLock { cpus.indices.contains(cpuIndex) && highest(cpuIndex) != 1023 }
    }

    private func highest(_ cpu: Int) -> UInt32 {
        guard enabled, cpus[cpu].enabled else { return 1023 }
        var best: UInt32 = 1023
        var ceiling = cpus[cpu].mask
        for word in 0..<2 {
            let bank = word == 0 ? cpus[cpu].bank : shared
            var bits = bank.enabled & bank.pending & ~bank.active
            while bits != 0 {
                let bit = bits.trailingZeroBitCount
                bits &= bits - 1
                if word == 1 && targets[bit] & (1 << cpu) == 0 { continue }
                if bank.priority[bit] < ceiling {
                    ceiling = bank.priority[bit]
                    best = UInt32(word * 32 + bit)
                }
            }
        }
        return best
    }

    private func access(_ distributor: Bool, _ offset: UInt64, _ size: Int, _ value: UInt32?) -> UInt64 {
        let cpu = Self.currentCPUIndex
        lock.lock()
        guard cpus.indices.contains(cpu), offset < (distributor ? distributorSize : cpuInterfaceSize), offset <= UInt64(Int.max) else {
            lock.unlock()
            return 0
        }
        let before = cpus.indices.map { highest($0) != 1023 }
        var notify: UInt8 = 0
        var ended: UInt32?
        let result: UInt32
        if distributor {
            result = distributorAccess(cpu, Int(offset), size, value, &notify)
        } else if size == 4 {
            result = interfaceAccess(cpu, Int(offset), value, &ended)
        } else {
            result = 0
        }
        for index in cpus.indices where before[index] != (highest(index) != 1023) {
            notify |= 1 << index
        }
        let pending = pendingCallback
        let end = endCallback
        lock.unlock()
        if let ended { end?(cpu, ended) }
        for index in before.indices where notify & (1 << index) != 0 { pending?(index) }
        return UInt64(result)
    }

    private func interfaceAccess(_ cpu: Int, _ offset: Int, _ value: UInt32?, _ ended: inout UInt32?) -> UInt32 {
        switch offset {
        case 0:
            if let value { cpus[cpu].enabled = value & 1 != 0 }
            return cpus[cpu].enabled ? 1 : 0
        case 4:
            if let value { cpus[cpu].mask = UInt8(truncatingIfNeeded: value) }
            return UInt32(cpus[cpu].mask)
        case 0x0c, 0x18:
            guard value == nil else { return 0 }
            let id = highest(cpu)
            if offset == 0x0c && id < 64 {
                if id < 32 {
                    cpus[cpu].bank.pending &= ~(1 << id)
                    cpus[cpu].bank.active |= 1 << id
                } else {
                    let bit: UInt32 = 1 << (id - 32)
                    shared.pending &= ~bit
                    shared.active |= bit
                    cpus[cpu].activeSPI |= bit
                }
            }
            return id
        case 0x10:
            guard let value else { return 0 }
            let id = value & 0x3ff
            if id < 32 {
                cpus[cpu].bank.active &= ~(1 << id)
            } else if id < 64 {
                let bit: UInt32 = 1 << (id - 32)
                shared.active &= ~(cpus[cpu].activeSPI & bit)
                cpus[cpu].activeSPI &= ~bit
            }
            ended = id
        default: break
        }
        return 0
    }

    private func distributorAccess(
        _ cpu: Int, _ offset: Int, _ size: Int, _ value: UInt32?, _ notify: inout UInt8
    ) -> UInt32 {
        let block = offset & ~63
        if block == 0x400 || block == 0x800 {
            guard [1, 2, 4].contains(size), offset.isMultiple(of: size) else { return 0 }
            var result: UInt32 = 0
            for lane in 0..<size {
                let id = offset - block + lane
                let byte = value.map { UInt8(truncatingIfNeeded: $0 >> (8 * lane)) }
                let current: UInt8
                if block == 0x800 {
                    if id >= 32, let byte { targets[id - 32] = byte }
                    current = id < 32 ? 1 << cpu : targets[id - 32]
                } else if id < 32 {
                    if let byte { cpus[cpu].bank.priority[id] = byte }
                    current = cpus[cpu].bank.priority[id]
                } else {
                    if let byte { shared.priority[id - 32] = byte }
                    current = shared.priority[id - 32]
                }
                result |= UInt32(current) << (8 * lane)
            }
            return result
        }
        guard size == 4, offset.isMultiple(of: 4) else { return 0 }
        switch offset {
        case 0:
            if let value { enabled = value & 1 != 0 }
            return enabled ? 1 : 0
        case 4: return UInt32((cpus.count - 1) << 5) | 1
        case 8: return 0x0200_043b
        case 0x100, 0x104, 0x180, 0x184, 0x200, 0x204, 0x280, 0x284:
            let local = offset & 4 == 0
            let field: WritableKeyPath<Bank, UInt32> = offset < 0x200 ? \.enabled : \.pending
            var bits = (local ? cpus[cpu].bank : shared)[keyPath: field]
            if let value {
                bits = offset & 0x80 == 0 ? bits | value : bits & ~value
                if local { cpus[cpu].bank[keyPath: field] = bits }
                else { shared[keyPath: field] = bits }
            }
            return bits
        case 0xf00:
            guard let value else { return 0 }
            switch (value >> 24) & 3 {
            case 0: notify = UInt8(truncatingIfNeeded: value >> 16)
            case 1: notify = ~(1 << cpu)
            case 2: notify = 1 << cpu
            default: return 0
            }
            for index in cpus.indices where notify & (1 << index) != 0 {
                cpus[index].bank.pending |= 1 << (value & 15)
            }
        default: break
        }
        return 0
    }
}
