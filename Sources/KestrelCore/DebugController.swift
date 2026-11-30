import Foundation

public final class DebugController: @unchecked Sendable {
    public enum RunMode: Sendable {
        case running
        case stepping
        case paused
    }

    public enum StopReason: Equatable, Sendable {
        case paused
        case breakpoint(cpuIndex: Int, pc: UInt64)
        case step(cpuIndex: Int, pc: UInt64)
        case interrupt
        case exited(Int)
    }

    private struct CPURegisters {
        let read: (Range<Int>) -> [UInt64]?
        let write: (Int, [UInt64]) -> Bool
    }

    private final class RegisterRequest {
        let operation: (CPURegisters) -> [UInt64]?
        var result: [UInt64]?

        init(_ operation: @escaping (CPURegisters) -> [UInt64]?) {
            self.operation = operation
        }
    }

    private static let breakInstruction: UInt32 = 0xD420_0000

    private var memory: GuestMemory?
    private let callbackLock = NSLock()
    private let condition = NSCondition()
    private var mode: RunMode
    private var reason: StopReason = .paused
    private var selectedCPU = 0
    private var stoppedCPU = 0
    private var steppingCPU = 0
    private var breakpoints: [UInt64: UInt32] = [:]
    private var registers: [Int: CPURegisters] = [:]
    private var parkedCPUs: Set<Int> = []
    private var requests: [Int: RegisterRequest] = [:]
    private var wakeVCPUs: (@Sendable () -> Void)?
    private var shutdownVM: (@Sendable () -> Void)?

    public init(memory: GuestMemory, freezeOnStart: Bool) {
        self.memory = memory
        mode = freezeOnStart ? .paused : .running
    }

    public var runMode: RunMode { condition.withLock { mode } }
    public var stopReason: StopReason { condition.withLock { reason } }
    public var activeCPUIndex: Int { condition.withLock { selectedCPU } }

    func selectCPU(_ cpuIndex: Int) {
        condition.withLock { selectedCPU = cpuIndex }
    }

    func setVMCallbacks(wake: @escaping @Sendable () -> Void, shutdown: @escaping @Sendable () -> Void) {
        callbackLock.withLock {
            wakeVCPUs = wake
            shutdownVM = shutdown
        }
    }

    func requestVMShutdown() {
        if let shutdown = callbackLock.withLock({ shutdownVM }) {
            shutdown()
        } else {
            notifyVMExited(statusCode: 0)
        }
    }

    public func insertSoftwareBreakpoint(atIPA ipa: UInt64) -> Bool {
        condition.withLock {
            guard let memory, ipa.isMultiple(of: 4) else { return false }
            if breakpoints[ipa] != nil { return true }
            do {
                let original = try memory.readUInt32(atIPA: ipa)
                try memory.writeUInt32(Self.breakInstruction, atIPA: ipa)
                breakpoints[ipa] = original
                return true
            } catch {
                return false
            }
        }
    }

    public func removeSoftwareBreakpoint(atIPA ipa: UInt64) -> Bool {
        condition.withLock {
            guard let memory, let original = breakpoints[ipa],
                  (try? memory.writeUInt32(original, atIPA: ipa)) != nil else {
                return false
            }
            breakpoints.removeValue(forKey: ipa)
            return true
        }
    }

    public func hasSoftwareBreakpoint(atIPA ipa: UInt64) -> Bool {
        condition.withLock { breakpoints[ipa] != nil }
    }

    func registerVCPU(
        cpuIndex: Int, read: @escaping (Range<Int>) -> [UInt64]?, write: @escaping (Int, [UInt64]) -> Bool
    ) {
        condition.withLock {
            registers[cpuIndex] = CPURegisters(read: read, write: write)
            condition.broadcast()
        }
    }

    func unregisterVCPU(cpuIndex: Int) {
        condition.withLock {
            registers.removeValue(forKey: cpuIndex)
            requests.removeValue(forKey: cpuIndex)
            condition.broadcast()
        }
    }

    public func onVCPUTrap(cpuIndex: Int, pc: UInt64, isStep: Bool, isBreakpoint: Bool) {
        condition.withLock {
            if case .exited = reason { return }
            if mode != .paused {
                if isBreakpoint {
                    reason = .breakpoint(cpuIndex: cpuIndex, pc: pc)
                } else if isStep {
                    reason = .step(cpuIndex: cpuIndex, pc: pc)
                } else {
                    reason = .paused
                }
                mode = .paused
                selectedCPU = cpuIndex
                stoppedCPU = cpuIndex
                callbackLock.withLock { wakeVCPUs }?()
            }
            parkIfNeeded(cpuIndex: cpuIndex)
        }
    }

    public func waitIfPaused(cpuIndex: Int, pc: UInt64) -> Bool {
        condition.withLock {
            parkIfNeeded(cpuIndex: cpuIndex)
            return mode == .stepping && steppingCPU == cpuIndex
        }
    }

    private func parkIfNeeded(cpuIndex: Int) {
        guard mode == .paused || (mode == .stepping && steppingCPU != cpuIndex) else { return }
        parkedCPUs.insert(cpuIndex)
        condition.broadcast()
        defer {
            parkedCPUs.remove(cpuIndex)
            condition.broadcast()
        }
        while mode == .paused || (mode == .stepping && steppingCPU != cpuIndex) {
            if mode == .paused, let request = requests.removeValue(forKey: cpuIndex),
               let callbacks = registers[cpuIndex] {
                request.result = request.operation(callbacks)
                condition.broadcast()
            } else {
                condition.wait()
            }
        }
    }

    func stopEvent() -> (reason: StopReason, cpuIndex: Int)? {
        condition.withLock {
            if case .exited = reason { return (reason, stoppedCPU) }
            guard mode == .paused, registers.keys.allSatisfy(parkedCPUs.contains) else { return nil }
            return (reason, stoppedCPU)
        }
    }

    public func resumeContinue() {
        condition.withLock {
            if case .exited = reason { return }
            resumeLocked(.running)
        }
    }

    @discardableResult
    public func resumeStep(cpuIndex: Int) -> Bool {
        condition.withLock {
            guard mode == .paused, registers[cpuIndex] != nil else { return false }
            selectedCPU = cpuIndex
            steppingCPU = cpuIndex
            resumeLocked(.stepping)
            return true
        }
    }

    public func requestInterrupt() {
        condition.withLock {
            if case .exited = reason { return }
            guard mode != .paused else { return }
            reason = .interrupt
            stoppedCPU = mode == .stepping ? steppingCPU : selectedCPU
            if registers[stoppedCPU] == nil {
                stoppedCPU = registers.keys.min() ?? 0
            }
            selectedCPU = stoppedCPU
            mode = .paused
            callbackLock.withLock { wakeVCPUs }?()
            condition.broadcast()
        }
    }

    public func notifyVMExited(statusCode: Int) {
        condition.withLock {
            reason = .exited(statusCode)
            restoreBreakpoints()
            resumeLocked(.running)
        }
    }

    public func detachAndResume() {
        condition.withLock {
            restoreBreakpoints()
            resumeLocked(.running)
        }
    }

    func releaseMemory() {
        condition.withLock {
            restoreBreakpoints()
            memory = nil
        }
    }

    private func restoreBreakpoints() {
        for (ipa, original) in breakpoints {
            try? memory?.writeUInt32(original, atIPA: ipa)
        }
        breakpoints.removeAll()
    }

    private func resumeLocked(_ nextMode: RunMode) {
        mode = nextMode
        requests.removeAll()
        condition.broadcast()
    }

    public func onReadRegisters(cpuIndex: Int, range: Range<Int>) -> [UInt64]? {
        guard range.lowerBound >= 0, range.upperBound <= 34 else { return nil }
        return inspectRegisters(cpuIndex: cpuIndex) { $0.read(range) }
    }

    public func onWriteRegisters(cpuIndex: Int, start: Int, values: [UInt64]) -> Bool {
        guard (0...34).contains(start), values.count <= 34 - start else { return false }
        return inspectRegisters(cpuIndex: cpuIndex) { $0.write(start, values) ? [] : nil } != nil
    }

    private func inspectRegisters(
        cpuIndex: Int, operation: @escaping (CPURegisters) -> [UInt64]?
    ) -> [UInt64]? {
        condition.withLock {
            while mode == .paused, requests[cpuIndex] != nil {
                condition.wait()
            }
            guard mode == .paused, registers[cpuIndex] != nil else { return nil }
            let request = RegisterRequest(operation)
            requests[cpuIndex] = request
            condition.broadcast()
            while requests[cpuIndex] === request {
                condition.wait()
            }
            return request.result
        }
    }

    public func onReadMemory(atIPA ipa: UInt64, count: Int) -> Data? {
        condition.withLock {
            guard let memory, mode == .paused, registers.keys.allSatisfy(parkedCPUs.contains) else { return nil }
            return try? memory.readBytes(atIPA: ipa, count: count)
        }
    }

    public func onWriteMemory(atIPA ipa: UInt64, data: Data) -> Bool {
        condition.withLock {
            guard let memory, mode == .paused, registers.keys.allSatisfy(parkedCPUs.contains),
                  (try? memory.checkedOffset(ipa: ipa, count: data.count)) != nil else { return false }
            var bytes = data
            for (address, original) in breakpoints {
                let start = max(ipa, address)
                let end = min(ipa + UInt64(bytes.count), address + 4)
                guard start < end else { continue }
                var updated = original
                for byteIPA in start..<end {
                    let index = bytes.index(bytes.startIndex, offsetBy: Int(byteIPA - ipa))
                    let shift = Int(byteIPA - address) * 8
                    updated = (updated & ~(0xFF << shift)) | (UInt32(bytes[index]) << shift)
                    bytes[index] = UInt8(truncatingIfNeeded: Self.breakInstruction >> shift)
                }
                breakpoints[address] = updated
            }
            return (try? memory.write(data: bytes, atIPA: ipa)) != nil
        }
    }
}
