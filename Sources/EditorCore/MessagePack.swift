import Foundation

/// A MessagePack value, as Neovim's RPC sends and receives them.
public enum MessagePackValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case binary(Data)
    case array([MessagePackValue])
    case map([(MessagePackValue, MessagePackValue)])
    /// Neovim sends buffers, windows and tabpages as ext types.
    case ext(Int8, Data)

    public static func == (lhs: MessagePackValue, rhs: MessagePackValue) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null): true
        case (.bool(let a), .bool(let b)): a == b
        case (.int(let a), .int(let b)): a == b
        case (.double(let a), .double(let b)): a == b
        case (.string(let a), .string(let b)): a == b
        case (.binary(let a), .binary(let b)): a == b
        case (.array(let a), .array(let b)): a == b
        case (.map(let a), .map(let b)): a.count == b.count && zip(a, b).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        case (.ext(let t1, let d1), .ext(let t2, let d2)): t1 == t2 && d1 == d2
        default: false
        }
    }

    public var intValue: Int? {
        if case .int(let value) = self { return Int(value) }
        return nil
    }

    public var stringValue: String? {
        switch self {
        case .string(let value): value
        case .binary(let data): String(decoding: data, as: UTF8.self)
        default: nil
        }
    }

    public var arrayValue: [MessagePackValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public subscript(key: String) -> MessagePackValue? {
        guard case .map(let pairs) = self else { return nil }
        return pairs.first { $0.0.stringValue == key }?.1
    }
}

extension MessagePackValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByArrayLiteral,
    ExpressibleByBooleanLiteral, ExpressibleByNilLiteral
{
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .int(Int64(value)) }
    public init(arrayLiteral elements: MessagePackValue...) { self = .array(elements) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(nilLiteral: ()) { self = .null }
}

public enum MessagePack {
    public static func encode(_ value: MessagePackValue) -> Data {
        var data = Data()
        encode(value, into: &data)
        return data
    }

    private static func encode(_ value: MessagePackValue, into data: inout Data) {
        func bigEndian<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
        }
        func header(_ count: Int, fix: UInt8?, fixLimit: Int, _ c8: UInt8?, _ c16: UInt8, _ c32: UInt8) {
            if let fix, count < fixLimit {
                data.append(fix | UInt8(count))
            } else if let c8, count <= 0xff {
                data.append(c8)
                data.append(UInt8(count))
            } else if count <= 0xffff {
                data.append(c16)
                bigEndian(UInt16(count))
            } else {
                data.append(c32)
                bigEndian(UInt32(count))
            }
        }
        switch value {
        case .null:
            data.append(0xc0)
        case .bool(let value):
            data.append(value ? 0xc3 : 0xc2)
        case .int(let value):
            if value >= 0 && value < 128 {
                data.append(UInt8(value))
            } else if value < 0 && value >= -32 {
                data.append(UInt8(bitPattern: Int8(value)))
            } else {
                data.append(0xd3)
                bigEndian(value)
            }
        case .double(let value):
            data.append(0xcb)
            bigEndian(value.bitPattern)
        case .string(let value):
            let bytes = Data(value.utf8)
            header(bytes.count, fix: 0xa0, fixLimit: 32, 0xd9, 0xda, 0xdb)
            data.append(bytes)
        case .binary(let bytes):
            header(bytes.count, fix: nil, fixLimit: 0, 0xc4, 0xc5, 0xc6)
            data.append(bytes)
        case .array(let values):
            header(values.count, fix: 0x90, fixLimit: 16, nil, 0xdc, 0xdd)
            for value in values { encode(value, into: &data) }
        case .map(let pairs):
            header(pairs.count, fix: 0x80, fixLimit: 16, nil, 0xde, 0xdf)
            for (key, value) in pairs {
                encode(key, into: &data)
                encode(value, into: &data)
            }
        case .ext(let type, let bytes):
            header(bytes.count, fix: nil, fixLimit: 0, 0xc7, 0xc8, 0xc9)
            data.append(UInt8(bitPattern: type))
            data.append(bytes)
        }
    }

    /// Decodes values from a stream of bytes as they arrive.
    public struct Decoder {
        private var buffer = Data()

        public init() {}

        /// Adds bytes and returns every value they complete.
        public mutating func feed(_ bytes: Data) throws -> [MessagePackValue] {
            buffer.append(bytes)
            var values: [MessagePackValue] = []
            var reader = Reader(bytes: buffer)
            while true {
                let start = reader.offset
                do {
                    values.append(try reader.value())
                } catch Reader.Failure.needMore {
                    reader.offset = start
                    break
                }
                if reader.offset == buffer.count { break }
            }
            buffer = Data(buffer.dropFirst(reader.offset))
            return values
        }
    }

    public enum DecodingError: Error {
        case invalidByte(UInt8)
    }

    private struct Reader {
        enum Failure: Error { case needMore }

        let bytes: [UInt8]
        var offset = 0

        init(bytes: Data) {
            self.bytes = [UInt8](bytes)
        }

        mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
            guard offset + count <= bytes.count else { throw Failure.needMore }
            defer { offset += count }
            return bytes[offset..<offset + count]
        }

        mutating func uint(_ size: Int) throws -> UInt64 {
            try take(size).reduce(0) { $0 << 8 | UInt64($1) }
        }

        mutating func data(_ count: Int) throws -> Data {
            Data(try take(count))
        }

        mutating func string(_ count: Int) throws -> MessagePackValue {
            .string(String(decoding: try take(count), as: UTF8.self))
        }

        mutating func array(_ count: Int) throws -> MessagePackValue {
            var values: [MessagePackValue] = []
            values.reserveCapacity(count)
            for _ in 0..<count { values.append(try value()) }
            return .array(values)
        }

        mutating func map(_ count: Int) throws -> MessagePackValue {
            var pairs: [(MessagePackValue, MessagePackValue)] = []
            for _ in 0..<count { pairs.append((try value(), try value())) }
            return .map(pairs)
        }

        mutating func ext(_ count: Int) throws -> MessagePackValue {
            let type = Int8(bitPattern: try take(1).first!)
            return .ext(type, try data(count))
        }

        mutating func value() throws -> MessagePackValue {
            let byte = try take(1).first!
            switch byte {
            case 0x00...0x7f: return .int(Int64(byte))
            case 0x80...0x8f: return try map(Int(byte & 0x0f))
            case 0x90...0x9f: return try array(Int(byte & 0x0f))
            case 0xa0...0xbf: return try string(Int(byte & 0x1f))
            case 0xc0: return .null
            case 0xc2: return .bool(false)
            case 0xc3: return .bool(true)
            case 0xc4: return .binary(try data(Int(try uint(1))))
            case 0xc5: return .binary(try data(Int(try uint(2))))
            case 0xc6: return .binary(try data(Int(try uint(4))))
            case 0xc7: return try ext(Int(try uint(1)))
            case 0xc8: return try ext(Int(try uint(2)))
            case 0xc9: return try ext(Int(try uint(4)))
            case 0xca: return .double(Double(Float(bitPattern: UInt32(try uint(4)))))
            case 0xcb: return .double(Double(bitPattern: try uint(8)))
            case 0xcc: return .int(Int64(try uint(1)))
            case 0xcd: return .int(Int64(try uint(2)))
            case 0xce: return .int(Int64(try uint(4)))
            case 0xcf: return .int(Int64(bitPattern: try uint(8)))
            case 0xd0: return .int(Int64(Int8(truncatingIfNeeded: try uint(1))))
            case 0xd1: return .int(Int64(Int16(truncatingIfNeeded: try uint(2))))
            case 0xd2: return .int(Int64(Int32(truncatingIfNeeded: try uint(4))))
            case 0xd3: return .int(Int64(bitPattern: try uint(8)))
            case 0xd4: return try ext(1)
            case 0xd5: return try ext(2)
            case 0xd6: return try ext(4)
            case 0xd7: return try ext(8)
            case 0xd8: return try ext(16)
            case 0xd9: return try string(Int(try uint(1)))
            case 0xda: return try string(Int(try uint(2)))
            case 0xdb: return try string(Int(try uint(4)))
            case 0xdc: return try array(Int(try uint(2)))
            case 0xdd: return try array(Int(try uint(4)))
            case 0xde: return try map(Int(try uint(2)))
            case 0xdf: return try map(Int(try uint(4)))
            case 0xe0...0xff: return .int(Int64(Int8(bitPattern: byte)))
            default: throw MessagePack.DecodingError.invalidByte(byte)
            }
        }
    }
}
