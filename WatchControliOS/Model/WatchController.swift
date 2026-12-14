import AVFoundation
import Combine
import Foundation

struct DialItem: Identifiable, Equatable {
    let id: String
    let name: String
    var current: Bool
}

struct WatchApp: Identifiable, Equatable {
    let id: String
    let name: String
}

struct Report: Identifiable, Equatable {
    let title: String
    let text: String
    var id: String { title + text }
}

/// 等待手表应用回复的一条消息。
private final class PendingMessage {
    let app: String
    let cmd: String
    let replyKey: String
    var response: UBValue?
    var timeout: Task<Void, Never>?
    private var continuation: CheckedContinuation<UBValue?, Error>?
    private var finished = false

    init(app: String, cmd: String, replyKey: String) {
        self.app = app
        self.cmd = cmd
        self.replyKey = replyKey
    }

    func install(_ continuation: CheckedContinuation<UBValue?, Error>) {
        self.continuation = continuation
        if response != nil { finish(response, nil) }
    }

    func finish(_ value: UBValue?, _ error: Error?) {
        guard !finished, let continuation = continuation else { return }
        finished = true
        timeout?.cancel()
        timeout = nil
        if let error = error { continuation.resume(throwing: error) } else { continuation.resume(returning: value) }
        self.continuation = nil
    }
}

/// 连接手表后各项功能的入口，对应安卓版 WatchPanel、PhilipsLink 和 MainActivity 中的录音部分。
@MainActor
final class WatchController: NSObject, ObservableObject {
    let link: WatchLink
    let library: RecordingLibrary

    @Published private(set) var battery: Int?
    @Published private(set) var note = ""
    @Published private(set) var noteIsError = false
    @Published private(set) var working = false
    @Published private(set) var watchClips: [WatchClip] = []
    @Published private(set) var localItems: [LocalRecording] = []
    @Published private(set) var transfer: WatchSession.Progress?
    @Published private(set) var transferring = false
    @Published private(set) var dials: [DialItem] = []
    @Published private(set) var apps: [WatchApp] = []
    @Published var report: Report?
    @Published var confirmWatchDelete: WatchClip?
    @Published var confirmLocalDelete: LocalRecording?
    @Published var confirmDial: DialItem?
    @Published private(set) var playingURL: URL?
    @Published private(set) var playingDuration: TimeInterval = 0

    private var player: AVAudioPlayer?
    private var message: PendingMessage?
    private var session: WatchSession?
    private var noteTimer: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()

    init(store: WatchStore = WatchStore(), library: RecordingLibrary = .shared) {
        let link = WatchLink(store: store)
        self.link = link
        self.library = library
        super.init()
        link.onMessage = { [weak self] raw in
            guard let self = self else { return }
            self.receive(raw)
        }
        link.onAudio = { _ in false }
        link.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] state in self?.linkChanged(state) }
            .store(in: &cancellables)
        localItems = library.items()
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    var groups: [RecordingGrouping.Group] { RecordingGrouping.groups(watchClips) }

    // MARK: 连接状态

    func start() { link.start() }
    func stop() {
        stopPlayback()
        link.stop()
    }

    private func linkChanged(_ state: LinkState) {
        if state == .ready {
            Task { [weak self] in
                guard let self = self else { return }
                await self.perform { try await self.refreshAfterConnect() }
            }
        } else if !link.inLink {
            message?.finish(nil, WatchError.message("手表连接已中断"))
            message = nil
            battery = nil
            watchClips = []
            dials = []
            apps = []
            transfer = nil
        }
    }

    private func refreshAfterConnect() async throws {
        _ = try? await queryBattery(showReport: false)
        try await loadRecordings()
    }

    /// 执行一个操作：期间禁用其他操作，错误显示在提示条上。
    func perform(_ work: @escaping @MainActor () async throws -> Void) async {
        guard !working else {
            show("请等待当前操作完成", error: true)
            return
        }
        working = true
        do {
            try await work()
        } catch {
            show((error as? WatchError)?.errorDescription ?? error.localizedDescription, error: true)
        }
        working = false
    }

    private func show(_ text: String, error: Bool) {
        noteTimer?.cancel()
        note = text
        noteIsError = error
        guard !text.isEmpty else { return }
        noteTimer = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 4_000_000_000) } catch { return }
            self?.note = ""
        }
    }

    // MARK: 发给手表应用的消息

    /// 向手表上的应用发一条消息。replyKey 为空时只确认送达。
    private func send(app: String, cmd: String, key: String, args: UBValue = .object([]),
                      replyKey: String?) async throws -> UBValue? {
        guard link.state == .ready, message == nil else { throw WatchError.message("请等待手表连接或当前任务完成") }
        let generation = link.connectionGeneration
        let payload = args.setting("cmd", .string(cmd)).setting("key", .string(key))
        let bytes = Wire.utf8(payload.jsonText)
        guard bytes.count <= 65536 else { throw WatchError.message("内容过长，请减少条目") }
        let stamp = Int64(Date().timeIntervalSince1970 * 1000)
        var offset = 0
        while offset < bytes.count {
            let end = min(bytes.count, offset + 1536)
            let frame = try Commands.messagePart(app: app, message: bytes.subdata(in: offset..<end),
                                                 total: bytes.count, end: end, timestamp: stamp)
            let reply = try await link.call(frame, timeout: 4.8)
            guard generation == link.connectionGeneration else { throw WatchError.message("手表连接已变化") }
            guard Commands.recordDelivered(reply) else { throw WatchError.message("手表未接受消息") }
            offset = end
        }
        guard let replyKey = replyKey else { return nil }
        let pending = PendingMessage(app: app, cmd: cmd, replyKey: replyKey)
        message = pending
        defer {
            pending.timeout?.cancel()
            if message === pending { message = nil }
        }
        return try await withCheckedThrowingContinuation { continuation in
            pending.install(continuation)
            if pending.response == nil {
                pending.timeout = Task { [weak pending] in
                    do { try await Task.sleep(nanoseconds: 4_500_000_000) } catch { return }
                    pending?.finish(nil, WatchError.message("手表未返回结果，当前固件可能不支持此功能"))
                }
            }
        }
    }

    private func receive(_ raw: String) {
        guard let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) else { return }
        let packet = UBValue(any: json)
        let cmd = packet["cmd"]?.stringValue
        let key = packet["key"]?.stringValue
        if cmd == Commands.device {
            if key == "battery", let level = packet["level"]?.intValue, (0...100).contains(level) { battery = level }
            if key == "foundWatch" { show("已找到手表", error: false) }
        }
        if let pending = message, pending.cmd == cmd, pending.replyKey == key {
            pending.response = packet
            pending.finish(packet, nil)
        }
    }

    // MARK: 控制功能

    func queryBattery(showReport: Bool = true) async throws {
        let reply = try await send(app: Commands.launcher, cmd: Commands.device, key: "battery", replyKey: "battery")
        guard let reply = reply else { return }
        if let level = reply["level"]?.intValue, (0...100).contains(level) {
            battery = level
            show("手表电量 \(level)%" + (reply["status"] != nil ? "，电池状态码 \(reply["status"]?.display ?? "")" : ""), error: false)
        } else if showReport {
            report = Report(title: "电池信息", text: reply.prettyText)
        }
    }

    func loadDeviceInfo() async throws {
        var lines: [String] = []
        if let info = try? Reply.jsonValue(await link.call(Commands.deviceInfo())) as? [String: Any] {
            for key in info.keys.sorted() { lines.append("\(key)　\(info[key] ?? "")") }
        }
        if let reply = try? await send(app: Commands.launcher, cmd: Commands.device, key: "info", replyKey: "info"), let reply = reply {
            let limit = reply["limit"]
            lines.append("")
            lines.append("固件　\(reply["firmware"]?.display ?? "—")")
            lines.append("能力标识　\(reply["ability"]?.display ?? "—")")
            lines.append("内置表盘　\(limit?["innerDial"]?.display ?? "—")")
            lines.append("扩展表盘　\(limit?["cloudDial"]?.display ?? "—")")
            lines.append("闹钟　\(limit?["alarm"]?.display ?? "—")")
            lines.append("常用联系人　\(limit?["contacts"]?.display ?? "—")")
            lines.append("定时提醒　\(limit?["remind"]?.display ?? "—")")
        }
        guard !lines.isEmpty else { throw WatchError.message("手表未返回设备信息") }
        report = Report(title: "设备信息", text: lines.joined(separator: "\n"))
    }

    func syncTime() async throws {
        let version = Reply.firmware(try await link.call(Commands.protocolVersion()))
        let reply: Data
        if Reply.modernTime(version) {
            reply = try await link.call(Commands.syncTime())
        } else {
            reply = try await link.call(try Commands.legacySyncTime())
        }
        _ = reply
        show("已把手机时间同步到手表", error: false)
    }

    func findWatch(_ start: Bool) async throws {
        _ = try await send(app: Commands.launcher, cmd: Commands.device, key: start ? "findWatch" : "stopFindWatch", replyKey: nil)
        show(start ? "已发送查找请求，手表会响铃" : "已发送停止查找请求", error: false)
    }

    func loadDials() async throws {
        let current = Reply.text(try await link.call(Commands.currentDial()))
        let list = try Self.items(from: await link.call(Commands.dialList()))
        dials = list.map { DialItem(id: $0.id, name: $0.name + ($0.id == current ? "　当前" : ""), current: $0.id == current) }
        if dials.isEmpty { show("手表没有返回表盘列表", error: false) }
    }

    func applyDial(_ dial: DialItem) async throws {
        let code = Reply.ffiStatus(await link.call(Commands.useDial(dial.id)))
        guard code == 0 else { throw WatchError.message("切换未成功，返回码 \(code)") }
        show("手表已确认切换", error: false)
        try await loadDials()
    }

    func loadApps() async throws {
        apps = try Self.items(from: await link.call(Commands.appList())).map { WatchApp(id: $0.id, name: $0.name) }
        if apps.isEmpty { show("手表没有返回应用列表", error: false) }
    }

    func loadStorage() async throws {
        guard let info = try Reply.jsonValue(await link.call(Commands.storageInfo("/sdcard/"))) as? [String: Any] else {
            throw WatchError.message("手表未返回存储信息")
        }
        let text = UBValue(any: info["values"] ?? info).prettyText
        report = Report(title: "存储卡容量", text: text)
    }

    /// 解析表盘或应用列表，兼容几种常见的返回结构。
    private static func items(from data: Data) throws -> [(id: String, name: String)] {
        var value = UBValue(any: try Reply.jsonValue(data))
        if let nested = value["values"], !nested.isNull { value = nested }
        for key in ["dials", "apps", "app_list", "list", "array", "installed", "user_apps"] {
            if let list = value[key]?.arrayValue {
                value = .array(list)
                break
            }
        }
        guard let array = value.arrayValue else { throw WatchError.message("手表返回的列表无法识别") }
        var seen = Set<String>()
        var result: [(id: String, name: String)] = []
        for item in array {
            let id: String
            let name: String
            if case .object = item {
                id = item["id"]?.stringValue ?? item["app_id"]?.stringValue ?? item["package"]?.stringValue
                    ?? item["appId"]?.stringValue ?? item["packageName"]?.stringValue ?? ""
                name = item["name"]?.stringValue ?? item["app_name"]?.stringValue ?? id
            } else {
                id = item.display
                name = id
            }
            guard WatchSession.validName(id), seen.insert(id).inserted else { continue }
            result.append((id, name))
        }
        return result
    }

    // MARK: 录音

    private func currentSession() -> WatchSession {
        if let session = session, session.generation == link.connectionGeneration { return session }
        let created = WatchSession(link: link)
        session = created
        return created
    }

    func loadRecordings() async throws {
        watchClips = RecordingGrouping.clips(from: try await currentSession().list(WatchSession.recordsDirectory))
    }

    func reloadLocal() {
        localItems = library.items()
    }

    func sync(_ clips: [WatchClip]) async {
        await perform { [self] in
            guard link.state == .ready else { throw WatchError.message("请先连接手表") }
            let session = currentSession()
            link.transferring = true
            transferring = true
            defer {
                link.transferring = false
                transferring = false
                transfer = nil
            }
            var saved = 0
            for clip in clips {
                let path = try WatchSession.child(WatchSession.recordsDirectory, clip.preferred)
                let temporary = try await session.download(path) { progress in transfer = progress }
                _ = try library.commit(temporary, name: clip.preferred)
                saved += 1
            }
            reloadLocal()
            show("已同步 \(saved) 段录音到手机", error: false)
        }
    }

    func deleteOnWatch(_ clip: WatchClip) async {
        await perform { [self] in
            let session = currentSession()
            for name in [clip.wav, clip.opus].compactMap({ $0 }) {
                try await session.delete(try WatchSession.child(WatchSession.recordsDirectory, name))
            }
            show("已从手表删除录音", error: false)
            try await loadRecordings()
        }
    }

    func deleteLocal(_ item: LocalRecording) async {
        await perform { [self] in
            if playingURL == item.url { stopPlayback() }
            try library.delete(item)
            reloadLocal()
            show("已删除本机录音", error: false)
        }
    }

    // MARK: 播放

    func togglePlayback(_ item: LocalRecording) {
        if playingURL == item.url {
            stopPlayback()
            return
        }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            let player = try AVAudioPlayer(contentsOf: item.url)
            player.delegate = self
            player.play()
            self.player = player
            playingURL = item.url
            playingDuration = player.duration
        } catch {
            show("无法播放这段录音", error: true)
        }
    }

    func stopPlayback() {
        player?.stop()
        player = nil
        playingURL = nil
    }
}

extension WatchController: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.stopPlayback()
        }
    }
}
