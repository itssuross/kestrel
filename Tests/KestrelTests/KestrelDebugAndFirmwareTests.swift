import Darwin
import Foundation
import XCTest
@testable import KestrelCore

final class KestrelDebugAndFirmwareTests: XCTestCase {
    func testGDBStubSoftwareBreakpointSingleStepAndMemoryInspection() throws {
        if try runInSignedXCTest(method: String(#function.dropLast(2))) { return }

        let instructions: [UInt32] = [
            0xD280_0544, 0x9100_0484, 0x9100_0884, 0xF100_B49F, 0x5400_0161,
            0xD2A1_2001, 0x1000_0182, 0x3840_1443, 0x3400_0063, 0x3900_0023, 0x17FF_FFFD,
            0xD280_0100, 0xF2B0_8000, 0xD400_0002, 0xD503_201F,
            0xD280_0120, 0xF2B0_8000, 0xD400_0002,
        ]
        let message = "GDB STEP OK\n"
        var image = encodeInstructions(instructions)
        image.append(contentsOf: message.utf8)
        image.append(0)
        let capture = UARTCapture()
        let vm = try VirtualMachine(uartSink: capture.append)
        try vm.loadKernel(image)
        let port = try vm.enableGDBStub(port: 0, freezeOnStart: true)
        let exited = expectation(description: "GDB guest exits")
        Thread.detachNewThread {
            defer { exited.fulfill() }
            do {
                let status = try vm.run()
                XCTAssertEqual(status, .systemOff)
            } catch {
                XCTFail("Guest run failed: \(error)")
            }
        }
        defer {
            vm.requestShutdown()
            wait(for: [exited], timeout: 5)
        }

        let rsp = try RSPTestClient(port: port)
        XCTAssertEqual(try rsp.exchange("?"), "T05swbreak:;thread:01;")
        XCTAssertEqual(
            try rsp.exchange("qSupported:multiprocess+"),
            "PacketSize=4096;swbreak+;qXfer:features:read+;QStartNoAckMode+;vContSupported+"
        )
        XCTAssertTrue(try rsp.exchange("qXfer:features:read:target.xml:0,1000").contains("aarch64"))
        XCTAssertTrue(vm.isRunning)
        XCTAssertThrowsError(try vm.flushNVRAM())
        vm.bootargs = "changed while running"
        XCTAssertNil(vm.bootargs)
        XCTAssertEqual(try rsp.exchange("qfThreadInfo"), "m1")
        XCTAssertEqual(try rsp.exchange("qsThreadInfo"), "l")
        XCTAssertEqual(try rsp.exchange("Hg1"), "OK")
        XCTAssertEqual(try rsp.exchange("Z0,40080004,4"), "OK")
        XCTAssertEqual(try rsp.exchange("m40080004,4"), "000020d4")
        XCTAssertEqual(try rsp.exchange("m3fffffff,1"), "E14")
        XCTAssertEqual(try rsp.exchange("M40090000,3:012345"), "OK")
        XCTAssertEqual(try rsp.exchange("m40090000,3"), "012345")

        XCTAssertEqual(try rsp.exchange("c"), "T05swbreak:;thread:01;")
        let breakpointRegisters = try rsp.exchange("g")
        assertGDBRegisters(breakpointRegisters, x4: "2a00000000000000", pc: "0400084000000000")
        XCTAssertEqual(try rsp.exchange("G" + breakpointRegisters), "OK")
        XCTAssertEqual(try rsp.exchange("P5=2301000000000000"), "OK")
        XCTAssertEqual(try rsp.exchange("p5"), "2301000000000000")
        XCTAssertEqual(try rsp.exchange("z0,40080004,4"), "OK")
        XCTAssertEqual(try rsp.exchange("m40080004,4"), "84040091")
        XCTAssertEqual(try rsp.exchange("QStartNoAckMode"), "OK")
        rsp.acknowledge = false

        XCTAssertEqual(try rsp.exchange("s"), "T05thread:01;")
        assertGDBRegisters(try rsp.exchange("g"), x4: "2b00000000000000", pc: "0800084000000000")
        XCTAssertEqual(try rsp.exchange("s"), "T05thread:01;")
        assertGDBRegisters(try rsp.exchange("g"), x4: "2d00000000000000", pc: "0c00084000000000")

        XCTAssertEqual(try rsp.exchange("c"), "W00")
        XCTAssertEqual(capture.text, message)
    }

    func testPFlashFirmwareBootNVRAMAndPL061PowerButton() throws {
        if try runInSignedXCTest(method: String(#function.dropLast(2))) { return }
        let guest = """
        LfirmwareEntry:
            adr x2, LfirmwareEntry
            cbnz x2, Lfailure
            movz x1, #0x43ff, lsl #16
            cmp x0, x1
            b.ne Lfailure
            ldr w3, [x2]
            strb wzr, [x2]
            strh wzr, [x2]
            str wzr, [x2]
            ldr w4, [x2]
            cmp w3, w4
            b.ne Lfailure

            mov x2, #0x04000000
            movz w3, #0x524d
            movk w3, #0x4e56, lsl #16
            str w3, [x2]
            ldr w4, [x2]
            cmp w3, w4
            b.ne Lfailure

            adr x0, Lvectors
            msr VBAR_EL1, x0
            isb
            mov x0, #0x08000000
            mov x20, #0x08010000
            mov x19, #0x09030000
            mov x21, #0x40000000
            mov w1, #1
            str w1, [x0]
            str w1, [x20]
            mov w2, #0xf0
            str w2, [x20, #4]
            mov w2, #(1 << 7)
            str w2, [x0, #0x104]
            mov w2, #(1 << 3)
            str w2, [x19, #0x410]
            msr DAIFClr, #2
            mrs x3, CNTFRQ_EL0
            mrs x4, CNTVCT_EL0
            add x4, x4, x3, lsl #1
        Lwait:
            wfi
            mrs x5, CNTVCT_EL0
            cmp x5, x4
            b.lo Lwait
            b Lfailure

            .balign 2048
        Lvectors:
            .space 0x280
            ldr w16, [x20, #0x0c]
            cmp w16, #39
            b.ne Lfailure
            ldr w17, [x19, #0x418]
            tbz w17, #3, Lfailure
            mov w17, #0xff
            str w17, [x19, #0x41c]
            ldr w17, [x19, #0x418]
            cbnz w17, Lfailure
            str w16, [x20, #0x10]
            mov w17, #1
            str w17, [x21]
            b Lsuccess
            .space 0x800 - (. - Lvectors)
        """
        let message = "PFLASH+GPIO OK"
        let biosData = try assembleGuest(guest, message: message)
        let capture = UARTCapture()
        let vm = try VirtualMachine(uartSink: capture.append)
        try vm.loadFirmware(biosData)
        let powerButton = Thread {
            let deadline = ProcessInfo.processInfo.systemUptime + 2
            while !Thread.current.isCancelled && ProcessInfo.processInfo.systemUptime < deadline {
                if vm.gpio.read(offset: 0x410, accessSize: 4) & (1 << 3) != 0 {
                    Thread.sleep(forTimeInterval: 0.020)
                    if !Thread.current.isCancelled { vm.pressPowerButton() }
                    return
                }
                Thread.sleep(forTimeInterval: 0.001)
            }
        }
        powerButton.start()
        defer { powerButton.cancel() }

        XCTAssertEqual(try vm.run(), .systemOff)
        XCTAssertEqual(capture.text, message + "\n")
        XCTAssertEqual(try vm.readGuestBytes(atIPA: 0x4000_0000, count: 4), Data([1, 0, 0, 0]))
        let dtb = try vm.readGuestBytes(atIPA: vm.dtbIPA, count: 0x10000)
        for node in ["flash@0", "pl061@9030000", "gpio-keys", "poweroff"] {
            XCTAssertNotNil(dtb.range(of: Data("\(node)\0".utf8)))
        }
    }

    private func assertGDBRegisters(_ packet: String, x4: String, pc: String) {
        let bytes = Array(packet.utf8)
        XCTAssertEqual(bytes.count, 536)
        guard bytes.count == 536 else { return }
        XCTAssertEqual(String(decoding: bytes[64..<80], as: UTF8.self), x4)
        XCTAssertEqual(String(decoding: bytes[512..<528], as: UTF8.self), pc)
    }


    func testNVRAMSurvivesVMReplacement() throws {
        if try runInSignedXCTest(method: String(#function.dropLast(2))) { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = """
            mov x1, #0x04000000
            mov w2, #0x1234
            str w2, [x1]
            b Lsuccess
        """
        do {
            let vm = try VirtualMachine(uartSink: { _ in })
            try vm.loadFirmware(assembleGuest(writer, message: "WRITE"), nvramPath: url.path)
            XCTAssertEqual(try vm.run(), .systemOff)
        }
        let reader = """
            mov x1, #0x04000000
            ldr w2, [x1]
            mov w3, #0x1234
            cmp w2, w3
            b.ne Lfailure
            b Lsuccess
        """
        let capture = UARTCapture()
        let vm = try VirtualMachine(uartSink: capture.append)
        try vm.loadFirmware(assembleGuest(reader, message: "READ"), nvramPath: url.path)
        XCTAssertEqual(try vm.run(), .systemOff)
        XCTAssertEqual(capture.text, "READ\n")
    }

    func testShutdownSurfacesNVRAMWriteFailure() throws {
        if try runInSignedXCTest(method: String(#function.dropLast(2))) { return }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let vm = try VirtualMachine(uartSink: { _ in })
        let url = directory.appendingPathComponent("flash.nvram")
        try vm.loadFirmware(assembleGuest("b Lsuccess", message: "DONE"), nvramPath: url.path)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        XCTAssertThrowsError(try vm.run()) { XCTAssertTrue($0 is CocoaError) }
    }

    func testRTCAlarmRaisesSPI2() throws {
        if try runInSignedXCTest(method: String(#function.dropLast(2))) { return }
        let vm = try VirtualMachine()
        let spiPending = vm.gic.distributorDevice
        vm.rtc.write(offset: 0x010, accessSize: 4, value: 1)
        vm.rtc.write(offset: 0x004, accessSize: 4, value: 1)
        XCTAssertEqual(vm.rtc.read(offset: 0x018, accessSize: 4), 1)
        XCTAssertEqual(spiPending.read(offset: 0x204, accessSize: 4) & 4, 4)
        vm.rtc.write(offset: 0x01c, accessSize: 4, value: 1)
        XCTAssertEqual(vm.rtc.read(offset: 0x014, accessSize: 4), 0)
    }

    func testPowerButtonHoldsAcrossDebounceAndInterruptsOnBothEdges() {
        let gpio = PL061GPIO()
        let released = expectation(description: "falling edge")
        gpio.write(offset: 0x408, accessSize: 4, value: 8)
        gpio.write(offset: 0x410, accessSize: 4, value: 8)
        gpio.onInterrupt = {
            if gpio.read(offset: 0x020, accessSize: 4) == 0 { released.fulfill() }
        }
        defer { gpio.onInterrupt = nil }
        gpio.pressPowerButton(holdMilliseconds: 100)
        XCTAssertEqual(gpio.read(offset: 0x418, accessSize: 4), 8)
        gpio.write(offset: 0x41c, accessSize: 4, value: 8)
        Thread.sleep(forTimeInterval: Double(PL061GPIO.defaultDebounceMilliseconds) / 1000)
        XCTAssertEqual(gpio.read(offset: 0x020, accessSize: 4), 8)
        wait(for: [released], timeout: 2)
        XCTAssertEqual(gpio.read(offset: 0x418, accessSize: 4), 8)
        XCTAssertEqual(gpio.read(offset: 0x020, accessSize: 4), 0)
    }
}
