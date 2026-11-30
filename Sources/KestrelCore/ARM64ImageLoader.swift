import Foundation
import Hypervisor

public enum ARM64ImageLoader {
    public static let linuxMagic: UInt32 = 0x644d_5241

    public static func isLinuxImage(_ data: Data) -> Bool {
        guard data.count >= 64 else { return false }
        return data.withUnsafeBytes { bytes in
            // SAFETY: The validated header includes the four-byte magic at offset 0x38.
            UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 0x38, as: UInt32.self)) == linuxMagic
        }
    }

    public static func load(
        _ image: Data,
        into memory: GuestMemory,
        rawLoadIPA: UInt64 = GuestMemory.defaultKernelLoadIPA
    ) throws -> LoadedKernelImage {
        try load(
            image, into: memory, rawLoadIPA: rawLoadIPA,
            upperBoundIPA: memory.baseIPA + UInt64(memory.size)
        )
    }

    static func load(
        _ image: Data,
        into memory: GuestMemory,
        rawLoadIPA: UInt64,
        upperBoundIPA: UInt64
    ) throws -> LoadedKernelImage {
        guard !ELF64Loader.isELF64(image), isLinuxImage(image) else {
            return try ELF64Loader.load(
                image, into: memory, rawLoadIPA: rawLoadIPA, upperBoundIPA: upperBoundIPA
            )
        }

        let (textOffset, imageSize, flags) = image.withUnsafeBytes { bytes in
            // SAFETY: isLinuxImage validated the 64-byte header before these loads.
            (
                UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: 0x08, as: UInt64.self)),
                UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: 0x10, as: UInt64.self)),
                UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: 0x18, as: UInt64.self))
            )
        }
        guard flags & 1 == 0 else {
            throw HypervisorError.framework(code: hv_return_t(HV_UNSUPPORTED), context: "Loading a big-endian ARM64 Image")
        }

        let effectiveOffset = textOffset > 0 ? textOffset : 0x80000
        let (loadIPA, overflow) = memory.baseIPA.addingReportingOverflow(effectiveOffset)
        let byteCount = UInt64(image.count)
        let footprint = max(imageSize, byteCount)
        guard !overflow, loadIPA <= upperBoundIPA, footprint <= upperBoundIPA - loadIPA else {
            throw HypervisorError.memoryOutOfBounds(ipa: overflow ? UInt64.max : loadIPA, count: Int(clamping: footprint))
        }
        try memory.write(data: image, atIPA: loadIPA)
        if imageSize > byteCount {
            try memory.zeroBytes(atIPA: loadIPA + byteCount, count: Int(imageSize - byteCount))
        }
        return LoadedKernelImage(entryPoint: loadIPA, format: .linuxImage, endIPA: loadIPA + footprint)
    }
}
