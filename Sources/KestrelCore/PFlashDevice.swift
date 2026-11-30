@preconcurrency import Darwin
import Foundation
import Hypervisor

public final class PFlashDevice {
    public static let bank0BaseIPA: UInt64 = 0x0000_0000
    public static let bank1BaseIPA: UInt64 = 0x0400_0000
    public static let bankSize: Int = 64 * 1024 * 1024

    public let codeFlashMMIO: any MMIODevice = CodeFlash()
    private let bank0Buffer: UnsafeMutableRawPointer
    private let bank1Buffer: UnsafeMutableRawPointer
    private let nvramURL: URL?
    private var isMapped = true

    public init(biosData: Data, nvramPath: String? = nil) throws {
        guard !biosData.isEmpty, biosData.count <= Self.bankSize else {
            throw HypervisorError.framework(code: hv_return_t(HV_BAD_ARGUMENT), context: "PFlash BIOS size")
        }

        let url = nvramPath.map { URL(fileURLWithPath: $0) }
        let nvramData = try url.map(Self.readNVRAM) ?? Data()
        let code = try Self.mapBank(
            at: Self.bank0BaseIPA, contents: biosData, flags: hv_memory_flags_t(HV_MEMORY_READ | HV_MEMORY_EXEC)
        )
        do {
            let variables = try Self.mapBank(
                at: Self.bank1BaseIPA, contents: nvramData,
                flags: hv_memory_flags_t(HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC)
            )
            do {
                if let url, nvramData.count < Self.bankSize {
                    try Self.writeNVRAM(variables, to: url)
                }
            } catch {
                Self.unmapBank(at: Self.bank1BaseIPA, buffer: variables)
                throw error
            }
            bank1Buffer = variables
        } catch {
            Self.unmapBank(at: Self.bank0BaseIPA, buffer: code)
            throw error
        }
        bank0Buffer = code
        nvramURL = url
    }

    public func flushNVRAM() throws {
        if let nvramURL {
            try Self.writeNVRAM(bank1Buffer, to: nvramURL)
        }
    }

    deinit {
        unmap()
        free(bank1Buffer)
        free(bank0Buffer)
    }

    func unmap() {
        guard isMapped else { return }
        isMapped = false
        _ = hv_vm_unmap(Self.bank1BaseIPA, Self.bankSize)
        _ = hv_vm_unmap(Self.bank0BaseIPA, Self.bankSize)
    }

    private static func mapBank(
        at ipa: UInt64, contents: Data, flags: hv_memory_flags_t
    ) throws(HypervisorError) -> UnsafeMutableRawPointer {
        // SAFETY: Darwin initializes vm_page_size at startup.
        let pageSize = Int(vm_page_size)
        var allocation: UnsafeMutableRawPointer?
        let result = posix_memalign(&allocation, pageSize, bankSize)
        guard result == 0, let buffer = allocation else {
            throw .memoryAllocationFailed(size: bankSize, code: result)
        }

        // SAFETY: buffer owns bankSize writable bytes, and each bank's contents fit.
        memset(buffer, 0, bankSize)
        _ = contents.copyBytes(to: UnsafeMutableRawBufferPointer(start: buffer, count: bankSize))
        do {
            try hvCheck(hv_vm_map(buffer, ipa, bankSize, flags), context: "hv_vm_map PFlash")
        } catch {
            free(buffer)
            throw error
        }
        return buffer
    }

    private static func unmapBank(at ipa: UInt64, buffer: UnsafeMutableRawPointer) {
        _ = hv_vm_unmap(ipa, bankSize)
        free(buffer)
    }

    private static func readNVRAM(from url: URL) throws -> Data {
        let file: FileHandle
        do {
            file = try FileHandle(forReadingFrom: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return Data()
        }
        defer { try? file.close() }
        return try file.read(upToCount: bankSize) ?? Data()
    }

    private static func writeNVRAM(_ buffer: UnsafeMutableRawPointer, to url: URL) throws {
        // SAFETY: The mapped bank owns bankSize bytes throughout the synchronous write.
        let data = Data(bytesNoCopy: buffer, count: bankSize, deallocator: .none)
        try data.write(to: url, options: .atomic)
    }

    private struct CodeFlash: MMIODevice {
        let baseAddress = PFlashDevice.bank0BaseIPA
        let size = UInt64(PFlashDevice.bankSize)

        func read(offset: UInt64, accessSize: Int) -> UInt64 { 0 }
        func write(offset: UInt64, accessSize: Int, value: UInt64) {}
    }
}
