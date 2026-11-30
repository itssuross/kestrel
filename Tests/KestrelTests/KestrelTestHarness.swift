import Darwin
import Foundation
import XCTest
@testable import KestrelCore

extension XCTestCase {
    func encodeInstructions(_ instructions: [UInt32]) -> Data {
        var image = Data()
        for instruction in instructions { appendLittleEndian(instruction, to: &image) }
        return image
    }

    func bootGuest(
        _ program: String, cpuCount: Int, message: String, blockStorage: (any BlockStorage)? = nil,
        beforeRun: ((VirtualMachine) -> Void)? = nil
    ) throws {
        let image = try assembleGuest(program, message: message)
        let capture = UARTCapture()
        let vm = try VirtualMachine(
            ramSizeBytes: 64 * 1024 * 1024, cpuCount: cpuCount, blockStorage: blockStorage, uartSink: capture.append
        )
        try vm.loadKernel(image)
        beforeRun?(vm)
        XCTAssertEqual(try vm.run(), .systemOff)
        XCTAssertEqual(capture.text, message + "\n")
    }

    func assembleGuest(_ program: String, message: String) throws -> Data {
        let source = program + """

        Lfailure:
            movz w0, #9
            b Lhalt
        Lsuccess:
            mov x1, #0x09000000
            adr x2, Lmessage
        Lprint:
            ldrb w3, [x2], #1
            cbz w3, Loff
            strb w3, [x1]
            b Lprint
        Loff:
            movz w0, #8
        Lhalt:
            movk w0, #0x8400, lsl #16
            hvc #0
        Lmessage:
            .asciz "\(message)\\n"
            .balign 4, 0
        LimageEnd:
        """
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try source.write(to: directory.appendingPathComponent("guest.s"), atomically: true, encoding: .utf8)
        for arguments in [
            ["clang", "-arch", "arm64", "-c", "guest.s", "-o", "guest.o"],
            ["segedit", "guest.o", "-extract", "__TEXT", "__text", "guest.bin"],
        ] {
            let tool = Process()
            tool.currentDirectoryURL = directory
            tool.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            tool.arguments = arguments
            try tool.run()
            tool.waitUntilExit()
            guard tool.terminationStatus == 0 else {
                throw CocoaError(.executableLoad, userInfo: [
                    NSLocalizedDescriptionKey: "Guest assembly failed with \(arguments[0])",
                ])
            }
        }
        return try Data(contentsOf: directory.appendingPathComponent("guest.bin"))
    }

    func appendLittleEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }

    func runInSignedXCTest(method: String) throws -> Bool {
        var environment = ProcessInfo.processInfo.environment
        guard let runner = environment.removeValue(forKey: "KESTREL_XCTEST_RUNNER") else {
            return false
        }
        let developer = try XCTUnwrap(environment.removeValue(forKey: "KESTREL_XCTEST_DEVELOPER"))
        environment["DYLD_FRAMEWORK_PATH"] = "\(developer)/Library/Frameworks"
            + ":\(developer)/Library/PrivateFrameworks"
        environment["DYLD_LIBRARY_PATH"] = "\(developer)/usr/lib"

        let testClass = NSStringFromClass(Self.self)
        let output = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: runner)
        process.arguments = ["-XCTest", "\(testClass)/\(method)", Bundle(for: Self.self).bundlePath]
        process.environment = environment
        process.standardOutput = output
        process.standardError = output
        try process.run()

        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let transcript = String(decoding: data, as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, transcript)
        XCTAssertTrue(transcript.contains("Test Case '-[\(testClass) \(method)]' passed"), transcript)
        return true
    }
}

final class UARTCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: [UInt8] = []

    func append(_ byte: UInt8) {
        lock.withLock { bytes.append(byte) }
    }

    var text: String {
        lock.withLock { String(decoding: bytes, as: UTF8.self) }
    }
}

final class RSPTestClient {
    private let socket: Int32
    var acknowledge = true

    init(port: UInt16) throws {
        socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { throw Self.socketError() }
        do {
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            var enabled: Int32 = 1
            guard setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
                  setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                throw Self.socketError()
            }
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
            // SAFETY: sockaddr_in contains the complete AF_INET address passed to connect.
            let connected = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard connected == 0 else { throw Self.socketError() }
        } catch {
            Darwin.close(socket)
            throw error
        }
    }

    deinit { Darwin.close(socket) }

    func exchange(_ packet: String) throws -> String {
        let checksum = packet.utf8.reduce(0, &+)
        try write("$" + packet + String(format: "#%02x", checksum))
        if acknowledge { XCTAssertEqual(try readByte(), 0x2B, packet) }
        XCTAssertEqual(try readByte(), 0x24, packet)
        var payload: [UInt8] = []
        while true {
            let byte = try readByte()
            if byte == 0x23 { break }
            payload.append(byte)
        }
        let digits = String(decoding: [try readByte(), try readByte()], as: UTF8.self)
        XCTAssertEqual(UInt8(digits, radix: 16), payload.reduce(0, &+), packet)
        if acknowledge { try write("+") }
        return String(decoding: payload, as: UTF8.self)
    }

    private func readByte() throws -> UInt8 {
        var byte: UInt8 = 0
        let count = recv(socket, &byte, 1, 0)
        guard count == 1 else { throw count == 0 ? POSIXError(.ECONNRESET) : Self.socketError() }
        return byte
    }

    private func write(_ string: String) throws {
        // SAFETY: The UTF-8 buffer covers every byte passed to send.
        try Array(string.utf8).withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = send(socket, buffer.baseAddress?.advanced(by: offset), buffer.count - offset, 0)
                guard count > 0 else { throw Self.socketError() }
                offset += count
            }
        }
    }

    private static func socketError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

enum VirtIOGuestPrograms {
    static let block = """
        Lstart:
            mov x19, #0x0a000000
            mov x20, #0x08010000
            adr x21, LirqCount
            adr x22, Lavail
            adr x23, Lused
            adr x24, Lstatus
            adr x0, Lvectors
            msr VBAR_EL1, x0
            isb
            mov x1, #0x08000000
            mov w0, #1
            str w0, [x1]
            mov w2, #(1 << 16)
            str w2, [x1, #0x104]
            mov w2, #0xf0
            str w2, [x20, #4]
            str w0, [x20]
            msr DAIFClr, #2

            ldr w0, [x19]
            movz w1, #0x6976
            movk w1, #0x7472, lsl #16
            cmp w0, w1
            b.ne Lfailure
            ldr w0, [x19, #4]
            cmp w0, #2
            b.ne Lfailure
            ldr w0, [x19, #8]
            cmp w0, #2
            b.ne Lfailure
            ldr x0, [x19, #0x100]
            cmp x0, #16
            b.ne Lfailure
            str wzr, [x19, #0x70]
            mov w0, #1
            str w0, [x19, #0x70]
            mov w0, #3
            str w0, [x19, #0x70]
            str wzr, [x19, #0x14]
            ldr w0, [x19, #0x10]
            tbz w0, #9, Lfailure
            mov w0, #(1 << 9)
            str wzr, [x19, #0x24]
            str w0, [x19, #0x20]
            mov w0, #1
            str w0, [x19, #0x14]
            ldr w1, [x19, #0x10]
            tbz w1, #0, Lfailure
            str w0, [x19, #0x24]
            str w0, [x19, #0x20]
            mov w0, #11
            str w0, [x19, #0x70]
            ldr w1, [x19, #0x70]
            cmp w1, w0
            b.ne Lfailure
            str wzr, [x19, #0x30]
            ldr w1, [x19, #0x34]
            cmp w1, #256
            b.ne Lfailure
            mov w0, #8
            str w0, [x19, #0x38]
            adr x0, Ldesc
            str w0, [x19, #0x80]
            str wzr, [x19, #0x84]
            str w22, [x19, #0x90]
            str wzr, [x19, #0x94]
            str w23, [x19, #0xa0]
            str wzr, [x19, #0xa4]
            mov w0, #1
            str w0, [x19, #0x44]
            mov w0, #15
            str w0, [x19, #0x70]

            mov w25, #1
            mov w26, #0
            mov w27, #1
            bl Lsubmit
            mov w25, #2
            mov w26, #3
            bl Lsubmit
            mov w25, #3
            mov w26, #5
            mov w27, #513
            bl Lsubmit
            adr x1, Lout
            adr x2, Lin
            mov w3, #512
        Lcompare:
            ldrb w4, [x1], #1
            ldrb w5, [x2], #1
            cmp w4, w5
            b.ne Lfailure
            subs w3, w3, #1
            b.ne Lcompare
            b Lsuccess

        Lsubmit:
            mov w0, #0xff
            strb w0, [x24]
            dmb oshst
            strh w25, [x22, #2]
            dsb oshst
            str wzr, [x19, #0x50]
            mov w1, #0x100000
        LwaitIRQ:
            ldr w0, [x21]
            cmp w0, w25
            b.eq Lcompleted
            subs w1, w1, #1
            b.ne LwaitIRQ
            b Lfailure
        Lcompleted:
            ldrh w0, [x23, #2]
            cmp w0, w25
            b.ne Lfailure
            dmb oshld
            sub w0, w25, #1
            add x1, x23, x0, lsl #3
            ldr w0, [x1, #4]
            cmp w0, w26
            b.ne Lfailure
            ldr w0, [x1, #8]
            cmp w0, w27
            b.ne Lfailure
            ldrb w0, [x24]
            cbnz w0, Lfailure
            ldr w0, [x19, #0x60]
            cbnz w0, Lfailure
            ret

            .balign 2048
        Lvectors:
            .space 0x280
            ldr w16, [x20, #0x0c]
            cmp w16, #48
            b.ne Lfailure
            ldr w17, [x19, #0x60]
            cmp w17, #1
            b.ne Lfailure
            str w17, [x19, #0x64]
            str w16, [x20, #0x10]
            ldr w17, [x21]
            add w17, w17, #1
            str w17, [x21]
            eret
            .space 0x800 - (. - Lvectors)

        Ldesc:
            .quad 0x40080000 + (LwriteHeader - Lstart)
            .long 16
            .short 1, 1
            .quad 0x40080000 + (Lout - Lstart)
            .long 512
            .short 1, 2
            .quad 0x40080000 + (Lstatus - Lstart)
            .long 1
            .short 2, 0
            .quad 0x40080000 + (LflushHeader - Lstart)
            .long 16
            .short 1, 4
            .quad 0x40080000 + (Lstatus - Lstart)
            .long 1
            .short 2, 0
            .quad 0x40080000 + (LreadHeader - Lstart)
            .long 16
            .short 1, 6
            .quad 0x40080000 + (Lin - Lstart)
            .long 512
            .short 3, 7
            .quad 0x40080000 + (Lstatus - Lstart)
            .long 1
            .short 2, 0
        Lavail:
            .short 0, 0, 0, 3, 5
            .space 10
        Lused:
            .space 68
        LwriteHeader:
            .long 1, 0
            .quad 2
        LflushHeader:
            .long 4, 0
            .quad 0
        LreadHeader:
            .long 0, 0
            .quad 2
        LirqCount:
            .long 0
        Lstatus:
            .byte 0xff
        Lout:
            .ascii "KESTREL-BLK!"
            .space 500
        Lin:
            .fill 512, 1, 0xff
            .balign 4
        """

    static let rng = """
            mov x0, #0x09010000
            ldr w1, [x0]
            movz w2, #0xf100
            movk w2, #0x6553, lsl #16
            cmp w1, w2
            b.ls Lfailure

            movz x19, #0x1000
            movk x19, #0x0a00, lsl #16
            ldr w0, [x19]
            movz w1, #0x6976
            movk w1, #0x7472, lsl #16
            cmp w0, w1
            b.ne Lfailure
            ldr w0, [x19, #4]
            cmp w0, #2
            b.ne Lfailure
            ldr w0, [x19, #8]
            cmp w0, #4
            b.ne Lfailure

            adr x0, Lvectors
            msr VBAR_EL1, x0
            isb
            mov x20, #0x08010000
            adr x21, LirqSeen
            mov x0, #0x08000000
            mov w1, #1
            str w1, [x0]
            mov w2, #(1 << 17)
            str w2, [x0, #0x104]
            mov w2, #0xf0
            str w2, [x20, #4]
            str w1, [x20]
            msr DAIFClr, #2

            str wzr, [x19, #0x70]
            mov w0, #1
            str w0, [x19, #0x70]
            mov w1, #3
            str w1, [x19, #0x70]
            str w0, [x19, #0x14]
            ldr w1, [x19, #0x10]
            cmp w1, w0
            b.ne Lfailure
            str w0, [x19, #0x24]
            str w0, [x19, #0x20]
            mov w1, #11
            str w1, [x19, #0x70]
            ldr w2, [x19, #0x70]
            cmp w2, w1
            b.ne Lfailure
            str wzr, [x19, #0x30]
            ldr w1, [x19, #0x34]
            cmp w1, #64
            b.ne Lfailure
            str w0, [x19, #0x38]
            adr x1, Ldesc
            str w1, [x19, #0x80]
            adr x22, Lavail
            str w22, [x19, #0x90]
            adr x23, Lused
            str w23, [x19, #0xa0]
            str w0, [x19, #0x44]
            mov w1, #15
            str w1, [x19, #0x70]

            adr x1, Lentropy
            adr x2, Ldesc
            str x1, [x2]
            dmb oshst
            strh w0, [x22, #2]
            dsb oshst
            str wzr, [x19, #0x50]
            mov w1, #0x100000
        Lwait:
            ldr w0, [x21]
            cbnz w0, Lcompleted
            subs w1, w1, #1
            b.ne Lwait
            b Lfailure
        Lcompleted:
            ldrh w0, [x23, #2]
            cmp w0, #1
            b.ne Lfailure
            dmb oshld
            ldr w0, [x23, #4]
            cbnz w0, Lfailure
            ldr w0, [x23, #8]
            cmp w0, #32
            b.ne Lfailure
            ldr w0, [x19, #0x60]
            cbnz w0, Lfailure
            adr x1, Lentropy
            mov w2, #32
        LcheckEntropy:
            ldrb w0, [x1], #1
            cbnz w0, Lsuccess
            subs w2, w2, #1
            b.ne LcheckEntropy
            b Lfailure

            .balign 2048
        Lvectors:
            .space 0x280
            ldr w16, [x20, #0x0c]
            cmp w16, #49
            b.ne Lfailure
            ldr w17, [x19, #0x60]
            cmp w17, #1
            b.ne Lfailure
            str w17, [x19, #0x64]
            str w16, [x20, #0x10]
            str w17, [x21]
            eret
            .space 0x800 - (. - Lvectors)

        Ldesc:
            .quad 0
            .long 32
            .short 2, 0
        Lavail:
            .short 0, 0, 0
            .balign 4
        Lused:
            .space 12
        LirqSeen:
            .long 0
        Lentropy:
            .space 32
        """
}
