import Foundation
import KestrelCore
import XCTest

final class KestrelBootTests: XCTestCase {
    func testBareMetalBootPrintsToUARTAndPowersOff() throws {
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
