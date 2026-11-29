@preconcurrency import Darwin
import Foundation
import Hypervisor

public final class GuestMemory {
    public static let defaultBaseIPA: UInt64 = 0x4000_0000
    public static let defaultKernelLoadIPA: UInt64 = 0x4008_0000

    public let baseIPA: UInt64
    public let size: Int
    private let buffer: UnsafeMutableRawPointer

    public init(size: Int, baseIPA: UInt64 = defaultBaseIPA) throws(HypervisorError) {
        // SAFETY: vm_page_size is initialized by Darwin at startup and only read here.
        let pageSize = Int(vm_page_size)
        let pageMask = pageSize - 1
        guard baseIPA.isMultiple(of: UInt64(pageSize)) else {
            throw .unalignedMemoryAddress(ipa: baseIPA, alignment: pageSize)
        }
        guard size > 0, size <= Int.max - pageMask else {
            throw .invalidMemorySize(size)
        }
        let alignedSize = (size + pageMask) & ~pageMask
        guard UInt64(alignedSize) <= UInt64.max - baseIPA else {
            throw .memoryOutOfBounds(ipa: baseIPA, count: alignedSize)
        }

        var allocation: UnsafeMutableRawPointer?
        let result = posix_memalign(&allocation, pageSize, alignedSize)
        guard result == 0, let buffer = allocation else {
            throw .memoryAllocationFailed(size: alignedSize, code: result)
        }

        // SAFETY: buffer owns alignedSize writable bytes and stays live until unmapping.
        memset(buffer, 0, alignedSize)
        do {
            let flags = hv_memory_flags_t(HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC)
            try hvCheck(hv_vm_map(buffer, baseIPA, alignedSize, flags), context: "hv_vm_map")
        } catch {
            free(buffer)
            throw error
        }

        self.baseIPA = baseIPA
        self.size = alignedSize
        self.buffer = buffer
    }

    deinit {
        _ = hv_vm_unmap(baseIPA, size)
        free(buffer)
    }

    public func write(data: Data, atIPA ipa: UInt64) throws(HypervisorError) {
        let offset = try checkedOffset(ipa: ipa, count: data.count)
        guard !data.isEmpty else { return }
        // SAFETY: checkedOffset bounds the entire destination range within buffer.
        let destination = UnsafeMutableRawBufferPointer(
            start: buffer.advanced(by: offset),
            count: data.count
        )
        _ = data.copyBytes(to: destination)
    }

    public func zeroBytes(atIPA ipa: UInt64, count: Int) throws(HypervisorError) {
        let offset = try checkedOffset(ipa: ipa, count: count)
        guard count != 0 else { return }
        // SAFETY: checkedOffset bounds the entire destination range within buffer.
        memset(buffer.advanced(by: offset), 0, count)
    }

    public func readBytes(atIPA ipa: UInt64, count: Int) throws(HypervisorError) -> Data {
        let offset = try checkedOffset(ipa: ipa, count: count)
        guard count != 0 else { return Data() }
        // SAFETY: checkedOffset bounds the entire source range within initialized RAM.
        return Data(bytes: buffer.advanced(by: offset), count: count)
    }

    private func readScalar<T: FixedWidthInteger>(atIPA ipa: UInt64) throws(HypervisorError) -> T {
        let offset = try checkedOffset(ipa: ipa, count: MemoryLayout<T>.size)
        // SAFETY: checkedOffset bounds the load, and DMA fields may be unaligned.
        return T(littleEndian: buffer.loadUnaligned(fromByteOffset: offset, as: T.self))
    }

    private func writeScalar<T: FixedWidthInteger>(_ value: T, atIPA ipa: UInt64) throws(HypervisorError) {
        let offset = try checkedOffset(ipa: ipa, count: MemoryLayout<T>.size)
        // SAFETY: storeBytes copies the checked byte range without requiring alignment.
        buffer.storeBytes(of: value.littleEndian, toByteOffset: offset, as: T.self)
    }

    public func readUInt16(atIPA ipa: UInt64) throws(HypervisorError) -> UInt16 {
        try readScalar(atIPA: ipa)
    }

    public func readUInt32(atIPA ipa: UInt64) throws(HypervisorError) -> UInt32 {
        try readScalar(atIPA: ipa)
    }

    public func readUInt64(atIPA ipa: UInt64) throws(HypervisorError) -> UInt64 {
        try readScalar(atIPA: ipa)
    }

    public func writeUInt16(_ value: UInt16, atIPA ipa: UInt64) throws(HypervisorError) {
        try writeScalar(value, atIPA: ipa)
    }

    public func writeUInt32(_ value: UInt32, atIPA ipa: UInt64) throws(HypervisorError) {
        try writeScalar(value, atIPA: ipa)
    }

    public func writeUInt64(_ value: UInt64, atIPA ipa: UInt64) throws(HypervisorError) {
        try writeScalar(value, atIPA: ipa)
    }

    func checkedOffset(ipa: UInt64, count: Int) throws(HypervisorError) -> Int {
        guard count >= 0, count <= size, ipa >= baseIPA, ipa - baseIPA <= UInt64(size - count) else {
            throw .memoryOutOfBounds(ipa: ipa, count: count)
        }
        return Int(ipa - baseIPA)
    }
}
