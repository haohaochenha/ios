import AVFoundation
import Foundation

/// 手表上的一段录音。同名的 WAV 和 OPUS 算一段。
struct WatchClip: Identifiable, Equatable {
    let stem: String
    let wav: String?
    let opus: String?
    let started: Date?

    var id: String { stem }
    /// 同步时优先取 WAV，iOS 可以直接播放。
    var preferred: String { wav ?? opus ?? stem }
    var playable: Bool { wav != nil }
}

/// 把手表录音目录按日期整理，对应安卓版 RecordingMerger 的分组规则。
enum RecordingGrouping {
    struct Group: Identifiable {
        let day: Date
        let clips: [WatchClip]
        var id: Date { day }
        var dated: Bool { day != .distantPast }
    }

    /// 文件名里的本地时间戳，形如 20261212093000。
    static func timestamp(in name: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMddHHmmss"
        var digits: [Character] = []
        for character in name {
            if character.isASCII, character.isNumber {
                digits.append(character)
                if digits.count == 14 { break }
            } else {
                digits.removeAll()
            }
        }
        guard digits.count == 14 else { return nil }
        return formatter.date(from: String(digits))
    }

    static func clips(from entries: [WatchEntry]) -> [WatchClip] {
        var seen = Set<String>()
        var stems: [String] = []
        var clips: [WatchClip] = []
        for item in entries where !item.directory && seen.insert(item.name).inserted {
            let lower = item.name.lowercased()
            let wave = lower.hasSuffix(".wav")
            let opus = lower.hasSuffix(".opus")
            guard wave || opus, let dot = lower.lastIndex(of: ".") else { continue }
            let stem = String(lower[lower.startIndex..<dot])
            let started = timestamp(in: item.name)
            if let index = stems.firstIndex(of: stem) {
                var clip = clips[index]
                if wave { clip = WatchClip(stem: stem, wav: item.name, opus: clip.opus, started: clip.started) }
                else { clip = WatchClip(stem: stem, wav: clip.wav, opus: item.name, started: clip.started) }
                clips[index] = clip
            } else {
                stems.append(stem)
                clips.append(WatchClip(stem: stem, wav: wave ? item.name : nil, opus: opus ? item.name : nil, started: started))
            }
        }
        return clips
    }

    /// 按天分组：日期新的在前，同一天内按开始时间升序，没有日期的排在最后。
    static func groups(_ clips: [WatchClip]) -> [Group] {
        let calendar = Calendar.current
        let ordered = clips.sorted { first, second in
            switch (first.started, second.started) {
            case let (left?, right?): return left < right
            case (nil, _?): return false
            case (_?, nil): return true
            default: return first.stem < second.stem
            }
        }
        var buckets: [Date: [WatchClip]] = [:]
        for clip in ordered {
            let day = clip.started.map { calendar.startOfDay(for: $0) } ?? .distantPast
            buckets[day, default: []].append(clip)
        }
        let days = buckets.keys.sorted { first, second in
            if first == .distantPast { return false }
            if second == .distantPast { return true }
            return first > second
        }
        return days.map { Group(day: $0, clips: buckets[$0] ?? []) }
    }
}

/// 手机上保存的录音文件。
struct LocalRecording: Identifiable, Equatable {
    let url: URL
    let name: String
    let date: Date?
    let duration: TimeInterval?
    let size: Int

    var id: URL { url }
    var playable: Bool { url.pathExtension.lowercased() == "wav" }
}

/// 应用私有的录音库，位于“文稿”目录下，离线可用。
final class RecordingLibrary {
    static let shared = RecordingLibrary()

    let directory: URL

    init(directory: URL? = nil) {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        self.directory = directory ?? documents.appendingPathComponent("Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
    }

    static func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("watch-download-\(UUID().uuidString).part")
    }

    func items() -> [LocalRecording] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])) ?? []
        var result: [LocalRecording] = []
        for url in files where WatchSession.validName(url.lastPathComponent) {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let name = url.lastPathComponent
            result.append(LocalRecording(url: url, name: name,
                                         date: RecordingGrouping.timestamp(in: name) ?? values?.contentModificationDate,
                                         duration: url.pathExtension.lowercased() == "wav" ? RecordingLibrary.duration(of: url) : nil,
                                         size: values?.fileSize ?? 0))
        }
        return result.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
    }

    /// 把下载好的临时文件移入录音库；同名时自动改名。
    func commit(_ temporary: URL, name: String) throws -> URL {
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var target = directory.appendingPathComponent(name)
        var index = 2
        while FileManager.default.fileExists(atPath: target.path) {
            let suffix = ext.isEmpty ? "" : "." + ext
            target = directory.appendingPathComponent("\(base) \(index)\(suffix)")
            index += 1
        }
        try FileManager.default.moveItem(at: temporary, to: target)
        return target
    }

    func delete(_ item: LocalRecording) throws {
        guard item.url.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL else {
            throw WatchError.message("只能删除录音库里的文件")
        }
        try FileManager.default.removeItem(at: item.url)
    }

    /// 从 WAV 文件头算出时长。
    static func duration(of url: URL) -> TimeInterval? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 65536), data.count >= 12 else { return nil }
        return duration(fromHeader: data)
    }

    static func duration(fromHeader data: Data) -> TimeInterval? {
        let bytes = [UInt8](data)
        var offset = 12
        var byteRate = 0
        while offset + 8 <= bytes.count {
            let id = String(decoding: bytes[offset..<(offset + 4)], as: UTF8.self)
            let size = Int(bytes[offset + 4]) | Int(bytes[offset + 5]) << 8 | Int(bytes[offset + 6]) << 16 | Int(bytes[offset + 7]) << 24
            if id == "fmt " {
                guard offset + 20 <= bytes.count else { return nil }
                byteRate = Int(bytes[offset + 16]) | Int(bytes[offset + 17]) << 8 | Int(bytes[offset + 18]) << 16 | Int(bytes[offset + 19]) << 24
            } else if id == "data" {
                guard byteRate > 0 else { return nil }
                let available = bytes.count - offset - 8
                let length = (size == 0 || size == 0xffffffff) ? available : size
                return Double(length) / Double(byteRate)
            }
            offset += 8 + size + (size % 2)
        }
        return nil
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    static func size(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.0f KB", Double(bytes) / 1024) }
        return String(format: "%.1f MB", Double(bytes) / 1024 / 1024)
    }
}
