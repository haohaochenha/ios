import SwiftUI

/// 录音页：手表上的录音（按日期）和已同步到手机的录音。
struct RecordingsView: View {
    @EnvironmentObject var controller: WatchController
    @EnvironmentObject var link: WatchLink
    @State private var scope = 0

    private var ready: Bool { link.state == .ready && !controller.working }

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                Picker("来源", selection: $scope) {
                    Text("手表录音").tag(0)
                    Text("本机录音").tag(1)
                }
                .pickerStyle(.segmented)
                .padding()
                if let transfer = controller.transfer, transfer.total > 0 {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(transfer.note.isEmpty ? "正在读取" : transfer.note)
                            Spacer()
                            Text("\(transfer.bytes * 100 / transfer.total)%　\(String(format: "%.0f", transfer.kilobytesPerSecond)) KB/s")
                        }
                        .font(.footnote)
                        ProgressView(value: Double(transfer.bytes), total: Double(transfer.total))
                    }
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                }
                if scope == 0 { watchList } else { localList }
            }
            .navigationTitle("录音")
            .toolbar {
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    if scope == 0 {
                        Button("刷新") {
                            Task { await controller.perform { try await controller.loadRecordings() } }
                        }
                        .disabled(!ready)
                        Button("同步全部") {
                            Task { await controller.sync(controller.watchClips) }
                        }
                        .disabled(!ready || controller.watchClips.isEmpty)
                    } else {
                        Button("刷新") { controller.reloadLocal() }
                    }
                }
            }
            .alert("从手表删除这段录音？", isPresented: Binding(
                get: { controller.confirmWatchDelete != nil },
                set: { if !$0 { controller.confirmWatchDelete = nil } })) {
                Button("取消", role: .cancel) { controller.confirmWatchDelete = nil }
                Button("删除", role: .destructive) {
                    if let clip = controller.confirmWatchDelete {
                        Task { await controller.deleteOnWatch(clip) }
                    }
                    controller.confirmWatchDelete = nil
                }
            } message: {
                Text("手表上的原始录音会被删除，无法恢复。已同步到手机的副本不受影响。")
            }
            .alert("删除本机录音？", isPresented: Binding(
                get: { controller.confirmLocalDelete != nil },
                set: { if !$0 { controller.confirmLocalDelete = nil } })) {
                Button("取消", role: .cancel) { controller.confirmLocalDelete = nil }
                Button("删除", role: .destructive) {
                    if let item = controller.confirmLocalDelete {
                        Task { await controller.deleteLocal(item) }
                    }
                    controller.confirmLocalDelete = nil
                }
            } message: {
                Text(controller.confirmLocalDelete?.name ?? "")
            }
        }
        .navigationViewStyle(.stack)
        .onAppear { controller.reloadLocal() }
    }

    private var watchList: some View {
        List {
            if link.state != .ready {
                Section {
                    Text("连接手表后显示手表上的录音。").foregroundColor(.secondary)
                }
            } else if controller.watchClips.isEmpty {
                Section {
                    Text("手表上没有找到录音文件。点右上角「刷新」重新读取。").foregroundColor(.secondary)
                }
            }
            ForEach(controller.groups) { group in
                Section(header: Text(group.dated ? RecordingText.day.string(from: group.day) : "日期未知")) {
                    ForEach(group.clips) { clip in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(clip.started.map { RecordingText.time.string(from: $0) } ?? clip.stem)
                                Text(clip.wav != nil ? "WAV" : "Opus 原件，本版不能直接播放")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Button("同步") { Task { await controller.sync([clip]) } }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(!ready)
                            Button(role: .destructive) {
                                controller.confirmWatchDelete = clip
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(!ready)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private var localList: some View {
        List {
            if controller.localItems.isEmpty {
                Section {
                    Text("还没有同步到手机的录音。").foregroundColor(.secondary)
                }
            }
            ForEach(controller.localItems) { item in
                HStack(spacing: 12) {
                    Button {
                        controller.togglePlayback(item)
                    } label: {
                        Image(systemName: controller.playingURL == item.url ? "stop.circle.fill" : "play.circle.fill")
                            .font(.title2)
                    }
                    .disabled(!item.playable)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name).lineLimit(1)
                        HStack(spacing: 8) {
                            if let date = item.date { Text(RecordingText.full.string(from: date)) }
                            if let duration = item.duration { Text(RecordingLibrary.clock(duration)) }
                            Text(RecordingLibrary.size(item.size))
                        }
                        .font(.caption)
                        .foregroundColor(.secondary)
                    }
                    Spacer()
                    Button(role: .destructive) {
                        controller.confirmLocalDelete = item
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
        .listStyle(.insetGrouped)
    }
}
