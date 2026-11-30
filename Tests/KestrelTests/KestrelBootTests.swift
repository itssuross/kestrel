import Darwin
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
        var image = encodeInstructions(instructions)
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
        var codeAndData = encodeInstructions(instructions)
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

    func testVirtualTimerIRQPreemption() throws {
        if try runInSignedXCTest(method: String(#function.dropLast(2))) { return }
        let guest = """
            adr x8, Lvectors
            msr VBAR_EL1, x8
            isb
            adr x9, Lflag
            mov x10, #0x08000000
            mov x11, #0x08010000
            mov w12, #1
            str w12, [x10]
            mov w13, #(1 << 27)
            str w13, [x10, #0x100]
            mov w13, #0xf0
            str w13, [x11, #4]
            str w12, [x11]
            mov x13, #1000
            msr CNTV_TVAL_EL0, x13
            msr CNTV_CTL_EL0, x12
            isb
            msr DAIFClr, #2
            mov w15, #0x10000000
        Lwait:
            ldr w14, [x9]
            cmp w14, #27
            b.eq Lsuccess
            subs w15, w15, #1
            b.ne Lwait
            b Lfailure
        Lflag:
            .long 0
            .balign 2048
        Lvectors:
            .space 0x280
            ldr w16, [x11, #0x0c]
            str w16, [x9]
            str w16, [x11, #0x10]
            msr CNTV_CTL_EL0, xzr
            isb
            eret
            .space 0x800 - (. - Lvectors)
        """
        try bootGuest(guest, cpuCount: 1, message: "VTIMER IRQ OK")
    }

    func testSMPMultiCoreCPUOnAndSGI() throws {
        if try runInSignedXCTest(method: String(#function.dropLast(2))) { return }
        let guest = """
            mov x10, #0x08000000
            mov x11, #0x08010000
            mov w12, #1
            str w12, [x10]
            mov w13, #0xf0
            str w13, [x11, #4]
            str w12, [x11]
            movz w0, #3
            movk w0, #0xc400, lsl #16
            mov x1, #1
            adr x2, Lsecondary
            mov x3, #0x1337
            hvc #0
            cbnz x0, Lfailure
            adr x9, Lmailbox
            movz w8, #0xbabe
            movk w8, #0xcafe, lsl #16
            mov w15, #0x10000000
        Lpoll:
            ldar w7, [x9]
            cmp w7, w8
            b.eq Lsend
            subs w15, w15, #1
            b.ne Lpoll
            b Lfailure
        Lsend:
            movz w8, #5
            movk w8, #2, lsl #16
            str w8, [x10, #0xf00]
            mov w15, #0x10000000
        LpollAck:
            ldar w7, [x9]
            cmp w7, #5
            b.eq Lsuccess
            subs w15, w15, #1
            b.ne LpollAck
            b Lfailure
        Lsecondary:
            mov x4, #0x1337
            cmp x0, x4
            b.ne Lfailure
            mov x11, #0x08010000
            mov w13, #0xf0
            str w13, [x11, #4]
            mov w12, #1
            str w12, [x11]
            adr x9, Lmailbox
            movz w8, #0xbabe
            movk w8, #0xcafe, lsl #16
            stlr w8, [x9]
        LwaitSGI:
            wfi
            ldr w7, [x11, #0x0c]
            cmp w7, #1023
            b.eq LwaitSGI
            str w7, [x11, #0x10]
            stlr w7, [x9]
        Lidle:
            wfi
            b Lidle
        Lmailbox:
            .long 0
        """
        try bootGuest(guest, cpuCount: 2, message: "SMP 2-CORE OK")
    }

    func testPL011UARTRXAndSPI1IRQ() throws {
        if try runInSignedXCTest(method: String(#function.dropLast(2))) { return }
        let guest = """
            adr x0, Lvectors
            msr VBAR_EL1, x0
            isb
            mov x19, #0x09000000
            mov x20, #0x08010000
            adr x21, LreceivedNewline
            mov x0, #0x08000000
            mov w1, #1
            str w1, [x0]
            mov w2, #(1 << 1)
            str w2, [x0, #0x104]
            mov w2, #0xf0
            str w2, [x20, #4]
            str w1, [x20]
            mov w2, #(1 << 4)
            str w2, [x19, #0x38]
            msr DAIFClr, #2
            mov w1, #0x4000
        Lwait:
            ldr w0, [x21]
            cbnz w0, Loff
            wfi
            subs w1, w1, #1
            b.ne Lwait
            b Lfailure

        LreceivedNewline:
            .long 0
            .balign 2048
        Lvectors:
            .space 0x280
            ldr w16, [x20, #0x0c]
            cmp w16, #33
            b.ne Lfailure
        Ldrain:
            ldr w17, [x19, #0x18]
            tbnz w17, #4, Lack
            ldrb w17, [x19]
            strb w17, [x19]
            cmp w17, #10
            b.ne Ldrain
            mov w17, #1
            str w17, [x21]
            b Ldrain
        Lack:
            mov w17, #0x7ff
            str w17, [x19, #0x44]
            str w16, [x20, #0x10]
            eret
            .space 0x800 - (. - Lvectors)
        """
        try bootGuest(guest, cpuCount: 1, message: "PING") { vm in
            Thread.detachNewThread {
                Thread.sleep(forTimeInterval: 0.020)
                vm.uart.pushRXBytes(Array("PING\n".utf8))
            }
        }
    }

    func testHardwareGICv3SMPAndPL011InterruptDelivery() throws {
        if try runInSignedXCTest(method: String(#function.dropLast(2))) { return }
        let guest = """
            ldr w4, [x0, #4]
            rev w4, w4
            subs w4, w4, #11
            b.lo Lfailure
            add x4, x0, x4
        Lscan:
            cmp x0, x4
            b.hi Lfailure
            mov x5, x0
            adr x6, Lcompatible
        Lcompare:
            ldrb w7, [x5], #1
            ldrb w8, [x6], #1
            cmp w7, w8
            b.ne Lnext
            cbnz w8, Lcompare
            b Lsetup
        Lnext:
            add x0, x0, #1
            b Lscan
        Lcompatible:
            .asciz "arm,gic-v3"
            .balign 4
        Lsetup:
            adr x0, Lvectors
            msr VBAR_EL1, x0
            mov x0, #7
            msr ICC_SRE_EL1, x0
            isb
            mov x0, #0xff
            msr ICC_PMR_EL1, x0
            mov x0, #1
            msr ICC_IGRPEN1_EL1, x0
            isb
            mov x19, #0x08000000
            mov x20, #0x080a0000
            ldr x1, [x20, #8]
            lsr x1, x1, #32
            cbnz w1, Lfailure
            add x2, x20, #0x20000
            ldr x1, [x2, #8]
            lsr x1, x1, #32
            cmp w1, #1
            b.ne Lfailure
            ldr w1, [x20, #0x14]
            bic w1, w1, #2
            str w1, [x20, #0x14]
            add x2, x20, #0x10000
            mov w1, #-1
            str w1, [x2, #0x100]
            mov w1, #0x37
            str w1, [x19]
            mov w1, #2
            str w1, [x19, #0x84]
            str w1, [x19, #0x104]
            mov x21, #0x09000000
            mov w1, #0x10
            str w1, [x21, #0x38]
            dsb sy
            mov w22, #0
            msr DAIFClr, #2
            mov w2, #0x1000000
        LwaitIRQ:
            cbnz w22, LstartCPU
            subs w2, w2, #1
            b.ne LwaitIRQ
            b Lfailure
        LstartCPU:
            movz w0, #3
            movk w0, #0xc400, lsl #16
            mov x1, #1
            adr x2, Lsecondary
            adr x3, Lflag
            hvc #0
            cbnz x0, Lfailure
            adr x3, Lflag
            mov w2, #0x10000000
        LwaitCPU:
            ldar w1, [x3]
            cbnz w1, Lsuccess
            subs w2, w2, #1
            b.ne LwaitCPU
            b Lfailure
        Lsecondary:
            mrs x1, MPIDR_EL1
            and x1, x1, #0xff
            cmp x1, #1
            b.ne Lfailure
            adr x2, Lflag
            cmp x0, x2
            b.ne Lfailure
            stlr w1, [x0]
        Lidle:
            wfi
            b Lidle
        Lflag:
            .long 0
            .balign 2048
        Lvectors:
            .space 0x280
            mrs x1, ICC_IAR1_EL1
            cmp w1, #33
            b.ne Lfailure
            msr ICC_EOIR1_EL1, x1
            ldrb w22, [x21]
            cmp w22, #0x4b
            b.ne Lfailure
            eret
            .space 0x800 - (. - Lvectors)
        """
        let message = "GICV3 SMP OK"
        let capture = UARTCapture()
        let vm = try VirtualMachine(cpuCount: 2, gicVersion: 3, uartSink: capture.append)
        try vm.loadKernel(assembleGuest(guest, message: message))
        vm.uart.pushRXBytes([0x4B])
        XCTAssertEqual(try vm.run(), .systemOff)
        XCTAssertEqual(capture.text, message + "\n")
    }

    func testGuestEL2BootAtCurrentEL2() throws {
        try XCTSkipUnless(KestrelVersion.isEL2Supported(), "Host does not support EL2")
        if try runInSignedXCTest(method: String(#function.dropLast(2))) { return }
        let guest = """
            adr x2, Lvectors
            mov x0, x2
            msr VBAR_EL2, x0
            isb
            mrs x0, VBAR_EL2
            cmp x0, x2
            b.ne Lfailure
            mrs x1, CurrentEL
            ubfx x1, x1, #2, #2
            cmp x1, #2
            b.eq Lsuccess
            b Lfailure
            .balign 2048
        Lvectors:
            .space 0x200
            mrs x1, ESR_EL2
            lsr x1, x1, #26
            cmp x1, #0x16
            b.eq LforwardPSCI
            movz w0, #9
            movk w0, #0x8400, lsl #16
        LforwardPSCI:
            smc #0
            eret
            .space 0x800 - (. - Lvectors)
        """
        let message = "EL2 BOOT OK"
        let capture = UARTCapture()
        let vm = try VirtualMachine(el2Enabled: true, uartSink: capture.append)
        try vm.loadKernel(assembleGuest(guest, message: message))
        XCTAssertEqual(try vm.run(), .systemOff)
        XCTAssertEqual(capture.text, message + "\n")
    }

    func testLinuxARM64ImageHeaderInitrdAndBootargs() throws {
        if try runInSignedXCTest(method: String(#function.dropLast(2))) { return }

        let cpuCount = 2
        let capture = UARTCapture()
        let vm = try VirtualMachine(cpuCount: cpuCount, uartSink: capture.append)
        let initrdStartIPA = vm.dtbIPA - UInt64(cpuCount) * 0x10000 - 4096
        let initrdMagic = "KESTREL-INITRD!"
        let initrd = Data((initrdMagic + "\n").utf8)
        let bootargs = "console=ttyAMA0 rdinit=/init"
        let message = "LINUX IMAGE+INITRD OK"
        let guest = """
            fmov d0, xzr
            adr x4, LimageEnd
            ldr w4, [x4]
            cbnz w4, Lfailure

            ldr x5, LinitrdAddress
            adr x6, LinitrdMagic
            ldp x7, x8, [x5]
            ldp x9, x10, [x6]
            cmp x7, x9
            ccmp x8, x10, #0, eq
            b.ne Lfailure

            ldr w4, [x0, #4]
            rev w4, w4
            subs w4, w4, #\(bootargs.utf8.count + 1)
            b.lo Lfailure
            add x4, x0, x4
            adr x6, Lbootargs
        Lscan:
            cmp x0, x4
            b.hi Lfailure
            mov x7, x0
            mov x8, x6
        Lcompare:
            ldrb w9, [x7], #1
            ldrb w10, [x8], #1
            cmp w9, w10
            b.ne Lnext
            cbnz w10, Lcompare
            b Lsuccess
        Lnext:
            add x0, x0, #1
            b Lscan
            .balign 8
        LinitrdAddress:
            .quad \(initrdStartIPA)
        LinitrdMagic:
            .ascii "\(initrdMagic)\\n"
        Lbootargs:
            .asciz "\(bootargs)"
            .balign 4
        """
        let payload = try assembleGuest(guest, message: message)
        let loadIPA: UInt64 = 0x4008_0000
        let bssSize = 512
        let imageSize = UInt64(64 + payload.count + bssSize)
        var image = Data()
        appendLittleEndian(UInt32(0x1400_0010), to: &image)
        appendLittleEndian(UInt32(0), to: &image)
        appendLittleEndian(UInt64(0x0008_0000), to: &image)
        appendLittleEndian(imageSize, to: &image)
        image.append(Data(repeating: 0, count: 0x38 - image.count))
        appendLittleEndian(UInt32(0x644d_5241), to: &image)
        appendLittleEndian(UInt32(0), to: &image)
        image.append(payload)

        let bssIPA = loadIPA + UInt64(image.count)
        try vm.loadKernel(Data(repeating: 0xff, count: bssSize), atIPA: bssIPA)
        let loaded = try vm.loadKernel(image)
        XCTAssertEqual(loaded.format, .linuxImage)
        XCTAssertEqual(loaded.entryPoint, loadIPA)
        XCTAssertEqual(loaded.endIPA, loadIPA + imageSize)
        XCTAssertEqual(try vm.readGuestBytes(atIPA: bssIPA, count: bssSize), Data(repeating: 0, count: bssSize))
        let initrdRange = try vm.loadInitrd(initrd)
        XCTAssertEqual(initrdRange, initrdStartIPA..<(initrdStartIPA + UInt64(initrd.count)))
        vm.bootargs = bootargs
        XCTAssertEqual(try vm.run(), .systemOff)
        XCTAssertEqual(capture.text, message + "\n")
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


    func testELFRequiresLoadableSegmentContainingEntry() throws {
        if try runInSignedXCTest(method: String(#function.dropLast(2))) { return }
        let vm = try VirtualMachine()
        let base = GuestMemory.defaultKernelLoadIPA
        let valid = makeELFImage(Data(count: 4), loadIPA: base, bssSize: 4)
        for (offset, value) in [(56, [UInt8](repeating: 0, count: 2)), (64, [0, 0, 0, 0]),
                                (104, [UInt8](repeating: 0, count: 8)),
                                (24, withUnsafeBytes(of: (base + 8).littleEndian) { Array($0) })] {
            var invalid = valid
            invalid.replaceSubrange(offset..<(offset + value.count), with: value)
            XCTAssertThrowsError(try vm.loadKernel(invalid)) { XCTAssertTrue($0 is HypervisorError) }
        }
    }

    func testTimerDeviceTreeTargetsActiveCPUs() {
        for (count, flags): (Int, UInt32) in [(1, 0x0108), (4, 0x0f08), (8, 0xff08)] {
            let dtb = DeviceTreeBuilder.buildVirtDTB(ramBase: 0x40000000, ramSize: 1 << 26, cpuCount: count)
            let cells: [UInt32] = [1, 13, flags, 1, 14, flags, 1, 11, flags, 1, 10, flags]
            let interrupts = cells.map(\.bigEndian).withUnsafeBytes { Data($0) }
            XCTAssertNotNil(dtb.range(of: interrupts))
        }
    }

    func testTimerDeliveryOnEightCPUs() throws {
        if try runInSignedXCTest(method: String(#function.dropLast(2))) { return }
        let guest = """
            mov x19, #1
        LstartCPU:
            movz w0, #3
            movk w0, #0xc400, lsl #16
            mov x1, x19
            adr x2, LarmTimer
            mov x3, x19
            hvc #0
            cbnz x0, Lfailure
            add x19, x19, #1
            cmp x19, #8
            b.lo LstartCPU
            mov x0, #0
        LarmTimer:
            adr x9, Lflags
            add x9, x9, x0
            adr x10, Lvectors
            msr VBAR_EL1, x10
            mov x10, #0x08000000
            mov x11, #0x08010000
            mov w12, #1
            str w12, [x10]
            mov w13, #(1 << 27)
            str w13, [x10, #0x100]
            mov w13, #0xff
            str w13, [x11, #4]
            str w12, [x11]
            mov x13, #1000
            msr CNTV_TVAL_EL0, x13
            msr CNTV_CTL_EL0, x12
            isb
            msr DAIFClr, #2
            cbnz x0, Lidle
            adr x9, Lflags
            mrs x4, CNTVCT_EL0
            mrs x5, CNTFRQ_EL0
            add x4, x4, x5, lsl #2
        Lpoll:
            ldar x1, [x9]
            mov x2, #0x0101010101010101
            cmp x1, x2
            b.eq Lsuccess
            mrs x5, CNTVCT_EL0
            cmp x5, x4
            b.lo Lpoll
            b Lfailure
        Lidle:
            wfi
            b Lidle
            .balign 8
        Lflags:
            .quad 0
            .balign 2048
        Lvectors:
            .space 0x280
            ldr w16, [x11, #0x0c]
            cmp w16, #27
            b.ne Lfailure
            msr CNTV_CTL_EL0, xzr
            isb
            str w16, [x11, #0x10]
            stlrb w12, [x9]
            eret
            .space 0x800 - (. - Lvectors)
        """
        try bootGuest(guest, cpuCount: 8, message: "8 TIMER IRQS OK")
    }
}
