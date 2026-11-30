import Darwin
import Foundation

public final class GDBStubServer: @unchecked Sendable {
    public let boundPort: UInt16
    private let listener: Listener
    private let thread: Thread

    public init(port: UInt16, cpuCount: Int, controller: DebugController) throws {
        let listener = try Listener(port: port, cpuCount: cpuCount, controller: controller)
        self.listener = listener
        boundPort = listener.boundPort
        thread = Thread { listener.run() }
        thread.name = "Kestrel GDB stub"
        thread.start()
    }

    deinit { stop() }

    public func stop() {
        listener.stop()
        while !thread.isFinished { Thread.sleep(forTimeInterval: 0.001) }
    }
}

private final class Listener: @unchecked Sendable {
    let boundPort: UInt16
    private let cpuCount: Int
    private let controller: DebugController
    private let lock = NSLock()
    private var socket: Int32
    private var client: Int32 = -1
    private var stopping = false
    private var awaitingStopReply = false

    init(port: UInt16, cpuCount: Int, controller: DebugController) throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw socketError() }
        do {
            var enabled: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                throw socketError()
            }

            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            // SAFETY: sockaddr_in is a sockaddr of family AF_INET and length describes its full storage.
            try withUnsafeMutablePointer(to: &address) { pointer in
                try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    guard bind(fd, $0, length) == 0, listen(fd, 1) == 0,
                          getsockname(fd, $0, &length) == 0 else { throw socketError() }
                }
            }
            boundPort = UInt16(bigEndian: address.sin_port)
        } catch {
            Darwin.close(fd)
            throw error
        }
        socket = fd
        self.cpuCount = cpuCount
        self.controller = controller
    }

    func run() {
        let fd = lock.withLock { socket }
        defer {
            lock.withLock {
                Darwin.close(fd)
                socket = -1
            }
        }
        while !lock.withLock({ stopping }) {
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, 100)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0, descriptor.revents & Int16(POLLIN) != 0 else { return }
            let connection = accept(fd, nil, nil)
            if connection < 0 && (errno == EINTR || errno == ECONNABORTED) { continue }
            guard connection >= 0 else { return }
            let accepted = lock.withLock {
                guard !stopping else { return false }
                client = connection
                return true
            }
            if accepted {
                Session(socket: connection, cpuCount: cpuCount, controller: controller) { [self] awaiting in
                    lock.withLock { awaitingStopReply = awaiting }
                }.run()
                controller.detachAndResume()
            }
            lock.withLock {
                Darwin.close(connection)
                client = -1
                awaitingStopReply = false
            }
        }
    }

    func stop() {
        let targetExited: Bool
        if case .exited = controller.stopReason {
            targetExited = true
        } else {
            targetExited = false
        }
        lock.withLock {
            stopping = true
            if socket >= 0 { shutdown(socket, SHUT_RDWR) }
            if client >= 0, !(awaitingStopReply && targetExited) { shutdown(client, SHUT_RDWR) }
        }
        controller.detachAndResume()
    }
}

private final class Session {
    private static let packetSize = 0x4096
    private static let registerCount = 34
    private static let targetXML: [UInt8] = {
        var xml = """
        <?xml version="1.0"?>
        <!DOCTYPE target SYSTEM "gdb-target.dtd">
        <target version="1.0"><architecture>aarch64</architecture><feature name="org.gnu.gdb.aarch64.core">
        """
        for index in 0..<31 {
            xml += "<reg name=\"x\(index)\" bitsize=\"64\" type=\"uint64\"/>"
        }
        xml += """
        <reg name="sp" bitsize="64" type="data_ptr"/>
        <reg name="pc" bitsize="64" type="code_ptr"/>
        <reg name="cpsr" bitsize="32" type="uint32"/>
        </feature></target>
        """
        return Array(xml.utf8)
    }()

    private let socket: Int32
    private let cpuCount: Int
    private let controller: DebugController
    private let onAwaitingStop: (Bool) -> Void
    private var awaitingStop = false
    private var acknowledge = true
    private var lastFrame: [UInt8]?
    private var parser = PacketParser(limit: Session.packetSize)

    init(socket: Int32, cpuCount: Int, controller: DebugController, onAwaitingStop: @escaping (Bool) -> Void) {
        self.socket = socket
        self.cpuCount = cpuCount
        self.controller = controller
        self.onAwaitingStop = onAwaitingStop
    }

    func run() {
        var enabled: Int32 = 1
        let optionSize = socklen_t(MemoryLayout<Int32>.size)
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        guard setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &enabled, optionSize) == 0,
              setsockopt(socket, IPPROTO_TCP, TCP_NODELAY, &enabled, optionSize) == 0,
              setsockopt(socket, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
            return
        }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            if awaitingStop, let stop = controller.stopEvent() {
                guard reply(stopReply(stop.reason, cpuIndex: stop.cpuIndex)) else { return }
                setAwaitingStop(false)
                if case .exited = stop.reason { return }
            }

            var descriptor = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, awaitingStop ? 20 : -1)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0, descriptor.revents & Int16(POLLIN) != 0 else { return }
            // SAFETY: recv writes at most the capacity of this mutable byte buffer.
            let count = buffer.withUnsafeMutableBytes { recv(socket, $0.baseAddress, $0.count, 0) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return }
            for byte in buffer.prefix(count) {
                if let event = parser.consume(byte), !handle(event) { return }
            }
        }
    }

    private func handle(_ event: PacketParser.Event) -> Bool {
        switch event {
        case .ack:
            lastFrame = nil
        case .nak:
            if acknowledge, let lastFrame { return sendBytes(lastFrame) }
        case .invalid:
            if acknowledge { return sendBytes([0x2D]) }
        case .interrupt:
            setAwaitingStop(true)
            controller.requestInterrupt()
        case let .packet(packet):
            guard !acknowledge || sendBytes([0x2B]) else { return false }
            return handlePacket(packet)
        }
        return true
    }

    private func handlePacket(_ packet: String) -> Bool {
        switch packet {
        case "?":
            if let stop = controller.stopEvent() {
                return reply(stopReply(stop.reason, cpuIndex: stop.cpuIndex))
            }
            setAwaitingStop(true)
            controller.requestInterrupt()
            return true
        case "QStartNoAckMode":
            guard reply("OK") else { return false }
            acknowledge = false
            lastFrame = nil
            return true
        case "qAttached": return reply("1")
        case "qC": return reply("QC" + threadID(controller.activeCPUIndex))
        case "qfThreadInfo":
            return reply("m" + (0..<cpuCount).map { threadID($0) }.joined(separator: ","))
        case "qsThreadInfo": return reply("l")
        case "vCont?": return reply("vCont;c;C;s;S")
        case "D":
            _ = reply("OK")
            return false
        case "k":
            controller.requestVMShutdown()
            return false
        default: break
        }

        if packet == "qSupported" || packet.hasPrefix("qSupported:") {
            return reply("PacketSize=4096;swbreak+;qXfer:features:read+;QStartNoAckMode+;vContSupported+")
        }
        let xmlPrefix = "qXfer:features:read:target.xml:"
        if packet.hasPrefix(xmlPrefix) {
            return reply(xmlChunk(packet.dropFirst(xmlPrefix.count)))
        }
        if packet.hasPrefix("vCont;") {
            return handleVCont(packet.dropFirst(6))
        }
        let arguments = packet.dropFirst()
        let cpu = controller.activeCPUIndex
        switch packet.first {
        case "H":
            guard let kind = arguments.first, kind == "g" || kind == "c",
                  let selected = cpuIndex(arguments.dropFirst()) else { return reply("E01") }
            controller.selectCPU(selected)
            return reply("OK")
        case "T":
            return reply(cpuIndex(arguments) == nil ? "E01" : "OK")
        case "g" where arguments.isEmpty:
            return reply(readRegisters(cpu: cpu, range: 0..<Self.registerCount))
        case "G":
            return reply(writeRegisters(cpu: cpu, range: 0..<Self.registerCount, hex: arguments))
        case "p":
            guard let index = registerIndex(arguments) else { return reply("E01") }
            return reply(readRegisters(cpu: cpu, range: index..<(index + 1)))
        case "P":
            let fields = arguments.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard fields.count == 2, let index = registerIndex(fields[0]) else { return reply("E01") }
            return reply(writeRegisters(cpu: cpu, range: index..<(index + 1), hex: fields[1]))
        case "m", "M":
            return reply(memoryReply(arguments, writing: packet.first == "M"))
        case "Z", "z":
            return reply(breakpointReply(arguments, inserting: packet.first == "Z"))
        case "c", "s":
            if !arguments.isEmpty {
                guard let address = UInt64(arguments, radix: 16),
                      controller.onWriteRegisters(cpuIndex: cpu, start: 32, values: [address]) else {
                    return reply("E01")
                }
            }
            return resume(stepping: packet.first == "s" ? cpu : nil)
        default: return reply("")
        }
    }

    private func handleVCont(_ arguments: Substring) -> Bool {
        var steppingCPU: Int?
        for action in arguments.split(separator: ";", omittingEmptySubsequences: false) {
            let fields = action.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard let kind = fields[0].first else { return reply("E01") }
            let selected = fields.count == 2 ? cpuIndex(fields[1]) : controller.activeCPUIndex
            guard let selected else { return reply("E01") }
            switch kind {
            case "s", "S":
                guard steppingCPU == nil else { return reply("E01") }
                steppingCPU = selected
            case "c", "C": break
            default: return reply("E01")
            }
        }
        return resume(stepping: steppingCPU)
    }

    private func resume(stepping cpu: Int?) -> Bool {
        setAwaitingStop(true)
        if let cpu {
            guard controller.resumeStep(cpuIndex: cpu) else {
                setAwaitingStop(false)
                return reply("E01")
            }
        } else {
            controller.resumeContinue()
        }
        return true
    }

    private func setAwaitingStop(_ awaiting: Bool) {
        awaitingStop = awaiting
        onAwaitingStop(awaiting)
    }

    private func stopReply(_ reason: DebugController.StopReason, cpuIndex: Int) -> String {
        let thread = "thread:" + threadID(cpuIndex).leftPadded(to: 2) + ";"
        switch reason {
        case .paused, .breakpoint: return "T05swbreak:;" + thread
        case .step: return "T05" + thread
        case .interrupt: return "T02" + thread
        case let .exited(status): return "W" + String(UInt8(truncatingIfNeeded: status), radix: 16).leftPadded(to: 2)
        }
    }

    private func threadID(_ index: Int) -> String {
        String(index + 1, radix: 16)
    }

    private func cpuIndex(_ id: Substring) -> Int? {
        if id == "-1" { return 0 }
        guard let thread = Int(id, radix: 16), (0...cpuCount).contains(thread) else { return nil }
        return max(0, thread - 1)
    }

    private func xmlChunk(_ arguments: Substring) -> String {
        let fields = arguments.split(separator: ",", omittingEmptySubsequences: false)
        guard fields.count == 2, let offset = Int(fields[0], radix: 16), offset >= 0,
              let requested = Int(fields[1], radix: 16), requested > 0 else { return "E01" }
        let xml = Self.targetXML
        guard offset < xml.count else { return "l" }
        let end = offset + min(requested, Self.packetSize - 1, xml.count - offset)
        let prefix = end == xml.count ? "l" : "m"
        return prefix + String(decoding: xml[offset..<end], as: UTF8.self)
    }

    private func registerIndex(_ field: Substring) -> Int? {
        guard let index = Int(field, radix: 16), (0..<Self.registerCount).contains(index) else { return nil }
        return index
    }

    private func registerByteCount(_ index: Int) -> Int { index == 33 ? 4 : 8 }

    private func readRegisters(cpu: Int, range: Range<Int>) -> String {
        guard let values = controller.onReadRegisters(cpuIndex: cpu, range: range) else { return "E01" }
        var bytes: [UInt8] = []
        for (index, value) in zip(range, values) {
            for byte in 0..<registerByteCount(index) {
                bytes.append(UInt8(truncatingIfNeeded: value >> (8 * byte)))
            }
        }
        return Hex.encode(bytes)
    }

    private func writeRegisters(cpu: Int, range: Range<Int>, hex: Substring) -> String {
        let expectedLength = range.reduce(0) { $0 + registerByteCount($1) }
        guard hex.utf8.count == expectedLength * 2, let bytes = Hex.decode(hex) else { return "E01" }
        var offset = 0
        let values = range.map { index in
            var value: UInt64 = 0
            for byte in 0..<registerByteCount(index) {
                value |= UInt64(bytes[offset]) << (8 * byte)
                offset += 1
            }
            return value
        }
        return controller.onWriteRegisters(cpuIndex: cpu, start: range.lowerBound, values: values) ? "OK" : "E01"
    }

    private func memoryReply(_ arguments: Substring, writing: Bool) -> String {
        let fields = arguments.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard fields.count == (writing ? 2 : 1) else { return "E14" }
        let range = fields[0].split(separator: ",", omittingEmptySubsequences: false)
        guard range.count == 2, let address = UInt64(range[0], radix: 16),
              let length = Int(range[1], radix: 16), (0...Self.packetSize / 2).contains(length) else {
            return "E14"
        }
        if writing {
            guard fields[1].utf8.count == length * 2, let bytes = Hex.decode(fields[1]) else { return "E14" }
            return controller.onWriteMemory(atIPA: address, data: Data(bytes)) ? "OK" : "E14"
        }
        guard let data = controller.onReadMemory(atIPA: address, count: length) else { return "E14" }
        return Hex.encode(data)
    }

    private func breakpointReply(_ arguments: Substring, inserting: Bool) -> String {
        let fields = arguments.split(separator: ",", omittingEmptySubsequences: false)
        guard fields.first == "0" else { return "" }
        guard fields.count == 3, let address = UInt64(fields[1], radix: 16),
              Int(fields[2], radix: 16) == 4 else { return "E01" }
        let success = inserting ? controller.insertSoftwareBreakpoint(atIPA: address)
            : controller.removeSoftwareBreakpoint(atIPA: address)
        return success ? "OK" : "E01"
    }

    private func reply(_ payload: String) -> Bool {
        var frame: [UInt8] = [0x24]
        for byte in payload.utf8 {
            switch byte {
            case 0x23, 0x24, 0x2A, 0x7D: frame.append(contentsOf: [0x7D, byte ^ 0x20])
            default: frame.append(byte)
            }
        }
        let checksum = frame.dropFirst().reduce(0, &+)
        frame.append(0x23)
        frame.append(contentsOf: Hex.encode([checksum]).utf8)
        if acknowledge { lastFrame = frame }
        return sendBytes(frame)
    }

    private func sendBytes(_ bytes: [UInt8]) -> Bool {
        // SAFETY: The byte array keeps the entire unsent range live for each send call.
        bytes.withUnsafeBytes { buffer in
            var sent = 0
            while sent < buffer.count {
                let count = send(socket, buffer.baseAddress?.advanced(by: sent), buffer.count - sent, 0)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return false }
                sent += count
            }
            return true
        }
    }
}

private struct PacketParser {
    enum Event {
        case ack, nak, interrupt, invalid, packet(String)
    }

    private enum State {
        case idle, payload, checksumHigh, checksumLow(UInt8)
    }

    let limit: Int
    private var state: State = .idle
    private var payload: [UInt8] = []

    init(limit: Int) { self.limit = limit }

    mutating func consume(_ byte: UInt8) -> Event? {
        if byte == 0x24 {
            payload.removeAll(keepingCapacity: true)
            state = .payload
            return nil
        }
        switch state {
        case .idle:
            switch byte {
            case 0x2B: return .ack
            case 0x2D: return .nak
            case 0x03: return .interrupt
            default: return nil
            }
        case .payload:
            if byte == 0x23 {
                state = .checksumHigh
            } else if payload.count < limit {
                payload.append(byte)
            } else {
                state = .idle
                return .invalid
            }
        case .checksumHigh:
            guard let digit = Hex.nibble(byte) else {
                state = .idle
                return .invalid
            }
            state = .checksumLow(digit)
        case let .checksumLow(high):
            state = .idle
            guard let low = Hex.nibble(byte), payload.reduce(0, &+) == (high << 4) | low else {
                return .invalid
            }
            var decoded: [UInt8] = []
            var escaped = false
            for value in payload {
                if escaped {
                    decoded.append(value ^ 0x20)
                    escaped = false
                } else if value == 0x7D {
                    escaped = true
                } else {
                    decoded.append(value)
                }
            }
            guard !escaped else { return .invalid }
            return .packet(String(decoding: decoded, as: UTF8.self))
        }
        return nil
    }
}

private enum Hex {
    private static let digits = Array("0123456789abcdef".utf8)

    static func encode(_ bytes: some Sequence<UInt8>) -> String {
        var encoded: [UInt8] = []
        for byte in bytes {
            encoded.append(digits[Int(byte >> 4)])
            encoded.append(digits[Int(byte & 0xF)])
        }
        return String(decoding: encoded, as: UTF8.self)
    }

    static func decode(_ hex: Substring) -> [UInt8]? {
        var iterator = hex.utf8.makeIterator()
        var bytes: [UInt8] = []
        while let first = iterator.next() {
            guard let second = iterator.next(), let high = nibble(first), let low = nibble(second) else {
                return nil
            }
            bytes.append((high << 4) | low)
        }
        return bytes
    }

    static func nibble(_ digit: UInt8) -> UInt8? {
        switch digit {
        case 0x30...0x39: return digit - 0x30
        case 0x41...0x46: return digit - 0x41 + 10
        case 0x61...0x66: return digit - 0x61 + 10
        default: return nil
        }
    }
}

private extension String {
    func leftPadded(to count: Int) -> String {
        String(repeating: "0", count: max(0, count - self.count)) + self
    }
}

private func socketError() -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
}
