import Foundation
import XCTest
@testable import KestrelCore

final class KestrelBootTests: XCTestCase {
    func testHelloFromKestrelVMAndPSCIHalt() throws {
        if try runInSignedXCTest(method: String(#function.dropLast(2))) { return }

        let instructions: [UInt32] = [
            0xD2A1_2001,
            0x1000_0102,
            0x3840_1443,
            0x3400_0063,
            0x3900_0023,
            0x17FF_FFFD,
            0xD280_0100,
            0xF2B0_8000,
            0xD400_0002,
        ]
        var image = Data()
        for instruction in instructions {
            withUnsafeBytes(of: instruction.littleEndian) {
                image.append(contentsOf: $0)
            }
        }
        image.append(contentsOf: "Hello from Kestrel VM!\n\0".utf8)

        let capture = UARTCapture()
        let vm = try VirtualMachine(uartSink: capture.append)
        try vm.loadKernel(image, atIPA: 0x4008_0000)
        XCTAssertEqual(try vm.run(entryPC: 0x4008_0000), .systemOff)
        XCTAssertEqual(capture.text, "Hello from Kestrel VM!\n")
    }

    func testELF64LoadBSSZeroingDTBAndPSCI11() throws {
        if try runInSignedXCTest(method: String(#function.dropLast(2))) { return }

        let instructions: [UInt32] = [
            0xB940_0004, 0x5281_BA05, 0x72BD_BFC5, 0x6B05_009F, 0x5400_0221,
            0xD280_0000, 0xF2B0_8000, 0xD400_0002, 0x5280_0025, 0x72A0_0025,
            0x6B05_001F, 0x5400_0141, 0xD2A1_2001, 0x1000_0162, 0x3840_1443,
            0x3400_0063, 0x3900_0023, 0x17FF_FFFD, 0xD280_0120, 0xF2B0_8000,
            0xD400_0002, 0xD280_0100, 0xF2B0_8000, 0xD400_0002,
        ]
        var codeAndData = Data()
        for instruction in instructions {
            appendLittleEndian(instruction, to: &codeAndData)
        }
        codeAndData.append(contentsOf: "ELF64+DTB OK\n\0".utf8)

        let loadIPA: UInt64 = 0x4008_0000
        let bssSize = 256
        let bssIPA = loadIPA + UInt64(codeAndData.count)
        let image = makeELFImage(codeAndData, loadIPA: loadIPA, bssSize: bssSize)

        let capture = UARTCapture()
        let vm = try VirtualMachine(uartSink: capture.append)
        try vm.loadKernel(Data(repeating: 0xFF, count: bssSize), atIPA: bssIPA)
        let loaded = try vm.loadKernel(image)
        XCTAssertEqual(loaded.format, .elf64)
        XCTAssertEqual(loaded.entryPoint, loadIPA)
        XCTAssertEqual(try vm.readGuestBytes(atIPA: bssIPA, count: bssSize), Data(repeating: 0, count: bssSize))
        XCTAssertEqual(try vm.run(), .systemReset)
        XCTAssertEqual(capture.text, "ELF64+DTB OK\n")
    }

    private func makeELFImage(_ payload: Data, loadIPA: UInt64, bssSize: Int) -> Data {
        let headerSize: UInt16 = 64
        let programHeaderSize: UInt16 = 56
        var image = Data([0x7F, 0x45, 0x4C, 0x46, 2, 1, 1])
        image.append(Data(repeating: 0, count: 9))
        appendLittleEndian(UInt16(2), to: &image)
        appendLittleEndian(UInt16(0x00B7), to: &image)
        appendLittleEndian(UInt32(1), to: &image)
        appendLittleEndian(loadIPA, to: &image)
        appendLittleEndian(UInt64(headerSize), to: &image)
        appendLittleEndian(UInt64(0), to: &image)
        appendLittleEndian(UInt32(0), to: &image)
        appendLittleEndian(headerSize, to: &image)
        appendLittleEndian(programHeaderSize, to: &image)
        appendLittleEndian(UInt16(1), to: &image)
        image.append(Data(repeating: 0, count: 6))

        appendLittleEndian(UInt32(1), to: &image)
        appendLittleEndian(UInt32(5), to: &image)
        appendLittleEndian(UInt64(headerSize) + UInt64(programHeaderSize), to: &image)
        appendLittleEndian(loadIPA, to: &image)
        appendLittleEndian(loadIPA, to: &image)
        appendLittleEndian(UInt64(payload.count), to: &image)
        appendLittleEndian(UInt64(payload.count + bssSize), to: &image)
        appendLittleEndian(UInt64(4), to: &image)
        image.append(payload)
        return image
    }

    private func appendLittleEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }

    private func runInSignedXCTest(method: String) throws -> Bool {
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

private final class UARTCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: [UInt8] = []

    func append(_ byte: UInt8) {
        lock.withLock { bytes.append(byte) }
    }

    var text: String {
        lock.withLock { String(decoding: bytes, as: UTF8.self) }
    }
}
