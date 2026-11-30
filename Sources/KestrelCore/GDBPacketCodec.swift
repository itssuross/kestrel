struct GDBPacketCodec {
    static func frame(_ payload: String) -> [UInt8] {
        var frame: [UInt8] = [0x24]
        for byte in payload.utf8 {
            switch byte {
            case 0x23, 0x24, 0x2A, 0x7D: frame.append(contentsOf: [0x7D, byte ^ 0x20])
            default: frame.append(byte)
            }
        }
        let checksum = frame.dropFirst().reduce(0, &+)
        frame.append(0x23)
        frame.append(contentsOf: GDBPacketCodec.encode([checksum]).utf8)
        return frame
    }

    enum Event {
        case ack, nak, interrupt, invalid, packet(String)
    }

    private enum State {
        case idle, payload, checksumHigh, checksumLow(UInt8)
    }

    let limit: Int
    private var state: State = .idle
    private var payload: [UInt8] = []

    init(limit: Int) { self.limit = limit }

    mutating func consume(_ byte: UInt8) -> Event? {
        if byte == 0x24 {
            payload.removeAll(keepingCapacity: true)
            state = .payload
            return nil
        }
        switch state {
        case .idle:
            switch byte {
            case 0x2B: return .ack
            case 0x2D: return .nak
            case 0x03: return .interrupt
            default: return nil
            }
        case .payload:
            if byte == 0x23 {
                state = .checksumHigh
            } else if payload.count < limit {
                payload.append(byte)
            } else {
                state = .idle
                return .invalid
            }
        case .checksumHigh:
            guard let digit = GDBPacketCodec.nibble(byte) else {
                state = .idle
                return .invalid
            }
            state = .checksumLow(digit)
        case let .checksumLow(high):
            state = .idle
            guard let low = GDBPacketCodec.nibble(byte), payload.reduce(0, &+) == (high << 4) | low else {
                return .invalid
            }
            var decoded: [UInt8] = []
            var escaped = false
            for value in payload {
                if escaped {
                    decoded.append(value ^ 0x20)
                    escaped = false
                } else if value == 0x7D {
                    escaped = true
                } else {
                    decoded.append(value)
                }
            }
            guard !escaped else { return .invalid }
            return .packet(String(decoding: decoded, as: UTF8.self))
        }
        return nil
    }
}

extension GDBPacketCodec {
    private static let digits = Array("0123456789abcdef".utf8)

    static func encode(_ bytes: some Sequence<UInt8>) -> String {
        var encoded: [UInt8] = []
        for byte in bytes {
            encoded.append(digits[Int(byte >> 4)])
            encoded.append(digits[Int(byte & 0xF)])
        }
        return String(decoding: encoded, as: UTF8.self)
    }

    static func decode(_ hex: Substring) -> [UInt8]? {
        var iterator = hex.utf8.makeIterator()
        var bytes: [UInt8] = []
        while let first = iterator.next() {
            guard let second = iterator.next(), let high = nibble(first), let low = nibble(second) else {
                return nil
            }
            bytes.append((high << 4) | low)
        }
        return bytes
    }

    static func nibble(_ digit: UInt8) -> UInt8? {
        switch digit {
        case 0x30...0x39: return digit - 0x30
        case 0x41...0x46: return digit - 0x41 + 10
        case 0x61...0x66: return digit - 0x61 + 10
        default: return nil
        }
    }
}
