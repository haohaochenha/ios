import Foundation

/// 发给手表的 uRPC 调用，对应安卓版 WatchCommands.java。
enum Commands {
    /// 消息送达手表的确认码。
    static let messageSent: UInt8 = 205
    static let launcher = "launcher"
    static let device = "ht.device"

    static func deviceInfo() -> Data { Wire.request("device_info") }
    static func dialList() -> Data { Wire.request("svc_dial_info") }
    static func currentDial() -> Data { Wire.request("svc_dial_get_current") }
    static func appList() -> Data { Wire.request("svc_user_app_installed_info") }
    static func protocolVersion() -> Data {
        Wire.ffi("_dev_info", [Wire.stringArg("udbd.ver"), Wire.editable(32)])
    }

    static func useDial(_ id: String) -> Data { Wire.ffi("svc_dial_apply", [Wire.stringArg(id)]) }

    static func storageInfo(_ path: String) -> Data {
        request("directory_info", .object([("path", .string(path))]))
    }

    static func jsonRequest(_ service: String, _ key: String, _ value: UBValue) -> Data {
        request(service, .object([(key, value)]))
    }

    static func request(_ service: String, _ args: UBValue) -> Data {
        Wire.request(service, Wire.utf8(args.jsonText))
    }

    /// 读取手表系统存储中的一个或多个键。
    static func readStorage(_ keys: [String]) -> Data {
        jsonRequest("svc_systemstorage_get", "keys", .array(keys.map { .string($0) }))
    }

    /// 发给手表应用的包：整条消息按字节分片，index 是包含本片的累计字节数。
    static func messagePart(app: String, message: Data, total: Int, end: Int, timestamp: Int64) throws -> Data {
        guard message.count >= 1, total <= 65536, end <= total, end >= message.count else {
            throw WatchError.message("消息分片长度错误")
        }
        let content: UBValue = .object([
            ("app", .string(app)), ("total", .int(total)), ("msg", .bytes(message)),
            ("index", .int(end)), ("timestamp", .int(Int(timestamp))),
        ])
        let body: UBValue = .object([("tag", .string("message")), ("content", content)])
        let envelope: UBValue = .object([("from", .string("phone")), ("to", .string(app)), ("body", body)])
        return Wire.request("msg_recv_ubjson", UBJSON.encode(envelope))
    }

    /// 送达确认（205）只表示手表收到了消息，不等于应用已经回复。
    static func recordDelivered(_ reply: Data) -> Bool {
        reply.count == 2 && reply[1] == messageSent
    }

    static func syncTime(now: Date = Date()) -> Data {
        let minutes = TimeZone.current.secondsFromGMT(for: now) / 60
        let args: UBValue = .object([
            ("timestamp", .int(Int(now.timeIntervalSince1970))),
            ("timezone", .int(minutes / 60)),
            ("minute_offset", .int(minutes % 60)),
        ])
        return Wire.request("time_sync_svc", Wire.utf8(args.jsonText))
    }

    /// 旧固件的时间同步，要求非负整点时区。
    static func legacySyncTime(now: Date = Date()) throws -> Data {
        let minutes = TimeZone.current.secondsFromGMT(for: now) / 60
        guard minutes >= 0, minutes % 60 == 0 else {
            throw WatchError.message("该固件的旧版时间协议需要非负整点时区")
        }
        return Wire.ffi("time_sync", [Wire.u32(Int(now.timeIntervalSince1970)), Wire.u32(minutes / 60)])
    }
}
