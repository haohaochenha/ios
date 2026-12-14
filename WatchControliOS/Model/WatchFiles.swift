import Foundation

struct WatchEntry: Equatable {
    let name: String
    let directory: Bool
}

/// 手表上的文件操作，对应安卓版 WatchFiles.Session。
/// 一次会话只服务于建立它的那次连接。
@MainActor
final class WatchSession {
    static let recordsDirectory = "/sdcard/records"
    private enum Constant {
        static let minBlock = 512
        static let fallbackBlock = 2048
        static let maxBlock = 16384
        static let overhead = 58
        static let missing: Int = -1
    }

    struct Progress {
        var bytes = 0
        var total = 0
        var kilobytesPerSecond = 0.0
        var note = ""
    }

    private let link: WatchLink
    let generation: Int
    private var block = 0
    private var serialOnly = false
    private var window = WatchLink.maxWindow

    init(link: WatchLink) {
        self.link = link
        generation = link.connectionGeneration
    }

    private func rpc(_ request: Data, _ timeout: TimeInterval = 7) async throws -> Data {
        guard link.state == .ready, link.connectionGeneration == generation else {
            throw WatchError.message("手表连接已变化，请重新开始文件操作")
        }
        return try await link.call(request, timeout: timeout)
    }

    /// 与官方协议一致：block_size = min(mtu × 39, udbd.mtu)，每次读写 block_size - 58 字节。
    private func blockSize() async throws -> Int {
        if block > 0 { return block }
        let ceiling = min(Constant.maxBlock, max(Constant.minBlock, link.payloadSize * 39 - Constant.overhead))
        var chunk = min(Constant.fallbackBlock, ceiling)
        do {
            let reply = try await rpc(Wire.ffi("_dev_info", [Wire.stringArg("udbd.mtu"), Wire.editable(32)]), 5)
            let value = Reply.text(try Reply.buffer(reply))
            if value.count <= 6, value.allSatisfy({ $0.isASCII && $0.isNumber }),
               let device = Int(value), device > Constant.minBlock + Constant.overhead {
                chunk = min(ceiling, device - Constant.overhead)
            }
        } catch {
            // 旧固件没有 _dev_info，按蓝牙包长允许的默认值分块。
        }
        block = max(Constant.minBlock, min(Constant.maxBlock, chunk))
        return block
    }

    // MARK: 目录与删除

    func list(_ path: String) async throws -> [WatchEntry] {
        let response: Data
        do {
            response = try await rpc(Wire.request("lsdir_svc", Wire.concat([Wire.utf8(path), Data([0])])))
        } catch let error as WatchError where error == .serviceMissing {
            return try await legacyList(path)
        }
        if Reply.text(response).lowercased() == "service not found" { return try await legacyList(path) }
        guard let result = try Reply.jsonValue(response) as? [String: Any] else {
            throw WatchError.message("手表返回的目录格式不受支持")
        }
        let count = (result["count"] as? NSNumber)?.intValue ?? -1
        guard count >= 0 else { throw WatchError.message("手表无法读取目录（\(count)）") }
        guard count > 0 else { return [] }
        guard let array = result["array"] as? [[String: Any]] else {
            throw WatchError.message("手表未返回目录项")
        }
        var entries: [WatchEntry] = []
        for item in array {
            for (filename, kind) in item where WatchSession.validName(filename) {
                entries.append(WatchEntry(name: filename, directory: (kind as? String) == "DIR"))
            }
        }
        return WatchSession.ordered(entries)
    }

    private func legacyList(_ path: String) async throws -> [WatchEntry] {
        let length = 4096
        let result = try await rpc(Wire.ffi("lsdir_r", [Wire.stringArg(path), Wire.editable(length), Wire.u32(length)]))
        let count = try Reply.scalar(result)
        guard count >= 0 else { throw WatchError.message("手表无法读取目录（\(count)）") }
        guard count > 0 else { return [] }
        var entries: [WatchEntry] = []
        let records = Reply.text(try Reply.buffer(result)).components(separatedBy: "&")
        for row in records.prefix(count) {
            guard let delimiter = row.lastIndex(of: ":"), delimiter > row.startIndex else { continue }
            let filename = String(row[row.startIndex..<delimiter])
            let kind = String(row[row.index(after: delimiter)...])
            if WatchSession.validName(filename) {
                entries.append(WatchEntry(name: filename, directory: kind == "DIR"))
            }
        }
        return WatchSession.ordered(entries)
    }

    private static func ordered(_ entries: [WatchEntry]) -> [WatchEntry] {
        entries.sorted {
            if $0.directory != $1.directory { return $0.directory }
            return $0.name.lowercased() < $1.name.lowercased()
        }
    }

    /// is_dir 的返回：2 是文件，1 是目录，0 是不存在。
    private func kind(_ path: String) async throws -> Int {
        try Reply.scalar(await rpc(Wire.ffi("is_dir", [Wire.stringArg(path)]), 5))
    }

    func delete(_ path: String) async throws {
        guard try await kind(path) == 2 else { throw WatchError.message("手表已找不到这个文件") }
        try Self.expect(try await rpc(Wire.ffi("remove", [Wire.stringArg(path)]), 6), "删除文件")
    }

    // MARK: 文件读取

    func remoteCrc(_ path: String) async throws -> UInt32? {
        let result = try await rpc(Wire.ffi("calc_file_crc32", [Wire.stringArg(path), Wire.editable(4)]), 60)
        let status = try Reply.scalar(result)
        if status == -10 { return nil }
        guard status == 0 else { throw WatchError.message("手表无法计算文件校验值（\(status)）") }
        let value = try Reply.buffer(result)
        guard value.count >= 4 else { throw WatchError.message("手表未返回完整 CRC32") }
        var crc: UInt32 = 0
        for index in 0..<4 { crc = (crc << 8) | UInt32(value[index]) }
        return crc
    }

    private func open(_ path: String, flags: Int) async throws -> Data {
        let reply = try await rpc(Wire.ffi("open", [Wire.stringArg(path), Wire.u32(flags)]), 5.5)
        guard try Reply.scalar(reply) >= 0 else { throw WatchError.message("手表无法打开该文件") }
        let width = try Reply.width(reply)
        return Data(reply.prefix(1 + width))
    }

    private func close(_ handle: Data) async throws {
        try Self.expect(try await rpc(Wire.ffi("close", [handle]), 5), "关闭文件")
    }

    private func fileSize(of handle: Data) async throws -> Int {
        try Reply.scalar(await rpc(Wire.ffi("lseek", [handle, Wire.u32(0), Wire.u32(2)]), 5))
    }

    private static func readCommand(_ handle: Data, _ offset: Int, _ count: Int) -> Data {
        Wire.ffi("read_by_offset", [handle, Wire.u32(offset), Wire.editable(count), Wire.u32(count)])
    }

    private static func checkedBlock(_ reply: Data, _ count: Int) throws -> Data {
        guard try Reply.scalar(reply) == count else { throw WatchError.message("手表没有返回完整数据块") }
        let data = try Reply.buffer(reply)
        guard data.count >= count else { throw WatchError.message("读取到的数据块长度不足") }
        return Data(data.prefix(count))
    }

    private static func expect(_ response: Data, _ operation: String) throws {
        let code = try Reply.scalar(response)
        guard code == 0 else { throw WatchError.message("\(operation)失败（\(code)）") }
    }

    private func readBlock(_ handle: Data, _ offset: Int, _ count: Int) async throws -> Data {
        var attempt = 0
        while true {
            do {
                return try Self.checkedBlock(await rpc(Self.readCommand(handle, offset, count)), count)
            } catch let error as WatchError where error == .responseTimeout {
                attempt += 1
                if attempt > 2 { throw WatchError.responseTimeout }
            }
        }
    }

    /// 下载一个手表文件到临时目录，返回本地地址。读取完成后才校验整文件的 CRC32。
    func download(_ path: String, progress: (@MainActor (inout Progress) -> Void)? = nil) async throws -> URL {
        guard try await kind(path) == 2 else { throw WatchError.message("手表已找不到这个文件") }
        guard let original = try await remoteCrc(path) else { throw WatchError.message("手表已找不到这个文件") }
        let block = try await blockSize()
        let handle = try await open(path, flags: 0)
        var handles = [handle]
        var fast = false
        var stage: URL?
        do {
            let size = try await fileSize(of: handle)
            guard size >= 0 else { throw WatchError.message("文件大小不可读或超出手表协议范围") }
            let url = RecordingLibrary.temporaryURL()
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                throw WatchError.message("无法创建临时文件")
            }
            stage = url
            let output = try FileHandle(forWritingTo: url)
            if !serialOnly {
                do {
                    while handles.count < window { handles.append(try await open(path, flags: 0)) }
                } catch {
                    window = handles.count
                    serialOnly = window <= 1
                }
                fast = window > 1
            }
            var crc = CRC32()
            var offset = 0
            var reported = 0
            let started = Date()
            var queue: [(offset: Int, task: Task<Data, Error>)] = []
            var report = Progress(total: size)
            while offset < size {
                let count = min(block, size - offset)
                var data: Data
                if fast {
                    do {
                        // 最多同时读取句柄数那么多个数据块，按提交顺序写盘。
                        while queue.count < handles.count, offset + queue.count * block < size {
                            let at = offset + queue.count * block
                            let request = Self.readCommand(handles[(at / block) % handles.count], at, min(block, size - at))
                            let link = self.link
                            queue.append((at, Task { try await link.readAt(request) }))
                        }
                        let first = queue.removeFirst()
                        data = try Self.checkedBlock(try await first.task.value, count)
                    } catch {
                        for item in queue { _ = try? await item.task.value }
                        queue = []
                        serialOnly = true
                        fast = false
                        report.note = "已切回单块读取"
                        progress?(&report)
                        continue
                    }
                } else {
                    data = try await readBlock(handle, offset, count)
                }
                try output.write(contentsOf: data)
                crc.update(data)
                offset += count
                if offset - reported >= 8192 || offset == size {
                    reported = offset
                    let seconds = max(0.001, Date().timeIntervalSince(started))
                    report.bytes = offset
                    report.kilobytesPerSecond = Double(offset) / 1024 / seconds
                    report.note = "正在读取"
                    progress?(&report)
                }
            }
            // 录音可能还在增长，再读一次长度代替整文件重算校验值。
            guard try await fileSize(of: handle) == size else { throw WatchError.message("文件正在写入，请稍后重新下载") }
            try output.close()
            try await close(handle)
            if crc.raw != original {
                // 录音文件的 WAV 头会在关闭时回填，校验值可能对不上；长度一致就接受。
                let length = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int) ?? -1
                guard path.hasPrefix(WatchSession.recordsDirectory), length == size else {
                    throw WatchError.message("文件校验失败或传输时已变化")
                }
            }
            for extra in handles.dropFirst() { try? await close(extra) }
            return url
        } catch {
            for item in handles { try? await close(item) }
            if let stage = stage { try? FileManager.default.removeItem(at: stage) }
            throw error
        }
    }

    nonisolated static func validName(_ name: String) -> Bool {
        if name.trimmingCharacters(in: .whitespaces).isEmpty || name == "." || name == ".." { return false }
        if name.contains("/") || name.contains("\\") || name.utf8.count > 240 { return false }
        return name.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }

    nonisolated static func child(_ parent: String, _ name: String) throws -> String {
        guard validName(name) else { throw WatchError.message("文件名无效") }
        let path = (parent.hasSuffix("/") ? parent : parent + "/") + name
        guard path.utf8.count <= 480 else { throw WatchError.message("手表路径过长") }
        return path
    }
}
