import Darwin
import Foundation
import XCTest
@testable import KestrelCore

final class KestrelVirtIOTests: XCTestCase {
    func testVirtIOBlockReadWriteFlushAndIRQ() throws {
        if try runInSignedXCTest(method: String(#function.dropLast(2))) { return }
        var disk = Data(repeating: 0, count: 16 * 512)
        let boot = Data("BOOTSECT".utf8)
        disk.replaceSubrange(0..<boot.count, with: boot)
        let storage = MemoryBlockStorage(data: disk)
        let guest = VirtIOGuestPrograms.block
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
        backend.onFrameTransmitted = { [weak backend] frame in
            XCTAssertEqual(backend?.transmittedFrames, [ping])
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
        XCTAssertTrue(backend.transmittedFrames.isEmpty)
        let dtb = try vm.readGuestBytes(atIPA: vm.dtbIPA, count: 0x10000)
        XCTAssertNotNil(dtb.range(of: Data("virtio_mmio@a009000\0".utf8)))
    }

    func testVirtIORNGAndPL031RTC() throws {
        if try runInSignedXCTest(method: String(#function.dropLast(2))) { return }
        let guest = VirtIOGuestPrograms.rng
        try bootGuest(guest, cpuCount: 1, message: "RNG+RTC OK")
    }

    func testTransportRequiresResetAfterQueueFailure() {
        let queue = VirtQueue(queueNumMax: 64)
        let transport = VirtIOMMIOTransport(queues: [queue], features: VirtQueue.featureIndirectDesc)
        transport.write(offset: 0x038, value: 8)
        transport.write(offset: 0x044, value: 1)
        transport.signalUsed()
        transport.signalFailure()
        transport.write(offset: 0x070, value: 1)
        XCTAssertEqual(transport.read(offset: 0x070), 0x41)
        XCTAssertEqual(transport.read(offset: 0x060), 3)
        transport.write(offset: 0x064, value: 1)
        XCTAssertEqual(transport.read(offset: 0x060), 2)
        transport.write(offset: 0x070, value: 0)
        XCTAssertEqual(transport.read(offset: 0x070), 0)
        XCTAssertEqual(transport.read(offset: 0x060), 0)
        XCTAssertFalse(queue.ready)
    }

    func testLoopbackEvictsOldestFrames() {
        let backend = LoopbackNetworkBackend(maxCapturedFrames: 2)
        for byte: UInt8 in 1...3 { backend.sendFrame([byte]) }
        XCTAssertEqual(backend.transmittedFrames, [[2], [3]])
        backend.stop()
        XCTAssertTrue(backend.transmittedFrames.isEmpty)
    }
}
