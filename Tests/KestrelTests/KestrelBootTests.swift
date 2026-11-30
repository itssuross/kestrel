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

    func testVirtIOBlockReadWriteFlushAndIRQ() throws {
        if try runInSignedXCTest(method: String(#function.dropLast(2))) { return }
        var disk = Data(repeating: 0, count: 16 * 512)
        let boot = Data("BOOTSECT".utf8)
        disk.replaceSubrange(0..<boot.count, with: boot)
        let storage = MemoryBlockStorage(data: disk)
        let guest = """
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
        try bootGuest(guest, cpuCount: 1, message: "VIRTIO BLK OK", blockStorage: storage)
        let sector = try storage.readSectors(startSector: 2, count: 1)
        XCTAssertEqual(sector.prefix(12), Data("KESTREL-BLK!".utf8))
    }

    func testIndirectVirtQueueAndMultiDriveVirtIOBlock() throws {
        if try runInSignedXCTest(method: String(#function.dropLast(2))) { return }

        let rwStorage = MemoryBlockStorage(data: Data(count: 8 * 512))
        let seed = Data("SEED-ISO-OK!".utf8)
        var roDisk = Data(count: 8 * 512)
        roDisk.replaceSubrange(0..<seed.count, with: seed)
        let roStorage = MemoryBlockStorage(data: roDisk, readOnly: true)
        let message = "INDIRECT+MULTIDRIVE OK"
        let guest = """
        Lstart:
            adr x0, Lvectors
            msr VBAR_EL1, x0
            isb
            mov x20, #0x08010000
            adr x21, LirqSeen
            mov x1, #0x08000000
            mov w0, #1
            str w0, [x1]
            mov w2, #((1 << 16) | (1 << 18))
            str w2, [x1, #0x104]
            mov w2, #0xf0
            str w2, [x20, #4]
            str w0, [x20]
            msr DAIFClr, #2

            mov x19, #0x0a000000
            adr x22, LwriteAvail
            adr x23, LwriteUsed
            adr x24, LwriteStatus
            mov w25, #48
            mov w26, #1
            mov w27, #0
            adr x28, LwriteDesc
            bl Lsubmit

            add x19, x19, #2, lsl #12
            adr x22, LreadAvail
            adr x23, LreadUsed
            adr x24, LreadStatus
            mov w25, #50
            mov w26, #513
            mov w27, #1
            adr x28, LreadDesc
            bl Lsubmit

            adr x1, LreadData
            adr x2, Lseed
            mov w3, #\(seed.count)
        Lcompare:
            ldrb w4, [x1], #1
            ldrb w5, [x2], #1
            cmp w4, w5
            b.ne Lfailure
            subs w3, w3, #1
            b.ne Lcompare
            b Lsuccess

        Lsubmit:
            str wzr, [x19, #0x70]
            mov w0, #1
            str w0, [x19, #0x70]
            mov w0, #3
            str w0, [x19, #0x70]
            str wzr, [x19, #0x14]
            ldr w0, [x19, #0x10]
            tbz w0, #28, Lfailure
            ubfx w0, w0, #5, #1
            cmp w0, w27
            b.ne Lfailure
            str wzr, [x19, #0x24]
            mov w0, #(1 << 28)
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
            mov w0, #1
            str w0, [x19, #0x38]
            str w28, [x19, #0x80]
            str w22, [x19, #0x90]
            str w23, [x19, #0xa0]
            str w0, [x19, #0x44]
            mov w1, #15
            str w1, [x19, #0x70]

            str wzr, [x21]
            dmb oshst
            strh w0, [x22, #2]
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
            cmp w0, #1
            b.ne Lfailure
            dmb oshld
            ldr w0, [x23, #4]
            cbnz w0, Lfailure
            ldr w0, [x23, #8]
            cmp w0, w26
            b.ne Lfailure
            ldrb w0, [x24]
            cbnz w0, Lfailure
            ret

            .balign 2048
        Lvectors:
            .space 0x280
            ldr w16, [x20, #0x0c]
            cmp w16, w25
            b.ne Lfailure
            ldr w17, [x19, #0x60]
            cmp w17, #1
            b.ne Lfailure
            str w17, [x19, #0x64]
            str w16, [x20, #0x10]
            str w16, [x21]
            eret
            .space 0x800 - (. - Lvectors)

        LwriteDesc:
            .quad 0x40080000 + (LwriteIndirect - Lstart)
            .long 48
            .short 4, 0
        LreadDesc:
            .quad 0x40080000 + (LreadIndirect - Lstart)
            .long 64
            .short 4, 0
        LwriteIndirect:
            .quad 0x40080000 + (LwriteHeader - Lstart)
            .long 16
            .short 1, 1
            .quad 0x40080000 + (LwriteData - Lstart)
            .long 512
            .short 1, 2
            .quad 0x40080000 + (LwriteStatus - Lstart)
            .long 1
            .short 2, 0
        LreadIndirect:
            .quad 0x40080000 + (LreadHeader - Lstart)
            .long 8
            .short 1, 1
            .quad 0x40080000 + (LreadHeader - Lstart) + 8
            .long 8
            .short 1, 2
            .quad 0x40080000 + (LreadData - Lstart)
            .long 8
            .short 3, 3
            .quad 0x40080000 + (LreadData - Lstart) + 8
            .long 505
            .short 2, 0
        LwriteAvail:
            .short 0, 0, 0
        LreadAvail:
            .short 0, 0, 0
        LwriteUsed:
            .space 12
        LreadUsed:
            .space 12
        LirqSeen:
            .long 0
            .balign 8
        LwriteHeader:
            .long 1, 0
            .quad 1
        LreadHeader:
            .long 0, 0
            .quad 0
        LwriteData:
            .ascii "INDIRECT-VQ-OK!"
            .space 512 - (. - LwriteData)
        LwriteStatus:
            .byte 0xff
        LreadData:
            .fill 512, 1, 0xff
        LreadStatus:
            .byte 0xff
        Lseed:
            .ascii "SEED-ISO-OK!"
            .balign 4
        """
        let capture = UARTCapture()
        let vm = try VirtualMachine(
            ramSizeBytes: 64 * 1024 * 1024, blockStorages: [rwStorage, roStorage], uartSink: capture.append
        )
        try vm.loadKernel(assembleGuest(guest, message: message))
        XCTAssertEqual(try vm.run(), .systemOff)
        XCTAssertEqual(capture.text, message + "\n")
        let marker = Data("INDIRECT-VQ-OK!".utf8)
        let sector = try rwStorage.readSectors(startSector: 1, count: 1)
        XCTAssertEqual(sector.prefix(marker.count), marker)

        let dtb = try vm.readGuestBytes(atIPA: vm.dtbIPA, count: 0x10000)
        for node in ["virtio_mmio@a000000", "virtio_mmio@a001000", "virtio_mmio@a002000"] {
            XCTAssertNotNil(dtb.range(of: Data((node + "\0").utf8)), node)
        }
    }

    func testVirtIONetDualQueueTXRXIndirectAndSPI25IRQ() throws {
        if try runInSignedXCTest(method: String(#function.dropLast(2))) { return }

        let mac = try XCTUnwrap(MACAddress(parsing: "52:54:00:12:34:56"))
        let peer: [UInt8] = [0x02, 0, 0, 0, 0, 1]
        let etherType: [UInt8] = [0x88, 0xb5]
        let ping = peer + mac.array + etherType + Array("PING-ETH".utf8)
        let pong = mac.array + peer + etherType + Array("PONG-ETH".utf8)
        let configBytes = (mac.array + [1, 0]).map { String($0) }.joined(separator: ", ")
        let pingBytes = ping.map { String($0) }.joined(separator: ", ")
        let pongBytes = pong.map { String($0) }.joined(separator: ", ")
        let backend = LoopbackNetworkBackend(macAddress: mac)
        backend.onFrameTransmitted = { frame in
            XCTAssertEqual(frame, ping)
            return pong
        }

        let message = "VIRTIO NET OK"
        let guest = """
        Lstart:
            mov x19, #0x0a000000
            add x19, x19, #9, lsl #12
            ldr w0, [x19]
            movz w1, #0x6976
            movk w1, #0x7472, lsl #16
            cmp w0, w1
            b.ne Lfailure
            ldr w0, [x19, #4]
            cmp w0, #2
            b.ne Lfailure
            ldr w0, [x19, #8]
            cmp w0, #1
            b.ne Lfailure

            add x2, x19, #0x100
            adr x3, LmacConfig
            ldr x0, [x2]
            ldr x1, [x3]
            cmp x0, x1
            b.ne Lfailure
            ldr w0, [x2]
            ldr w1, [x3]
            cmp w0, w1
            b.ne Lfailure
            ldrh w0, [x2, #6]
            cmp w0, #1
            b.ne Lfailure
            mov w4, #6
        LcheckMAC:
            ldrb w0, [x2]
            add x2, x2, #1
            ldrb w1, [x3], #1
            cmp w0, w1
            b.ne Lfailure
            subs w4, w4, #1
            b.ne LcheckMAC

            str wzr, [x19, #0x70]
            mov w0, #1
            str w0, [x19, #0x70]
            mov w0, #3
            str w0, [x19, #0x70]
            str wzr, [x19, #0x14]
            ldr w0, [x19, #0x10]
            movz w1, #0x20
            movk w1, #0x1001, lsl #16
            cmp w0, w1
            b.ne Lfailure
            str wzr, [x19, #0x24]
            str w1, [x19, #0x20]
            mov w0, #1
            str w0, [x19, #0x14]
            ldr w1, [x19, #0x10]
            cmp w1, w0
            b.ne Lfailure
            str w0, [x19, #0x24]
            str w0, [x19, #0x20]
            mov w0, #11
            str w0, [x19, #0x70]
            ldr w1, [x19, #0x70]
            cmp w1, w0
            b.ne Lfailure

            adr x23, LrxAvail
            adr x24, LrxUsed
            adr x25, LtxAvail
            adr x26, LtxUsed

            mov w0, #0
            mov w1, #2
            adr x2, LrxDesc
            mov x3, x23
            mov x4, x24
            bl LconfigureQueue

            mov w0, #1
            mov w1, #1
            adr x2, LtxDesc
            mov x3, x25
            mov x4, x26
            bl LconfigureQueue

            adr x0, Lvectors
            msr VBAR_EL1, x0
            isb
            mov x20, #0x08010000
            adr x21, LirqSeen
            mov x1, #0x08000000
            mov w0, #1
            str w0, [x1]
            mov w2, #(1 << 25)
            str w2, [x1, #0x104]
            mov w2, #0xf0
            str w2, [x20, #4]
            str w0, [x20]
            msr DAIFClr, #2

            mov w0, #15
            str w0, [x19, #0x70]
            mov w0, #1
            dmb oshst
            strh w0, [x23, #2]
            dsb oshst
            str wzr, [x19, #0x50]
            strh w0, [x25, #2]
            dsb oshst
            str w0, [x19, #0x50]

            mov w1, #0x100000
        LwaitIRQ:
            ldr w0, [x21]
            cmp w0, #57
            b.eq LcheckRings
            subs w1, w1, #1
            b.ne LwaitIRQ
            b Lfailure
        LcheckRings:
            ldrh w0, [x24, #2]
            cmp w0, #1
            b.ne Lfailure
            ldrh w0, [x26, #2]
            cmp w0, #1
            b.ne Lfailure
            dmb oshld
            ldr w0, [x24, #4]
            cbnz w0, Lfailure
            ldr w0, [x24, #8]
            cmp w0, #\(12 + pong.count)
            b.ne Lfailure
            ldr w0, [x26, #4]
            cbnz w0, Lfailure
            ldr w0, [x26, #8]
            cbnz w0, Lfailure

            adr x2, LrxHeader
            ldr x0, [x2]
            cbnz x0, Lfailure
            ldr w0, [x2, #8]
            cmp w0, #0x10000
            b.ne Lfailure
            adr x2, LrxFrame
            adr x3, LexpectedFrame
            mov w4, #\(pong.count)
        LcheckFrame:
            ldrb w0, [x2], #1
            ldrb w1, [x3], #1
            cmp w0, w1
            b.ne Lfailure
            subs w4, w4, #1
            b.ne LcheckFrame
            b Lsuccess

        LconfigureQueue:
            str w0, [x19, #0x30]
            ldr w5, [x19, #0x34]
            cmp w5, #256
            b.ne Lfailure
            str w1, [x19, #0x38]
            str w2, [x19, #0x80]
            str w3, [x19, #0x90]
            str w4, [x19, #0xa0]
            mov w5, #1
            str w5, [x19, #0x44]
            ret

            .balign 2048
        Lvectors:
            .space 0x280
            ldr w16, [x20, #0x0c]
            cmp w16, #57
            b.ne Lfailure
            ldr w17, [x19, #0x60]
            cmp w17, #1
            b.ne Lfailure
            str w17, [x19, #0x64]
            str w16, [x20, #0x10]
            str w16, [x21]
            eret
            .space 0x800 - (. - Lvectors)

        LrxDesc:
            .quad 0x40080000 + (LrxHeader - Lstart)
            .long 12
            .short 3, 1
            .quad 0x40080000 + (LrxFrame - Lstart)
            .long 64
            .short 2, 0
        LtxDesc:
            .quad 0x40080000 + (LtxIndirect - Lstart)
            .long 32
            .short 4, 0
        LtxIndirect:
            .quad 0x40080000 + (LtxHeader - Lstart)
            .long 12
            .short 1, 1
            .quad 0x40080000 + (LtxFrame - Lstart)
            .long \(ping.count)
            .short 0, 0
        LrxAvail:
            .short 0, 0, 0, 0
        LtxAvail:
            .short 0, 0, 0
            .balign 4
        LrxUsed:
            .space 20
        LtxUsed:
            .space 12
        LirqSeen:
            .long 0
            .balign 8
        LmacConfig:
            .byte \(configBytes)
        LrxHeader:
            .fill 12, 1, 0xff
        LrxFrame:
            .fill 64, 1, 0xff
        LtxHeader:
            .space 12
        LtxFrame:
            .byte \(pingBytes)
        LexpectedFrame:
            .byte \(pongBytes)
            .balign 4
        """

        let capture = UARTCapture()
        let vm = try VirtualMachine(networkBackend: backend, uartSink: capture.append)
        try vm.loadKernel(assembleGuest(guest, message: message))
        XCTAssertEqual(try vm.run(), .systemOff)
        XCTAssertEqual(capture.text, message + "\n")
        XCTAssertEqual(backend.transmittedFrames.count, 1)
        let dtb = try vm.readGuestBytes(atIPA: vm.dtbIPA, count: 0x10000)
        XCTAssertNotNil(dtb.range(of: Data("virtio_mmio@a009000\0".utf8)))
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

    func testVirtIORNGAndPL031RTC() throws {
        if try runInSignedXCTest(method: String(#function.dropLast(2))) { return }
        let guest = """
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
        try bootGuest(guest, cpuCount: 1, message: "RNG+RTC OK")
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

    func testGDBStubSoftwareBreakpointSingleStepAndMemoryInspection() throws {
        if try runInSignedXCTest(method: String(#function.dropLast(2))) { return }

        let instructions: [UInt32] = [
            0xD280_0544, 0x9100_0484, 0x9100_0884, 0xF100_B49F, 0x5400_0161,
            0xD2A1_2001, 0x1000_0182, 0x3840_1443, 0x3400_0063, 0x3900_0023, 0x17FF_FFFD,
            0xD280_0100, 0xF2B0_8000, 0xD400_0002, 0xD503_201F,
            0xD280_0120, 0xF2B0_8000, 0xD400_0002,
        ]
        let message = "GDB STEP OK\n"
        var image = Data()
        for instruction in instructions {
            appendLittleEndian(instruction, to: &image)
        }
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

    private func bootGuest(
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

    private func assembleGuest(_ program: String, message: String) throws -> Data {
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

private final class RSPTestClient {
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
