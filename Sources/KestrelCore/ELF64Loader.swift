import Foundation
import Hypervisor

public enum KernelFormat: String, Sendable {
    case elf64
    case rawBinary
    case linuxImage
}

public struct LoadedKernelImage: Sendable {
    public let entryPoint: UInt64
    public let format: KernelFormat
    public let endIPA: UInt64

    public init(entryPoint: UInt64, format: KernelFormat, endIPA: UInt64 = 0) {
        self.entryPoint = entryPoint
        self.format = format
        self.endIPA = endIPA
    }
}

public enum ELF64Loader {
    public static func isELF64(_ data: Data) -> Bool {
        data.count >= 64 && data.starts(with: [0x7F, 0x45, 0x4C, 0x46])
    }

    public static func load(
        _ image: Data,
        into memory: GuestMemory,
        rawLoadIPA: UInt64 = GuestMemory.defaultKernelLoadIPA
    ) throws -> LoadedKernelImage {
        try load(
            image,
            into: memory,
            rawLoadIPA: rawLoadIPA,
            upperBoundIPA: memory.baseIPA + UInt64(memory.size)
        )
    }

    static func load(
        _ image: Data,
        into memory: GuestMemory,
        rawLoadIPA: UInt64,
        upperBoundIPA: UInt64
    ) throws -> LoadedKernelImage {
        guard isELF64(image) else {
            try checkGuestRange(
                ipa: rawLoadIPA, size: UInt64(image.count),
                baseIPA: memory.baseIPA, upperBoundIPA: upperBoundIPA
            )
            try memory.write(data: image, atIPA: rawLoadIPA)
            return LoadedKernelImage(
                entryPoint: rawLoadIPA, format: .rawBinary, endIPA: rawLoadIPA + UInt64(image.count)
            )
        }

        let (entryPoint, segments) = try image.withUnsafeBytes {
            try parse($0, baseIPA: memory.baseIPA, upperBoundIPA: upperBoundIPA)
        }
        var endIPA: UInt64 = 0
        for segment in segments {
            if !segment.fileRange.isEmpty {
                let start = image.startIndex + segment.fileRange.lowerBound
                let end = image.startIndex + segment.fileRange.upperBound
                try memory.write(data: image[start..<end], atIPA: segment.ipa)
            }
            let zeroIPA = segment.ipa + UInt64(segment.fileRange.count)
            if segment.zeroCount > 0 {
                try memory.zeroBytes(atIPA: zeroIPA, count: segment.zeroCount)
            }
            endIPA = max(endIPA, zeroIPA + UInt64(segment.zeroCount))
        }
        return LoadedKernelImage(entryPoint: entryPoint, format: .elf64, endIPA: endIPA)
    }

    private static func parse(
        _ bytes: UnsafeRawBufferPointer,
        baseIPA: UInt64,
        upperBoundIPA: UInt64
    ) throws -> (UInt64, [Segment]) {
        func read<T: FixedWidthInteger>(_ offset: Int, as type: T.Type) -> T {
            // SAFETY: Offsets are within the validated ELF header or a validated program header.
            T(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: type))
        }

        guard bytes[4] == 2, bytes[5] == 1, read(18, as: UInt16.self) == 0x00B7 else {
            throw LoadError.unsupportedELF
        }
        let entryPoint = read(24, as: UInt64.self)
        let tableOffset = read(32, as: UInt64.self)
        let headerSize = Int(read(54, as: UInt16.self))
        let headerCount = Int(read(56, as: UInt16.self))
        let imageSize = UInt64(bytes.count)
        guard headerSize >= 56, tableOffset <= imageSize,
              UInt64(headerSize * headerCount) <= imageSize - tableOffset else {
            throw LoadError.invalidProgramHeaderTable
        }

        var segments: [Segment] = []
        for index in 0..<headerCount {
            let header = Int(tableOffset) + index * headerSize
            guard read(header, as: UInt32.self) == 1 else { continue }
            let memorySize = read(header + 40, as: UInt64.self)
            guard memorySize > 0 else { continue }
            let fileOffset = read(header + 8, as: UInt64.self)
            let fileSize = read(header + 32, as: UInt64.self)
            guard fileSize <= memorySize, fileOffset <= imageSize,
                  fileSize <= imageSize - fileOffset else {
                throw LoadError.invalidFileRange(segment: index)
            }
            let physicalAddress = read(header + 24, as: UInt64.self)
            let ipa = physicalAddress == 0 ? read(header + 16, as: UInt64.self) : physicalAddress
            try checkGuestRange(ipa: ipa, size: memorySize, baseIPA: baseIPA, upperBoundIPA: upperBoundIPA)
            segments.append(Segment(
                ipa: ipa,
                fileRange: Int(fileOffset)..<Int(fileOffset + fileSize),
                zeroCount: Int(memorySize - fileSize)
            ))
        }
        guard !segments.isEmpty else {
            throw HypervisorError.framework(code: hv_return_t(HV_BAD_ARGUMENT), context: "ELF has no loadable segments")
        }
        guard segments.contains(where: { segment in
            let size = UInt64(segment.fileRange.count + segment.zeroCount)
            return (segment.ipa..<(segment.ipa + size)).contains(entryPoint)
        }) else {
            throw HypervisorError.memoryOutOfBounds(ipa: entryPoint, count: 1)
        }
        return (entryPoint, segments)
    }

    private static func checkGuestRange(
        ipa: UInt64,
        size: UInt64,
        baseIPA: UInt64,
        upperBoundIPA: UInt64
    ) throws {
        guard ipa >= baseIPA, ipa <= upperBoundIPA, size <= upperBoundIPA - ipa else {
            throw HypervisorError.memoryOutOfBounds(ipa: ipa, count: Int(clamping: size))
        }
    }

    private struct Segment {
        let ipa: UInt64
        let fileRange: Range<Int>
        let zeroCount: Int
    }

    private enum LoadError: Error, CustomStringConvertible {
        case unsupportedELF
        case invalidProgramHeaderTable
        case invalidFileRange(segment: Int)

        var description: String {
            switch self {
            case .unsupportedELF: "Expected a little-endian AArch64 ELF64 image"
            case .invalidProgramHeaderTable: "Invalid ELF64 program header table"
            case let .invalidFileRange(segment): "Invalid file range for ELF64 segment \(segment)"
            }
        }
    }
}
