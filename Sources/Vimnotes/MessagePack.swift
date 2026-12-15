import CoreFoundation
import Foundation

/// The MessagePack types used by Neovim's public RPC protocol.
enum MessagePack {
    enum Failure: LocalizedError {
        case incomplete
        case invalid(String)

        var errorDescription: String? {
            switch self {
            case .incomplete: return "Incomplete MessagePack frame."
            case .invalid(let reason): return "Invalid MessagePack frame: \(reason)"
            }
        }
    }

    static func encode(_ value: Any) throws -> Data {
        var output = Data()
        try write(value, to: &output)
        return output
    }

    private static func append<T: FixedWidthInteger>(_ number: T, to output: inout Data) {
        var bigEndian = number.bigEndian
        withUnsafeBytes(of: &bigEndian) { output.append(contentsOf: $0) }
    }

    private static func writeUnsigned(_ number: UInt64, to output: inout Data) {
        switch number {
        case 0...127: output.append(UInt8(number))
        case 128...255: output.append(0xcc); output.append(UInt8(number))
        case 256...0xffff: output.append(0xcd); append(UInt16(number), to: &output)
        case 0x10000...0xffff_ffff: output.append(0xce); append(UInt32(number), to: &output)
        default: output.append(0xcf); append(number, to: &output)
        }
    }

    private static func writeLength(_ length: Int, fixed: (base: UInt8, limit: Int)?,
                                    byte: UInt8?, short: UInt8, long: UInt8, to output: inout Data) throws {
        if let fixed, length < fixed.limit {
            output.append(fixed.base | UInt8(length))
        } else if let byte, length <= 255 {
            output.append(byte)
            output.append(UInt8(length))
        } else if length <= 0xffff {
            output.append(short)
            append(UInt16(length), to: &output)
        } else if let count = UInt32(exactly: length) {
            output.append(long)
            append(count, to: &output)
        } else {
            throw Failure.invalid("value exceeds MessagePack length limit")
        }
    }

    private static func write(_ value: Any, to output: inout Data) throws {
        switch value {
        case is NSNull:
            output.append(0xc0)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                output.append(number.boolValue ? 0xc3 : 0xc2)
            } else if ["f", "d"].contains(String(cString: number.objCType)) {
                output.append(0xcb)
                append(number.doubleValue.bitPattern, to: &output)
            } else if number.compare(0) != .orderedAscending {
                writeUnsigned(number.uint64Value, to: &output)
            } else {
                let signed = number.int64Value
                switch signed {
                case -32...(-1): output.append(UInt8(bitPattern: Int8(signed)))
                case -128...(-33): output.append(0xd0); append(Int8(signed), to: &output)
                case -32768...(-129): output.append(0xd1); append(Int16(signed), to: &output)
                case -2147483648...(-32769): output.append(0xd2); append(Int32(signed), to: &output)
                default: output.append(0xd3); append(signed, to: &output)
                }
            }
        case let string as String:
            try writeLength(string.utf8.count, fixed: (0xa0, 32), byte: 0xd9, short: 0xda, long: 0xdb, to: &output)
            output.append(contentsOf: string.utf8)
        case let data as Data:
            try writeLength(data.count, fixed: nil, byte: 0xc4, short: 0xc5, long: 0xc6, to: &output)
            output.append(data)
        case let array as [Any]:
            try writeLength(array.count, fixed: (0x90, 16), byte: nil, short: 0xdc, long: 0xdd, to: &output)
            for item in array { try write(item, to: &output) }
        case let dict as [String: Any]:
            try writeLength(dict.count, fixed: (0x80, 16), byte: nil, short: 0xde, long: 0xdf, to: &output)
            for (key, item) in dict {
                try write(key, to: &output)
                try write(item, to: &output)
            }
        default:
            throw Failure.invalid("cannot encode \(type(of: value))")
        }
    }

    struct Decoder {
        /// Completed children of unfinished collections survive a pipe read.
        /// This avoids decoding the beginning of a large redraw on every chunk.
        private struct Collection {
            var remaining: Int
            let isMap: Bool
            var elements: [Any] = []
            var entries: [String: Any] = [:]
            var key: String?

            mutating func accept(_ value: Any) throws {
                if !isMap {
                    elements.append(value)
                } else if let key {
                    entries[key] = value
                    self.key = nil
                } else {
                    guard let key = value as? String else {
                        throw Failure.invalid("expected dictionary key to be a string")
                    }
                    self.key = key
                }
                remaining -= 1
            }

            var value: Any {
                if isMap { return entries }
                return elements
            }
        }

        private var bytes = Data()
        private var offset = 0
        private var stack: [Collection] = []

        mutating func append(_ data: Data) {
            if offset > 0 {
                bytes = Data(bytes[offset...])
                offset = 0
            }
            bytes.append(data)
        }

        /// Returns nil if the next RPC frame straddles reads. NSNull represents wire nil.
        mutating func next() throws -> Any? {
            while offset < bytes.count {
                let start = offset
                do {
                    guard var value = try readValue() else { continue }
                    while let index = stack.indices.last {
                        try stack[index].accept(value)
                        if stack[index].remaining > 0 { break }
                        value = stack.removeLast().value
                    }
                    if stack.isEmpty { return value }
                } catch Failure.incomplete {
                    // Only the unfinished scalar or length prefix needs another read.
                    offset = start
                    return nil
                }
            }
            return nil
        }

        private mutating func integer<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
            let width = MemoryLayout<T>.size
            guard width <= bytes.count - offset else { throw Failure.incomplete }
            let value = bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: type) }
            offset += width
            return T(bigEndian: value)
        }

        private mutating func slice(_ length: Int) throws -> Data {
            guard length <= bytes.count - offset else { throw Failure.incomplete }
            defer { offset += length }
            return bytes.subdata(in: offset..<(offset + length))
        }

        private mutating func string(_ length: Int) throws -> String {
            guard length <= bytes.count - offset else { throw Failure.incomplete }
            defer { offset += length }
            return String(decoding: bytes[offset..<(offset + length)], as: UTF8.self)
        }

        private mutating func collection(_ count: Int, isMap: Bool) -> Any? {
            if count == 0 {
                if isMap { return [String: Any]() }
                return [Any]()
            }
            var container = Collection(remaining: isMap ? count * 2 : count, isMap: isMap)
            // Only reserve children for which at least a tag is already buffered.
            let capacity = min(count, (bytes.count - offset) / (isMap ? 2 : 1), 1024)
            if isMap { container.entries.reserveCapacity(capacity) }
            else { container.elements.reserveCapacity(capacity) }
            stack.append(container)
            return nil
        }

        private mutating func handle(_ length: Int) throws -> Any {
            // Buffer, window, and tabpage handles encode a MessagePack integer in the ext payload.
            _ = try integer(UInt8.self)
            var payload = Decoder()
            payload.append(try slice(length))
            guard let id = try payload.next() as? Int else { throw Failure.invalid("invalid Neovim handle") }
            return id
        }

        private mutating func readValue() throws -> Any? {
            guard stack.count < 256 else { throw Failure.invalid("object nesting exceeds 256") }
            let tag = try integer(UInt8.self)
            switch tag {
            case 0x00...0x7f: return Int(tag)
            case 0x80...0x8f: return collection(Int(tag & 0x0f), isMap: true)
            case 0x90...0x9f: return collection(Int(tag & 0x0f), isMap: false)
            case 0xa0...0xbf: return try string(Int(tag & 0x1f))
            case 0xc0: return NSNull()
            case 0xc2: return false
            case 0xc3: return true
            case 0xc4: return try slice(Int(integer(UInt8.self)))
            case 0xc5: return try slice(Int(integer(UInt16.self)))
            case 0xc6: return try slice(Int(integer(UInt32.self)))
            case 0xc7: return try handle(Int(integer(UInt8.self)))
            case 0xc8: return try handle(Int(integer(UInt16.self)))
            case 0xc9: return try handle(Int(integer(UInt32.self)))
            case 0xca: return Double(Float(bitPattern: try integer(UInt32.self)))
            case 0xcb: return Double(bitPattern: try integer(UInt64.self))
            case 0xcc: return Int(try integer(UInt8.self))
            case 0xcd: return Int(try integer(UInt16.self))
            case 0xce: return Int(try integer(UInt32.self))
            case 0xcf:
                let n = try integer(UInt64.self)
                if let signed = Int(exactly: n) { return signed }
                return n
            case 0xd0: return Int(try integer(Int8.self))
            case 0xd1: return Int(try integer(Int16.self))
            case 0xd2: return Int(try integer(Int32.self))
            case 0xd3: return Int(try integer(Int64.self))
            case 0xd4: return try handle(1)
            case 0xd5: return try handle(2)
            case 0xd6: return try handle(4)
            case 0xd7: return try handle(8)
            case 0xd8: return try handle(16)
            case 0xd9: return try string(Int(integer(UInt8.self)))
            case 0xda: return try string(Int(integer(UInt16.self)))
            case 0xdb: return try string(Int(integer(UInt32.self)))
            case 0xdc: return try collection(Int(integer(UInt16.self)), isMap: false)
            case 0xdd: return try collection(Int(integer(UInt32.self)), isMap: false)
            case 0xde: return try collection(Int(integer(UInt16.self)), isMap: true)
            case 0xdf: return try collection(Int(integer(UInt32.self)), isMap: true)
            case 0xe0...0xff: return Int(Int8(bitPattern: tag))
            default: throw Failure.invalid("unsupported tag \(tag)")
            }
        }
    }
}
