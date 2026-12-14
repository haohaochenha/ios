import SwiftUI

/// 控制页：需要连接手表后才能使用的功能。
struct ControlView: View {
    @EnvironmentObject var controller: WatchController
    @EnvironmentObject var link: WatchLink

    private var ready: Bool { link.state == .ready && !controller.working }

    var body: some View {
        NavigationView {
            List {
                if link.state != .ready {
                    Section {
                        HStack(spacing: 8) {
                            StatusDot(state: link.state)
                            Text(link.state == .ready ? "" : "请先在「设备」页连接手表")
                                .foregroundColor(.secondary)
                        }
                    }
                }
                Section("电量与设备") {
                    Button("读取电量") { Task { await controller.perform { try await controller.queryBattery() } } }
                    Button("设备信息与数量上限") { Task { await controller.perform { try await controller.loadDeviceInfo() } } }
                    Button("同步手机时间到手表") { Task { await controller.perform { try await controller.syncTime() } } }
                }
                Section("查找") {
                    Button("让手表响铃") { Task { await controller.perform { try await controller.findWatch(true) } } }
                    Button("停止查找") { Task { await controller.perform { try await controller.findWatch(false) } } }
                }
                Section {
                    Button("读取表盘列表") { Task { await controller.perform { try await controller.loadDials() } } }
                    ForEach(controller.dials) { dial in
                        Button {
                            controller.confirmDial = dial
                        } label: {
                            HStack {
                                Text(dial.name).foregroundColor(.primary)
                                Spacer()
                                if dial.current {
                                    Text("使用中").foregroundColor(.secondary).font(.footnote)
                                } else {
                                    Image(systemName: "chevron.right").foregroundColor(.secondary).font(.footnote)
                                }
                            }
                        }
                        .disabled(dial.current)
                    }
                } header: {
                    Text("表盘")
                } footer: {
                    Text("点按表盘名称切换。只有手表已安装的表盘可以切换。")
                }
                Section {
                    Button("读取手表应用") { Task { await controller.perform { try await controller.loadApps() } } }
                    ForEach(controller.apps) { app in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.name)
                            Text(app.id).font(.caption).foregroundColor(.secondary)
                        }
                    }
                } header: {
                    Text("手表应用")
                }
                Section("版本与存储") {
                    Button("存储卡容量") { Task { await controller.perform { try await controller.loadStorage() } } }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("控制")
            .disabled(!ready)
            .sheet(item: $controller.report) { report in
                NavigationView {
                    ScrollView {
                        Text(report.text)
                            .font(.system(.footnote, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                    }
                    .navigationTitle(report.title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("关闭") { controller.report = nil }
                        }
                    }
                }
            }
            .alert("切换表盘？", isPresented: Binding(get: { controller.confirmDial != nil },
                                                     set: { if !$0 { controller.confirmDial = nil } })) {
                Button("取消", role: .cancel) { controller.confirmDial = nil }
                Button("切换") {
                    if let dial = controller.confirmDial {
                        Task { await controller.perform { try await controller.applyDial(dial) } }
                    }
                    controller.confirmDial = nil
                }
            } message: {
                Text(controller.confirmDial?.name ?? "")
            }
        }
        .navigationViewStyle(.stack)
    }
}
