import Combine
import CoreBluetooth

enum LinkState: Equatable {
    case idle, scanning, connecting, negotiating, ready, retrying, error
}

struct Candidate: Identifiable, Equatable {
    let id: UUID
    let name: String
    let signal: Int
    let verified: Bool
}

/// 一次请求的回调，保证只完成一次。
private final class Slot {
    private var continuation: CheckedContinuation<Data, Error>?
    private var finished = false

    init(_ continuation: CheckedContinuation<Data, Error>) {
        self.continuation = continuation
    }

    func finish(_ result: Result<Data, Error>) {
        guard !finished else { return }
        finished = true
        continuation?.resume(with: result)
        continuation = nil
    }
}

/// 手表的 Fw# 蓝牙链路，对应安卓版 BleWatch.java。
/// 所有状态都在主线程上修改。
@MainActor
final class WatchLink: NSObject, ObservableObject {
    static let service = CBUUID(string: "FFFF")
    private static let writeUUID = CBUUID(string: "FF03")
    private static let notifyUUID = CBUUID(string: "FF02")
    private static let retrySeconds = [2, 5, 10, 20, 40]
    /// 单次蓝牙写入的上限，与协议文档的 MTU 数据帧一致。
    private static let writeCeiling = 512
    static let maxWindow = 4

    @Published private(set) var state: LinkState = .idle
    @Published private(set) var detail = "搜索附近的会议手表"
    @Published private(set) var candidates: [Candidate] = []
    @Published private(set) var name: String?

    let store: WatchStore
    /// 手表应用发来的文字消息（JSON）。
    var onMessage: ((String) -> Void)?
    /// 每次重新连接加一，用来丢弃上一次连接遗留的结果。
    private(set) var connectionGeneration = 0
    /// 文件传输期间为 true，此时允许几个定长读取同时进行。
    var transferring = false

    var busy: Bool { pending != nil || !reads.isEmpty }
    /// 单次蓝牙写入可携带的字节数，连接后由系统给出。
    var payloadSize: Int { writeLength }
    var inLink: Bool {
        state == .connecting || state == .negotiating || state == .ready || state == .retrying
    }

    private var manager: CBCentralManager?
    private var powered = false
    private var active = false
    private var paused = false
    private var peripheral: CBPeripheral?
    private var output: CBCharacteristic?
    private var writeWithoutResponse = false
    private var writeLength = 20
    private var sequence = 0
    private var packet = 0
    private var decoder = Wire.Decoder()
    private var writeQueue: [Data] = []
    private var writing = false
    private var pending: (id: UInt8, slot: Slot)?
    private var reads: [UInt8: Slot] = [:]
    private var timeouts: [UInt8: Task<Void, Never>] = [:]
    private var targetIdentifier: UUID?
    private var targetName: String?
    private var attempts = 0
    private var linkTimeout: Task<Void, Never>?
    private var retryTimer: Task<Void, Never>?
    private var scanTimeout: Task<Void, Never>?
    private var writeWatchdog: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?
    private let messages = WatchMessages()

    init(store: WatchStore) {
        self.store = store
        name = store.name
        super.init()
        messages.onMessage = { [weak self] raw in
            guard let self = self else { return }
            self.onMessage?(raw)
        }
    }

    // MARK: 生命周期

    /// 应用回到前台。
    func start() {
        active = true
        if manager == nil {
            manager = CBCentralManager(delegate: self, queue: .main)
        } else if powered {
            resumeSaved()
        }
    }

    /// 应用退到后台，断开并释放连接。
    func stop() {
        active = false
        stopScan()
        closeLink("应用已离开前台")
        show(.idle, store.savedIdentifier == nil ? "搜索附近的会议手表" : "手表已保存")
    }

    func resumeSaved() {
        guard active, powered, let saved = store.savedIdentifier, store.autoReconnect, !paused,
              !inLink, state != .scanning else { return }
        openSaved()
    }

    /// 自动重连开关变化：关闭时停止等待中的重连，打开时立即尝试。
    func automaticChanged(_ enabled: Bool) {
        store.autoReconnect = enabled
        if !enabled, state == .retrying {
            retryTimer?.cancel()
            retryTimer = nil
            closeLink("自动重连已关闭")
            show(.idle, "自动重连已关闭")
        } else if enabled {
            resumeSaved()
        }
    }

    // MARK: 扫描与连接

    func search() {
        guard active, powered, let manager = manager else { return }
        if inLink && state != .retrying { return }
        if state == .retrying {
            retryTimer?.cancel()
            closeLink("开始搜索")
        }
        stopScan()
        candidates = []
        show(.scanning, "正在搜索附近的手表")
        manager.scanForPeripherals(withServices: nil, options: nil)
        scanTimeout = schedule(12) { [weak self] in
            guard let self = self else { return }
            self.stopScan()
            self.show(.idle, self.candidates.isEmpty ? "未找到手表，请确认它在附近并可连接" : "请选择要连接的手表")
        }
    }

    func cancelScan() {
        stopScan()
        show(.idle, "已停止扫描")
    }

    func select(_ candidate: Candidate) {
        guard powered, !inLink, candidates.contains(where: { $0.id == candidate.id }) else { return }
        stopScan()
        attempts = 0
        targetIdentifier = candidate.id
        targetName = candidate.name
        connect()
    }

    func openSaved() {
        guard let saved = store.savedIdentifier, powered, !inLink else { return }
        stopScan()
        paused = false
        attempts = 0
        targetIdentifier = saved
        targetName = store.name
        connect()
    }

    func disconnect(forget: Bool) {
        paused = true
        if forget {
            store.savedIdentifier = nil
            store.name = nil
            name = nil
        }
        stopScan()
        closeLink("已主动断开")
        show(.idle, forget ? "已移除手表" : "已断开连接")
    }

    private func connect() {
        guard active, powered, let identifier = targetIdentifier, let manager = manager else { return }
        closeLink("正在重新连接")
        connectionGeneration += 1
        sequence = 0
        packet = 0
        decoder.reset()
        show(.connecting, "正在连接 " + (targetName ?? "手表"))
        if let known = manager.retrievePeripherals(withIdentifiers: [identifier]).first {
            attach(known)
        } else {
            // 系统缓存里没有这台设备，先扫描到它再连接。
            manager.scanForPeripherals(withServices: nil, options: nil)
        }
        linkTimeout = schedule(14) { [weak self] in
            guard let self = self else { return }
            self.fail("连接或服务发现超时", retry: true)
        }
    }

    private func attach(_ device: CBPeripheral) {
        device.delegate = self
        peripheral = device
        manager?.connect(device, options: nil)
    }

    private func negotiate() {
        linkTimeout?.cancel()
        linkTimeout = nil
        show(.negotiating, "正在验证手表协议")
        let generation = connectionGeneration
        Task { [weak self] in
            guard let self = self else { return }
            do {
                let first = try await self.exchange(Wire.ffi("_link_up"), timeout: 3)
                guard first.count >= 2 else { throw WatchError.message("握手响应格式不受支持") }
            } catch {
                guard generation == self.connectionGeneration, self.state == .negotiating else { return }
                self.fail("手表握手失败：" + Self.describe(error), retry: true)
                return
            }
            do {
                _ = try await self.exchange(Wire.request("_link_up2", Wire.utf8("{\"version\":66560}")), timeout: 3.5)
            } catch {
                guard generation == self.connectionGeneration, self.state == .negotiating else { return }
                self.fail("协议协商失败：" + Self.describe(error), retry: true)
                return
            }
            guard generation == self.connectionGeneration, self.state == .negotiating else { return }
            self.store.savedIdentifier = self.targetIdentifier
            self.name = self.targetName
            self.store.name = self.name
            self.paused = false
            self.attempts = 0
            self.show(.ready, "蓝牙与手表协议已连接")
            self.startHeartbeat()
        }
    }

    private static func describe(_ error: Error) -> String {
        if let watch = error as? WatchError { return watch.errorDescription ?? "未知错误" }
        return error.localizedDescription
    }

    // MARK: 请求与响应

    /// 发起一次调用并等待同编号的响应。
    func call(_ command: Data, timeout: TimeInterval = 10) async throws -> Data {
        guard state == .ready else { throw WatchError.message("请等待手表就绪") }
        return try await exchange(command, timeout: timeout)
    }

    /// 文件传输专用的定长读取，可以几个同时进行。
    func readAt(_ command: Data) async throws -> Data {
        guard state == .ready, transferring, pending == nil, reads.count < WatchLink.maxWindow else {
            throw WatchError.message("文件读取通道忙")
        }
        let id = nextPacketId()
        return try await withCheckedThrowingContinuation { continuation in
            reads[id] = Slot(continuation)
            timeouts[id] = schedule(7) { [weak self] in
                guard let self = self else { return }
                self.expire(id, WatchError.responseTimeout)
            }
            send(1, Int(id), Int(Wire.requestResponse), command)
        }
    }

    private func exchange(_ command: Data, timeout: TimeInterval) async throws -> Data {
        guard active, state == .ready || state == .negotiating, pending == nil, reads.isEmpty else {
            throw WatchError.message("请等待手表就绪")
        }
        let id = nextPacketId()
        return try await withCheckedThrowingContinuation { continuation in
            let slot = Slot(continuation)
            pending = (id, slot)
            timeouts[id] = schedule(timeout) { [weak self] in
                guard let self = self else { return }
                self.expire(id, WatchError.responseTimeout)
            }
            send(1, Int(id), Int(Wire.requestResponse), command)
        }
    }

    private func nextPacketId() -> UInt8 {
        let id = UInt8(packet & 0xff)
        packet &+= 1
        return id
    }

    private func expire(_ id: UInt8, _ error: WatchError) {
        if let slot = reads.removeValue(forKey: id) {
            clearTimeout(id)
            slot.finish(.failure(error))
        } else if let request = pending, request.id == id {
            pending = nil
            clearTimeout(id)
            request.slot.finish(.failure(error))
        }
    }

    private func clearTimeout(_ id: UInt8) {
        timeouts[id]?.cancel()
        timeouts[id] = nil
    }

    private func receive(_ data: Data) {
        for item in decoder.receive(data) {
            guard item.destination == 0 else { continue }
            let type = item.info & 0xc0
            if (type == Wire.response || type == 0) && (item.info & Wire.needAck) != 0 {
                send(Int(item.source), Int(item.id), Int(Wire.ack), Data())
            }
            if type == Wire.response {
                var slot = reads.removeValue(forKey: item.id)
                if slot == nil, let request = pending, request.id == item.id {
                    pending = nil
                    slot = request.slot
                }
                guard let found = slot else { continue }
                clearTimeout(item.id)
                found.finish(item.body.isEmpty ? .failure(WatchError.serviceMissing) : .success(item.body))
                continue
            }
            if type == 0 && (item.info & Wire.requestResponse) != 0 {
                if item.body == Wire.request("heartbeat") {
                    send(Int(item.source), Int(item.id), Int(Wire.response), Data([1]))
                } else {
                    handleRequest(item)
                }
            }
        }
    }

    /// 手表或手表应用调用手机侧的服务，对应安卓版 MobileProxy.handle。
    private func handleRequest(_ item: Wire.Packet) {
        let zero = item.body.firstIndex(of: 0) ?? -1
        guard zero > 0, zero + 2 <= item.body.count else { return }
        let name = String(decoding: item.body[0..<zero], as: UTF8.self)
        let args = Data(item.body[(zero + 2)...])
        switch name {
        case "msg_send_ubjson":
            let status = messages.receive(args, binary: true, connection: connectionGeneration)
            respond(item, Data([UInt8(status & 0xff)]))
        case "msg_send":
            let status = messages.receive(args, binary: false, connection: connectionGeneration)
            respond(item, Data([UInt8(status & 0xff)]))
        case "login", "logout":
            respond(item, Wire.utf8("True"))
        case "distribute_id":
            respond(item, Data([1]))
        case "service_daemon_is_connect":
            respond(item, Wire.utf8("{\"code\":200,\"msg\":\"success\",\"values\":\"\",\"connect\":true}"))
        default:
            respond(item, Data())
        }
    }

    private func respond(_ item: Wire.Packet, _ body: Data) {
        send(Int(item.source), Int(item.id), Int(Wire.response), body)
    }

    // MARK: 写入

    private func send(_ destination: Int, _ id: Int, _ info: Int, _ body: Data) {
        guard peripheral != nil, output != nil else { return }
        let message = Wire.frame(sequence: sequence, destination: destination, id: id, info: info, body: body)
        sequence = (sequence + 1) & 0xff
        let limit = max(20, min(writeLength, WatchLink.writeCeiling))
        // 按字节限制发送队列，避免一次失败塞满内存。
        if writeQueue.count * limit + message.count > 2 * Wire.maxFrame {
            fail("蓝牙发送队列已满", retry: true)
            return
        }
        var offset = 0
        while offset < message.count {
            let end = min(offset + limit, message.count)
            writeQueue.append(message.subdata(in: offset..<end))
            offset = end
        }
        pumpWrite()
    }

    private func pumpWrite() {
        writeWatchdog?.cancel()
        writeWatchdog = nil
        guard !writing, let device = peripheral, let characteristic = output else { return }
        if writeWithoutResponse {
            while let bytes = writeQueue.first, device.canSendWriteWithoutResponse {
                writeQueue.removeFirst()
                device.writeValue(bytes, for: characteristic, type: .withoutResponse)
            }
            if !writeQueue.isEmpty {
                writeWatchdog = schedule(5) { [weak self] in
                    guard let self = self else { return }
                    self.fail("蓝牙发送超时", retry: true)
                }
            }
        } else if let bytes = writeQueue.first {
            writeQueue.removeFirst()
            writing = true
            device.writeValue(bytes, for: characteristic, type: .withResponse)
            writeWatchdog = schedule(5) { [weak self] in
                guard let self = self else { return }
                self.fail("蓝牙发送超时", retry: true)
            }
        }
    }

    // MARK: 断开与重连

    private func closeLink(_ cause: String) {
        linkTimeout?.cancel()
        retryTimer?.cancel()
        heartbeat?.cancel()
        writeWatchdog?.cancel()
        linkTimeout = nil
        retryTimer = nil
        heartbeat = nil
        writeWatchdog = nil
        let old = peripheral
        peripheral = nil
        output = nil
        writing = false
        writeQueue = []
        let request = pending
        pending = nil
        if let request = request {
            clearTimeout(request.id)
            request.slot.finish(.failure(WatchError.message(cause)))
        }
        for (id, slot) in reads {
            clearTimeout(id)
            slot.finish(.failure(WatchError.message(cause)))
        }
        reads = [:]
        if let old = old, manager != nil {
            manager?.cancelPeripheralConnection(old)
        }
    }

    private func fail(_ cause: String, retry: Bool) {
        closeLink(cause)
        if retry, active, store.autoReconnect, !paused, let saved = store.savedIdentifier,
           targetIdentifier == saved, attempts < WatchLink.retrySeconds.count, powered {
            let delay = WatchLink.retrySeconds[attempts]
            attempts += 1
            show(.retrying, "\(cause)，\(delay) 秒后重连")
            retryTimer = schedule(TimeInterval(delay)) { [weak self] in
                guard let self = self else { return }
                self.connect()
            }
        } else {
            show(.error, cause)
        }
    }

    private func startHeartbeat() {
        heartbeat?.cancel()
        heartbeat = Task { [weak self] in
            guard let self = self else { return }
            while self.state == .ready {
                do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch { return }
                guard self.state == .ready, !Task.isCancelled else { return }
                if self.busy || self.transferring { continue }
                do {
                    _ = try await self.call(Wire.ffi("_ping", [Wire.u8(1), Wire.u8(0xff)]), timeout: 2.5)
                } catch {
                    if self.state == .ready { self.fail("连接检查失败", retry: true) }
                    return
                }
            }
        }
    }

    private func stopScan() {
        scanTimeout?.cancel()
        scanTimeout = nil
        if manager?.isScanning == true { manager?.stopScan() }
    }

    private func show(_ next: LinkState, _ text: String) {
        state = next
        detail = text
    }

    private func schedule(_ seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) } catch { return }
            guard let self = self, !Task.isCancelled else { return }
            action()
        }
    }

    private static func looksLikeWatch(_ label: String?) -> Bool {
        let normalized = (label ?? "").lowercased()
        return normalized.hasPrefix("fw#") || normalized.hasPrefix("d10") || normalized.contains("philips")
            || normalized.contains("飞利浦") || normalized.contains("vtr") || normalized.contains("watch")
            || normalized.contains("persim")
    }

    private func discovered(_ identifier: UUID, label: String?, hasService: Bool, signal: Int, device: CBPeripheral) {
        if state == .connecting, peripheral == nil, identifier == targetIdentifier {
            stopScan()
            attach(device)
            return
        }
        guard state == .scanning else { return }
        if !store.showAll && !hasService && !WatchLink.looksLikeWatch(label) { return }
        if candidates.count >= 40 && !candidates.contains(where: { $0.id == identifier }) { return }
        let candidate = Candidate(id: identifier,
                                  name: (label?.isEmpty == false) ? label! : "蓝牙设备",
                                  signal: signal,
                                  verified: hasService || WatchLink.looksLikeWatch(label))
        if let index = candidates.firstIndex(where: { $0.id == identifier }) {
            candidates[index] = candidate
        } else {
            candidates.append(candidate)
        }
    }
}

extension WatchLink: CBCentralManagerDelegate, CBPeripheralDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let on = central.state == .poweredOn
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.powered = on
            if !on {
                self.stopScan()
                self.closeLink("蓝牙已关闭")
                self.show(.idle, "请打开手机蓝牙")
            } else if self.active {
                self.resumeSaved()
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let identifier = peripheral.identifier
        let advertised = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let cached = peripheral.name
        let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let hasService = services.contains(WatchLink.service)
        let signal = RSSI.intValue
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.discovered(identifier, label: advertised ?? cached, hasService: hasService, signal: signal, device: peripheral)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor [weak self] in
            guard let self = self, peripheral === self.peripheral else { return }
            peripheral.discoverServices([WatchLink.service])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral,
                                    error: Error?) {
        Task { @MainActor [weak self] in
            guard let self = self, peripheral === self.peripheral else { return }
            self.fail("无法建立蓝牙连接", retry: true)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                                    error: Error?) {
        Task { @MainActor [weak self] in
            guard let self = self, peripheral === self.peripheral else { return }
            self.fail("手表连接已断开", retry: true)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        Task { @MainActor [weak self] in
            guard let self = self, peripheral === self.peripheral else { return }
            if error != nil {
                self.fail("读取蓝牙服务失败", retry: true)
                return
            }
            guard let service = peripheral.services?.first(where: { $0.uuid == WatchLink.service }) else {
                self.fail("此设备未提供会议手表的 Fw# 服务", retry: false)
                return
            }
            peripheral.discoverCharacteristics([WatchLink.notifyUUID, WatchLink.writeUUID], for: service)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        Task { @MainActor [weak self] in
            guard let self = self, peripheral === self.peripheral else { return }
            if error != nil {
                self.fail("读取手表特征失败", retry: true)
                return
            }
            let characteristics = service.characteristics ?? []
            guard let output = characteristics.first(where: { $0.uuid == WatchLink.writeUUID }),
                  let input = characteristics.first(where: { $0.uuid == WatchLink.notifyUUID }) else {
                self.fail("此设备未提供会议手表的 Fw# 服务", retry: false)
                return
            }
            // D2D 层自带确认，优先用无响应写入，省掉每包一次蓝牙往返。
            if output.properties.contains(.writeWithoutResponse) {
                self.writeWithoutResponse = true
            } else if output.properties.contains(.write) {
                self.writeWithoutResponse = false
            } else {
                self.fail("手表的写入通道不可用", retry: false)
                return
            }
            guard input.properties.contains(.notify) || input.properties.contains(.indicate) else {
                self.fail("手表的接收通道不可用", retry: false)
                return
            }
            self.output = output
            self.writeLength = peripheral.maximumWriteValueLength(
                for: self.writeWithoutResponse ? .withoutResponse : .withResponse)
            peripheral.setNotifyValue(true, for: input)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        Task { @MainActor [weak self] in
            guard let self = self, peripheral === self.peripheral else { return }
            if error != nil {
                self.fail("手表通知订阅失败", retry: true)
                return
            }
            self.negotiate()
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        Task { @MainActor [weak self] in
            guard let self = self, peripheral === self.peripheral, self.writing else { return }
            self.writing = false
            if error != nil {
                self.fail("蓝牙写入失败", retry: true)
            } else {
                self.pumpWrite()
            }
        }
    }

    nonisolated func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        Task { @MainActor [weak self] in
            guard let self = self, peripheral === self.peripheral else { return }
            self.pumpWrite()
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == WatchLink.notifyUUID, let value = characteristic.value else { return }
        Task { @MainActor [weak self] in
            guard let self = self, peripheral === self.peripheral else { return }
            self.receive(value)
        }
    }
}
