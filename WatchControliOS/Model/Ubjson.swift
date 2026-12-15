import Foundation

/// UBJSON 的值。对象保留键的顺序，手表消息依赖这个顺序。
indirect enum UBValue: Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case bytes(Data)
    case array([UBValue])
    case object([(String, UBValue)])

    var pairs: [(String, UBValue)] {
        if case .object(let list) = self { return list }
        return []
    }

    static func == (left: UBValue, right: UBValue) -> Bool {
        switch (left, right) {
        case (.null, .null): return true
        case let (.bool(a), .bool(b)): return a == b
        case let (.int(a), .int(b)): return a == b
        case let (.double(a), .double(b)): return a == b
        case let (.string(a), .string(b)): return a == b
        case let (.bytes(a), .bytes(b)): return a == b
        case let (.array(a), .array(b)): return a == b
        case let (.object(a), .object(b)):
            return a.count == b.count && zip(a, b).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        default: return false
        }
    }

    subscript(key: String) -> UBValue? {
        for (name, value) in pairs where name == key { return value }
        return nil
    }

    var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    var intValue: Int? {
        switch self {
        case .int(let value): return value
        case .double(let value):
            guard value.isFinite, value > -9e15, value < 9e15 else { return nil }
            return Int(value)
        default: return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case .int(let value): return Double(value)
        case .double(let value): return value
        default: return nil
        }
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var stringValue: String? {
        switch self {
        case .string(let value): return value
        case .bytes(let value): return String(decoding: value, as: UTF8.self)
        default: return nil
        }
    }

    var bytesValue: Data? {
        switch self {
        case .bytes(let value): return value
        case .string(let value): return Data(value.utf8)
        default: return nil
        }
    }

    var arrayValue: [UBValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    /// 追加或替换一个键，保持其余键的顺序。
    func setting(_ key: String, _ value: UBValue) -> UBValue {
        var list = pairs
        if let index = list.firstIndex(where: { $0.0 == key }) {
            list[index].1 = value
        } else {
            list.append((key, value))
        }
        return .object(list)
    }

    /// 由 JSONSerialization 的结果转换而来。
    init(any: Any) {
        switch any {
        case let number as NSNumber:
            let objCType = String(cString: number.objCType)
            if objCType == "c" { self = .bool(number.boolValue) }
            else if objCType == "d" || objCType == "f" { self = .double(number.doubleValue) }
            else { self = .int(number.intValue) }
        case let string as String:
            self = .string(string)
        case let array as [Any]:
            self = .array(array.map { UBValue(any: $0) })
        case let object as [String: Any]:
            self = .object(object.keys.sorted().map { ($0, UBValue(any: object[$0] ?? NSNull())) })
        default:
            self = .null
        }
    }

    /// 转成可交给 JSONSerialization 的值。
    var anyValue: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let value): return value
        case .int(let value): return value
        case .double(let value): return value
        case .string(let value): return value
        case .bytes(let value): return [UInt8](value)
        case .array(let value): return value.map { $0.anyValue }
        case .object(let value):
            var result: [String: Any] = [:]
            for (key, item) in value { result[key] = item.anyValue }
            return result
        }
    }

    /// 紧凑的 JSON 文本。
    var jsonText: String {
        guard let data = try? JSONSerialization.data(withJSONObject: anyValue, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "null" }
        return text
    }

    /// 展示用的缩进文本。
    var prettyText: String {
        guard let data = try? JSONSerialization.data(withJSONObject: anyValue, options: [.sortedKeys, .prettyPrinted]),
              let text = String(data: data, encoding: .utf8) else { return jsonText }
        return text
    }

    /// 数值或文字的单行表示。
    var display: String {
        switch self {
        case .null: return ""
        case .bool(let value): return value ? "true" : "false"
        case .int(let value): return String(value)
        case .double(let value):
            return value == value.rounded() && abs(value) < 1e15 ? String(Int(value)) : String(value)
        case .string(let value): return value
        case .bytes(let value): return String(decoding: value, as: UTF8.self)
        case .array, .object: return jsonText
        }
    }
}

/// UBJSON 编解码，对应安卓版 Ubjson.java。
enum UBJSON {
    static func encode(_ value: UBValue) -> Data {
        var out: [UInt8] = []
        write(&out, value)
        return Data(out)
    }

    static func decode(_ data: Data) throws -> UBValue {
        var reader = Reader(bytes: [UInt8](data))
        return try reader.read()
    }

    private static func write(_ out: inout [UInt8], _ value: UBValue) {
        switch value {
        case .null:
            out.append(UInt8(ascii: "Z"))
        case .bool(let flag):
            out.append(flag ? UInt8(ascii: "T") : UInt8(ascii: "F"))
        case .string(let text):
            out.append(UInt8(ascii: "S"))
            let bytes = Array(text.utf8)
            writeInt(&out, bytes.count)
            out.append(contentsOf: bytes)
        case .bytes(let bytes):
            // 强类型数组：全部是 U 的计数数组。
            out.append(contentsOf: [UInt8(ascii: "["), UInt8(ascii: "$"), UInt8(ascii: "U"), UInt8(ascii: "#")])
            writeInt(&out, bytes.count)
            out.append(contentsOf: [UInt8](bytes))
        case .int(let number):
            writeInt(&out, number)
        case .double(let number):
            out.append(UInt8(ascii: "D"))
            writeRaw(&out, number.bitPattern, width: 8)
        case .array(let items):
            out.append(UInt8(ascii: "["))
            for item in items { write(&out, item) }
            out.append(UInt8(ascii: "]"))
        case .object(let pairs):
            out.append(UInt8(ascii: "{"))
            for (key, item) in pairs {
                let name = Array(key.utf8)
                writeInt(&out, name.count)
                out.append(contentsOf: name)
                write(&out, item)
            }
            out.append(UInt8(ascii: "}"))
        }
    }

    private static func writeRaw(_ out: inout [UInt8], _ value: UInt64, width: Int) {
        for shift in stride(from: (width - 1) * 8, through: 0, by: -8) {
            out.append(UInt8((value >> UInt64(shift)) & 0xff))
        }
    }

    /// 与安卓版一致：非负数按 U、I、l 选择最短编码，超出 32 位用 L。
    private static func writeInt(_ out: inout [UInt8], _ value: Int) {
        if value >= 0 {
            if value < 256 {
                out.append(UInt8(ascii: "U"))
                out.append(UInt8(value))
            } else if value < 32768 {
                out.append(UInt8(ascii: "I"))
                writeRaw(&out, UInt64(value), width: 2)
            } else if value <= Int(Int32.max) {
                out.append(UInt8(ascii: "l"))
                writeRaw(&out, UInt64(value), width: 4)
            } else {
                out.append(UInt8(ascii: "L"))
                writeRaw(&out, UInt64(value), width: 8)
            }
        } else if value >= -128 {
            out.append(UInt8(ascii: "i"))
            out.append(UInt8(value & 0xff))
        } else if value >= -32768 {
            out.append(UInt8(ascii: "I"))
            writeRaw(&out, UInt64(UInt16(truncatingIfNeeded: value)), width: 2)
        } else if value >= Int(Int32.min) {
            out.append(UInt8(ascii: "l"))
            writeRaw(&out, UInt64(UInt32(truncatingIfNeeded: value)), width: 4)
        } else {
            out.append(UInt8(ascii: "L"))
            writeRaw(&out, UInt64(bitPattern: Int64(value)), width: 8)
        }
    }

    private struct Reader {
        let bytes: [UInt8]
        var position = 0
        var depth = 0

        enum Failure: Error { case malformed(String) }

        init(bytes: [UInt8]) { self.bytes = bytes }

        mutating func read() throws -> UBValue {
            depth += 1
            defer { depth -= 1 }
            guard depth <= 24 else { throw Failure.malformed("UBJSON 嵌套过深") }
            let marker = try next()
            switch marker {
            case UInt8(ascii: "{"): return try readObject()
            case UInt8(ascii: "["): return try readArray()
            case UInt8(ascii: "S"): return .string(try readString())
            case UInt8(ascii: "i"): return .int(Int(Int8(bitPattern: try next())))
            case UInt8(ascii: "U"): return .int(Int(try next()))
            case UInt8(ascii: "I"): return .int(Int(Int16(bitPattern: try readU16())))
            case UInt8(ascii: "l"): return .int(Int(Int32(bitPattern: UInt32(try readRaw(width: 4)))))
            case UInt8(ascii: "L"): return .int(Int(Int64(bitPattern: try readRaw(width: 8))))
            case UInt8(ascii: "d"): return .double(Double(Float(bitPattern: UInt32(try readRaw(width: 4)))))
            case UInt8(ascii: "D"): return .double(Double(bitPattern: try readRaw(width: 8)))
            case UInt8(ascii: "T"): return .bool(true)
            case UInt8(ascii: "F"): return .bool(false)
            case UInt8(ascii: "Z"): return .null
            case UInt8(ascii: "C"): return .int(Int(try next()))
            default: throw Failure.malformed("UBJSON 标记无效")
            }
        }

        private mutating func readObject() throws -> UBValue {
            var pairs: [(String, UBValue)] = []
            while true {
                if try peek() == UInt8(ascii: "}") {
                    position += 1
                    return .object(pairs)
                }
                let key = try readKey()
                pairs.append((key, try read()))
            }
        }

        private mutating func readArray() throws -> UBValue {
            if try peek() == UInt8(ascii: "$") {
                position += 1
                let type = try next()
                guard try next() == UInt8(ascii: "#") else { throw Failure.malformed("UBJSON 计数数组缺少 #") }
                let count = try readCount()
                // 音频通道用 U 的计数数组传原始字节。
                if type == UInt8(ascii: "U") { return .bytes(try take(count)) }
                guard count >= 0, count <= bytes.count - position else { throw Failure.malformed("UBJSON 数组长度无效") }
                var items: [UBValue] = []
                items.reserveCapacity(count)
                for _ in 0..<count { items.append(try readTyped(type)) }
                return .array(items)
            }
            var items: [UBValue] = []
            while true {
                if try peek() == UInt8(ascii: "]") {
                    position += 1
                    return .array(items)
                }
                items.append(try read())
            }
        }

        private mutating func readTyped(_ type: UInt8) throws -> UBValue {
            switch type {
            case UInt8(ascii: "U"): return .int(Int(try next()))
            case UInt8(ascii: "i"): return .int(Int(Int8(bitPattern: try next())))
            case UInt8(ascii: "I"): return .int(Int(Int16(bitPattern: try readU16())))
            case UInt8(ascii: "l"): return .int(Int(Int32(bitPattern: UInt32(try readRaw(width: 4)))))
            case UInt8(ascii: "L"): return .int(Int(Int64(bitPattern: try readRaw(width: 8))))
            case UInt8(ascii: "C"): return .int(Int(try next()))
            default: return try read()
            }
        }

        private mutating func readKey() throws -> String {
            if try peek() == UInt8(ascii: "S") {
                position += 1
                return try readString()
            }
            let length = try readCount()
            return String(decoding: try take(length), as: UTF8.self)
        }

        private mutating func readString() throws -> String {
            let length = try readCount()
            return String(decoding: try take(length), as: UTF8.self)
        }

        private mutating func readCount() throws -> Int {
            let marker = try next()
            switch marker {
            case UInt8(ascii: "U"): return Int(try next())
            case UInt8(ascii: "i"): return Int(Int8(bitPattern: try next()))
            case UInt8(ascii: "I"): return Int(Int16(bitPattern: try readU16()))
            case UInt8(ascii: "l"): return Int(Int32(bitPattern: UInt32(try readRaw(width: 4))))
            case UInt8(ascii: "L"):
                let value = Int64(bitPattern: try readRaw(width: 8))
                guard let narrow = Int(exactly: value) else { throw Failure.malformed("UBJSON 长度超出范围") }
                return narrow
            default: throw Failure.malformed("UBJSON 长度标记无效")
            }
        }

        /// 大端两字节整数。不能写成 next() << 8 | next()，UInt8 左移 8 位会溢出归零。
        private mutating func readU16() throws -> UInt16 {
            let high = UInt16(try next())
            let low = UInt16(try next())
            return (high << 8) | low
        }

        private mutating func readRaw(width: Int) throws -> UInt64 {
            var value: UInt64 = 0
            for _ in 0..<width { value = (value << 8) | UInt64(try next()) }
            return value
        }

        private func peek() throws -> UInt8 {
            guard position < bytes.count else { throw Failure.malformed("UBJSON 数据不完整") }
            return bytes[position]
        }

        private mutating func next() throws -> UInt8 {
            guard position < bytes.count else { throw Failure.malformed("UBJSON 数据不完整") }
            let value = bytes[position]
            position += 1
            return value
        }

        private mutating func take(_ length: Int) throws -> Data {
            guard length >= 0, length <= bytes.count - position else { throw Failure.malformed("UBJSON 长度无效") }
            let piece = Data(bytes[position..<(position + length)])
            position += length
            return piece
        }
    }
}
