import SwiftUI

/// 设备页：连接状态、扫描结果和连接操作。
struct DeviceView: View {
    @EnvironmentObject var controller: WatchController
    @EnvironmentObject var link: WatchLink

    var body: some View {
        NavigationView {
            List {
                Section {
                    HStack(spacing: 12) {
                        StatusDot(state: link.state)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(link.state == .ready ? (link.name ?? "手表") : link.state.title)
                                .font(.headline)
                            Text(link.detail)
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        if let battery = controller.battery {
                            Text("\(battery)%")
                                .font(.title3.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                    if link.state == .ready, link.name != nil {
                        Text("蓝牙与手表协议已连接。应用在前台时保持连接，退到后台会断开。")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                }
                if link.state == .scanning {
                    Section("附近的手表") {
                        if link.candidates.isEmpty {
                            Text("还没有发现设备…").foregroundColor(.secondary)
                        }
                        ForEach(link.candidates) { candidate in
                            Button {
                                link.select(candidate)
                            } label: {
                                HStack {
                                    Text(candidate.name).foregroundColor(.primary)
                                    if candidate.verified {
                                        Text("手表").font(.caption2).padding(.horizontal, 6).padding(.vertical, 2)
                                            .background(Color.blue.opacity(0.15), in: Capsule())
                                    }
                                    Spacer()
                                    Text("\(candidate.signal) dBm").foregroundColor(.secondary).font(.footnote)
                                }
                            }
                        }
                    }
                }
                Section {
                    if link.state == .scanning {
                        Button("停止扫描") { link.cancelScan() }
                    } else {
                        Button("搜索手表") { link.search() }
                            .disabled(link.inLink)
                    }
                    if !link.inLink, link.state != .scanning, link.store.savedIdentifier != nil {
                        Button("连接已保存的手表") { link.openSaved() }
                    }
                    if link.state == .ready || link.state == .retrying {
                        Button("重新连接") { link.openSaved() }
                        Button("断开连接", role: .destructive) { link.disconnect(forget: false) }
                    }
                    if link.store.savedIdentifier != nil {
                        Button("移除已保存的手表", role: .destructive) { link.disconnect(forget: true) }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("设备")
        }
        .navigationViewStyle(.stack)
    }
}
