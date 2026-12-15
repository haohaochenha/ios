import Foundation

/// 手表发来的消息：重组分片后交给上层。对应安卓版 WatchMessages.java。
final class WatchMessages {
    static let maxMessage = 64 * 1024
    static let messageError = 204
    static let messageOK = 205
    static let channelError = 208
    static let channelOK = 209
    static let ownApp = "local.watch.control"

    /// 重组完成的文字消息（JSON）。
    var onMessage: ((String) -> Void)?
    /// 实时音频块。返回 false 表示当前没有接收方。
    var onAudio: ((Data) -> Bool)?

    private var audio = Assembly()
    private var text = Assembly()
    private var generation = -1

    /// 返回要回给手表的状态码。
    func receive(_ args: Data, binary: Bool, connection: Int) -> Int {
        if connection != generation {
            text.reset()
            audio.reset()
            generation = connection
        }
        var channel = false
        do {
            let envelope: UBValue = binary ? try UBJSON.decode(args) : UBValue(any: try Reply.parseJSON(args))
            let body = envelope["body"] ?? .null
            let content = body["content"] ?? .null
            let tag = body["tag"]?.stringValue
            channel = tag == "dataChannel"
            if !channel && tag != "message" {
                let ours = content["app"]?.stringValue == WatchMessages.ownApp
                switch tag {
                case "ping": return ours ? 203 : 202
                case "appIsInstalled": return ours ? 201 : 200
                case "launchMobileApp": return 206
                case "noticeLocation": return 0
                default: break
                }
                if !binary && tag == nil && envelope["cmd"] != nil {
                    onMessage?(Reply.text(args))
                    return WatchMessages.messageOK
                }
                return WatchMessages.messageError
            }
            guard let piece = content["msg"]?.bytesValue else { throw WatchError.message("无效消息") }
            let total = number(content, "total", piece.count)
            let end = number(content, "index", piece.count)
            let stamp = number(content, "timestamp", 0)
            guard total >= 1, total <= WatchMessages.maxMessage, end >= 1, end <= total else {
                throw WatchError.message("无效的消息长度")
            }
            let whole: Data?
            if channel {
                whole = audio.accept(piece, stamp, total, end)
            } else {
                whole = text.accept(piece, stamp, total, end)
            }
            guard let whole = whole else {
                // 安卓版：分片还没拼完时一律回 MESSAGE_ERROR。
                return WatchMessages.messageError
            }
            let value: UBValue
            if binary {
                value = try UBJSON.decode(whole)
            } else {
                value = .string(Reply.text(whole))
            }
            if channel {
                guard value["channel"]?.intValue == 1, let opus = value["buffer"]?.bytesValue,
                      opus.count == 4000 else { return WatchMessages.channelError }
                return (onAudio?(opus) ?? false) ? WatchMessages.channelOK : WatchMessages.channelError
            }
            guard let message = value.stringValue else { return WatchMessages.messageError }
            onMessage?(message)
            return WatchMessages.messageOK
        } catch {
            if channel {
                audio.reset()
            } else {
                text.reset()
            }
            return channel ? WatchMessages.channelError : WatchMessages.messageError
        }
    }

    private func number(_ value: UBValue, _ key: String, _ fallback: Int) -> Int {
        value[key]?.intValue ?? fallback
    }

    /// 按累计字节偏移拼接分片；timestamp 变化表示新的一轮。
    private struct Assembly {
        private var data: [UInt8]?
        private var stamp = 0
        private var used = 0

        mutating func reset() {
            data = nil
            used = 0
        }

        mutating func accept(_ part: Data, _ timestamp: Int, _ total: Int, _ end: Int) -> Data? {
            guard total >= 1, total <= WatchMessages.maxMessage, !part.isEmpty,
                  end >= part.count, end <= total else {
                reset()
                return nil
            }
            if end == part.count {
                reset()
                if end == total { return part }
                data = [UInt8](repeating: 0, count: total)
                stamp = timestamp
            }
            guard var buffer = data, stamp == timestamp, total == buffer.count, used == end - part.count else {
                reset()
                return nil
            }
            let bytes = [UInt8](part)
            buffer.replaceSubrange(used..<(used + bytes.count), with: bytes)
            data = buffer
            used = end
            if used < total { return nil }
            let completed = Data(buffer)
            reset()
            return completed
        }
    }
}
