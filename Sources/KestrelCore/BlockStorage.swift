import Darwin
import Foundation

public protocol BlockStorage: AnyObject, Sendable {
    var sectorSize: Int { get }
    var sectorCount: UInt64 { get }
    var isReadOnly: Bool { get }

    func readSectors(startSector: UInt64, count: Int) throws -> Data
    func writeSectors(startSector: UInt64, data: Data) throws
    func flush() throws
}

extension BlockStorage {
    public var sectorSize: Int { 512 }

    fileprivate func byteRange(startSector: UInt64, count: Int) throws -> Range<Int> {
        guard count >= 0, startSector <= sectorCount, UInt64(count) <= sectorCount - startSector else {
            throw POSIXError(.EINVAL)
        }
        let start = Int(startSector) * sectorSize
        return start..<(start + count * sectorSize)
    }

    fileprivate func writeRange(startSector: UInt64, data: Data) throws -> Range<Int> {
        guard !isReadOnly else { throw POSIXError(.EROFS) }
        guard data.count.isMultiple(of: sectorSize) else { throw POSIXError(.EINVAL) }
        return try byteRange(startSector: startSector, count: data.count / sectorSize)
    }
}

public final class MemoryBlockStorage: BlockStorage, @unchecked Sendable {
    public let sectorCount: UInt64
    public let isReadOnly: Bool
    private let lock = NSLock()
    private var bytes: Data

    public init(data: Data, readOnly: Bool = false) {
        bytes = Data(data)
        sectorCount = UInt64(data.count / 512)
        isReadOnly = readOnly
    }

    public func readSectors(startSector: UInt64, count: Int) throws -> Data {
        let range = try byteRange(startSector: startSector, count: count)
        return lock.withLock { bytes.subdata(in: range) }
    }

    public func writeSectors(startSector: UInt64, data: Data) throws {
        let range = try writeRange(startSector: startSector, data: data)
        lock.withLock { bytes.replaceSubrange(range, with: data) }
    }

    public func flush() {
        lock.withLock {}
    }
}

public final class FileBlockStorage: BlockStorage, @unchecked Sendable {
    public let sectorCount: UInt64
    public let isReadOnly: Bool
    private let fd: Int32
    private let lock = NSLock()

    public init(path: String, readOnly: Bool = false) throws {
        let fd = open(path, (readOnly ? O_RDONLY : O_RDWR) | O_CLOEXEC)
        guard fd >= 0 else { throw Self.fileError() }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            let error = Self.fileError()
            close(fd)
            throw error
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else {
            close(fd)
            throw POSIXError(.EINVAL)
        }
        self.fd = fd
        sectorCount = UInt64(info.st_size / 512)
        isReadOnly = readOnly
    }

    deinit { close(fd) }

    public func readSectors(startSector: UInt64, count: Int) throws -> Data {
        let range = try byteRange(startSector: startSector, count: count)
        var data = Data(count: range.count)
        try lock.withLock {
            try data.withUnsafeMutableBytes { buffer in
                try transfer(range) { position, size, offset in
                    // SAFETY: transfer confines each nonempty read to buffer.
                    pread(fd, buffer.baseAddress!.advanced(by: position), size, offset)
                }
            }
        }
        return data
    }

    public func writeSectors(startSector: UInt64, data: Data) throws {
        let range = try writeRange(startSector: startSector, data: data)
        try lock.withLock {
            try data.withUnsafeBytes { buffer in
                try transfer(range) { position, size, offset in
                    // SAFETY: transfer confines each nonempty write to buffer.
                    pwrite(fd, buffer.baseAddress!.advanced(by: position), size, offset)
                }
            }
        }
    }

    public func flush() throws {
        try lock.withLock {
            while fsync(fd) != 0 {
                if errno != EINTR { throw Self.fileError() }
            }
        }
    }

    private func transfer(_ range: Range<Int>, operation: (Int, Int, off_t) -> Int) throws {
        var position = 0
        while position < range.count {
            let size = min(range.count - position, Int(Int32.max))
            let result = operation(position, size, off_t(range.lowerBound + position))
            if result < 0 && errno == EINTR { continue }
            guard result >= 0 else { throw Self.fileError() }
            guard result > 0 else { throw POSIXError(.EIO) }
            position += result
        }
    }

    private static func fileError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
