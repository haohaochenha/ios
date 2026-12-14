import Foundation

/// 手表或蓝牙操作返回给界面的错误，文字直接展示给用户。
enum WatchError: LocalizedError, Equatable {
    case message(String)

    var errorDescription: String? {
        if case .message(let text) = self { return text }
        return nil
    }

    static let serviceMissing = WatchError.message("手表未提供该服务")
    static let responseTimeout = WatchError.message("手表响应超时")
}

/// Fw# 链路层：MCF 帧、D2D 包和 uRPC 报文的编码，对应安卓版 Protocol.java。
enum Wire {
    static let maxFrame = 65535
    static let requestResponse: UInt8 = 0x10
    static let response: UInt8 = 0x40
    static let ack: UInt8 = 0x80
    static let needAck: UInt8 = 0x20

    struct Packet: Equatable {
        let source: UInt8
        let destination: UInt8
        let id: UInt8
        let info: UInt8
        let body: Data
    }

    static func utf8(_ value: String) -> Data { Data(value.utf8) }

    static func concat(_ parts: [Data]) -> Data {
        var joined = Data()
        for part in parts { joined.append(part) }
        return joined
    }

    /// 服务调用：服务名、0 结尾、版本 1、参数。
    static func request(_ service: String, _ args: Data = Data()) -> Data {
        concat([utf8(service), Data([0, 1]), args])
    }

    /// ffi 调用：函数名数组后依次跟各参数。
    static func ffi(_ function: String, _ args: [Data] = []) -> Data {
        request("ffi", concat([array(utf8(function)), concat(args)]))
    }

    static func array(_ data: Data) -> Data {
        precondition(data.count <= 65535, "uRPC 数组超过 65535 字节")
        return concat([Data([0x81, UInt8(data.count & 0xff), UInt8((data.count >> 8) & 0xff)]), data])
    }

    /// 字符串参数：UTF-8 加 0 结尾，再包成数组。
    static func stringArg(_ value: String) -> Data {
        array(concat([utf8(value), Data([0])]))
    }

    static func u8(_ value: Int) -> Data { Data([1, UInt8(value & 0xff)]) }

    /// u32 参数：类型 4 加小端四字节。
    static func u32(_ value: Int) -> Data {
        Data([4, UInt8(value & 0xff), UInt8((value >> 8) & 0xff),
              UInt8((value >> 16) & 0xff), UInt8((value >> 24) & 0xff)])
    }

    /// 由手表回填的缓冲区：类型 0xC1 加小端两字节长度。
    static func editable(_ length: Int) -> Data {
        Data([0xc1, UInt8(length & 0xff), UInt8((length >> 8) & 0xff)])
    }

    static func frame(sequence: Int, destination: Int, id: Int, info: Int, body: Data) -> Data {
        let size = 13 + body.count
        precondition(size <= maxFrame, "MCF 帧超过 65535 字节")
        var bytes = Data([0xfc, UInt8((size >> 8) & 0xff), UInt8(size & 0xff), UInt8(sequence & 0xff),
                          0, 1, 0, UInt8(destination & 0xff), UInt8(id & 0xff), UInt8(info & 0xff)])
        bytes.append(body)
        let crc = crc16(Array(bytes), from: 1, to: bytes.count)
        bytes.append(UInt8((crc >> 8) & 0xff))
        bytes.append(UInt8(crc & 0xff))
        bytes.append(0xcf)
        return bytes
    }

    /// CRC-16/MODBUS：初值 0xFFFF，"123456789" 的结果是 0x4B37。
    static func crc16(_ bytes: [UInt8], from: Int, to: Int? = nil) -> UInt16 {
        var result: UInt16 = 0xffff
        let end = to ?? bytes.count
        guard from >= 0, end <= bytes.count, from <= end else { return result }
        for index in from..<end {
            result ^= UInt16(bytes[index])
        for _ in 0..<8 {
            if (result & 1) == 0 { result >>= 1 } else { result = (result >> 1) ^ 0xa001 }
        }
        }
        return result
    }

    /// 把一次蓝牙通知中的数据追加到缓冲区，取出其中完整的 D2D 包。
    struct Decoder {
        private var pending: [UInt8] = []

        mutating func reset() { pending = [] }

        mutating func receive(_ fragment: Data) -> [Packet] {
            var packets: [Packet] = []
            let bytes = Array(fragment)
            // 录音数据通道的 10 字节特殊包不进入 uRPC 解析。
            if bytes.count == 10 && bytes[0] == 0x5a && bytes[1] == 0x5a
                && bytes[2] == 0x5a && bytes[3] == 0x5a {
                return packets
            }
            pending.append(contentsOf: bytes)
            var start = 0
            while start < pending.count {
                if pending[start] != 0xfc {
                    start += 1
                    continue
                }
                if pending.count - start < 3 { break }
                let size = Int(pending[start + 1]) << 8 | Int(pending[start + 2])
                if size < 8 {
                    start += 1
                    continue
                }
                if pending.count - start < size { break }
                let end = start + size
                let expected = Int(pending[end - 3]) << 8 | Int(pending[end - 2])
                if pending[end - 1] != 0xcf || Int(crc16(pending, from: start + 1, to: end - 3)) != expected {
                    start += 1
                    continue
                }
                if size >= 13 && pending[start + 5] == 1 {
                    packets.append(Packet(source: pending[start + 6], destination: pending[start + 7],
                                          id: pending[start + 8], info: pending[start + 9],
                                          body: Data(pending[(start + 10)..<(end - 3)])))
                }
                start = end
            }
            if start > 0 { pending.removeFirst(start) }
            return packets
        }
    }
}

/// 手表返回值的读取，对应安卓版 WatchFiles 和 WatchCommands 中的解析函数。
enum Reply {
    /// 去掉末尾的 0 并按 UTF-8 解码，再去掉首尾空白。
    static func text(_ data: Data) -> String {
        var length = data.count
        while length > 0 && data[length - 1] == 0 { length -= 1 }
        return String(decoding: data.prefix(length), as: UTF8.self).trimmingCharacters(in: .whitespaces)
    }

    /// 返回值或参数的类型宽度：1、2 或 4。
    static func width(_ data: Data) throws -> Int {
        let value = data.isEmpty ? 0 : Int(data[0])
        guard value == 1 || value == 2 || value == 4, data.count >= 1 + value else {
            throw WatchError.message("手表返回了无效响应")
        }
        return value
    }

    /// 第一个参数，按有符号整数读取。
    static func scalar(_ data: Data) throws -> Int {
        let width = try self.width(data)
        var number = Int(Int8(bitPattern: data[width]))
        if width > 1 {
            for index in stride(from: width - 1, through: 1, by: -1) {
                number = (number << 8) | Int(data[index])
            }
        }
        return number
    }

    /// 第二个参数里的数组内容。
    static func buffer(_ data: Data) throws -> Data {
        let offset = 1 + (try width(data))
        guard data.count >= offset + 3, data[offset] == 0x81 || data[offset] == 0xc1 else {
            throw WatchError.message("手表未返回文件数据")
        }
        return Data(data[(offset + 3)...])
    }

    /// ffi 调用只返回一个状态码时的取值，格式不符返回 -1。
    static func ffiStatus(_ data: Data) -> Int {
        guard data.count >= 2 else { return -1 }
        let value = Int(data[0])
        guard value == 1 || value == 2 || value == 4, data.count == 1 + value else { return -1 }
        var code = 0
        for index in 1...value { code |= Int(data[index]) << (8 * (index - 1)) }
        return code
    }

    /// udbd.ver 这类“宽度 + 可编辑数组”响应中的版本号。
    static func firmware(_ data: Data) -> String {
        guard data.count >= 6 else { return "" }
        let width = Int(data[0])
        guard width == 1 || width == 2 || width == 4, data.count >= width + 4 else { return "" }
        let offset = 1 + width
        guard data[offset] == 0x81 || data[offset] == 0xc1 else { return "" }
        let available = data.count - offset - 3
        let length = Int(data[1])
        guard length <= available, length <= 32 else { return "" }
        let version = text(Data(data[(offset + 3)..<(offset + 3 + length)]))
        return isVersion(version) ? version : ""
    }

    private static func isVersion(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return false }
        return parts.allSatisfy { !$0.isEmpty && $0.count <= 4 && $0.allSatisfy { $0.isASCII && $0.isNumber } }
    }

    static func modernTime(_ version: String) -> Bool {
        let parts = version.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 3 else { return false }
        return parts[0] > 2 || (parts[0] == 2 && (parts[1] > 4 || (parts[1] == 4 && parts[2] > 0)))
    }

    /// 响应里的 JSON 值；个别固件会把 JSON 文本包在 UBJSON 字符串里。
    static func jsonValue(_ data: Data) throws -> Any {
        if data.count >= 3, data[0] == UInt8(ascii: "S") {
            let widths: [UInt8: Int] = [UInt8(ascii: "i"): 1, UInt8(ascii: "U"): 1, UInt8(ascii: "I"): 2,
                                        UInt8(ascii: "l"): 4, UInt8(ascii: "L"): 8]
            guard let width = widths[data[1]], data.count >= 2 + width else {
                throw WatchError.message("表盘列表编码无效")
            }
            var size = 0
            for index in 0..<width { size = (size << 8) | Int(data[2 + index]) }
            guard size == data.count - 2 - width else { throw WatchError.message("表盘列表长度无效") }
            return try parseJSON(Data(data[(2 + width)...]))
        }
        return try parseJSON(data)
    }

    static func parseJSON(_ data: Data) throws -> Any {
        let text = self.text(data)
        guard !text.isEmpty else { throw WatchError.message("手表未返回数据") }
        var options: JSONSerialization.ReadingOptions = []
        if !(text.hasPrefix("{") || text.hasPrefix("[")) { options = [.fragmentsAllowed] }
        do {
            return try JSONSerialization.jsonObject(with: Data(text.utf8), options: options)
        } catch {
            throw WatchError.message("手表返回的内容不是有效数据")
        }
    }
}

/// 标准 CRC32（IEEE 802.3）。手表返回的是异或前的中间值，所以这里不取反。
struct CRC32 {
    private static let table: [UInt32] = (0..<256).map { index -> UInt32 in
        var value = UInt32(index)
        for _ in 0..<8 { value = (value >> 1) ^ ((value & 1) == 1 ? 0xedb88320 : 0) }
        return value
    }

    private var value: UInt32 = 0xffffffff

    init() {}

    mutating func update(_ data: Data) {
        for byte in data { value = (value >> 8) ^ CRC32.table[Int((value ^ UInt32(byte)) & 0xff)] }
    }

    /// 与手表 calc_file_crc32 的返回值直接比较的中间值。
    var raw: UInt32 { value }
    var checksum: UInt32 { value ^ 0xffffffff }
}
