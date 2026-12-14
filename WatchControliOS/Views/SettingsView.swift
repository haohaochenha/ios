import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var link: WatchLink

    private var version: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        return build.isEmpty ? short : "\(short) (\(build))"
    }

    var body: some View {
        NavigationView {
            List {
                Section {
                    Toggle("自动重连", isOn: Binding(
                        get: { link.store.autoReconnect },
                        set: { link.automaticChanged($0) }))
                    Toggle("搜索时显示全部蓝牙设备", isOn: Binding(
                        get: { link.store.showAll },
                        set: { link.store.showAll = $0 }))
                } header: {
                    Text("连接")
                } footer: {
                    Text("关闭自动重连后，断开时不再自动重试，可以在「设备」页手动连接。")
                }
                Section {
                    Text("应用在前台时保持与手表的连接，退到后台会断开。回到前台后自动重连已保存的手表。")
                        .foregroundColor(.secondary)
                } header: {
                    Text("后台说明")
                }
                Section("关于") {
                    HStack {
                        Text("版本")
                        Spacer()
                        Text(version).foregroundColor(.secondary)
                    }
                    Text("协议和功能移植自安卓版 vssBLE 腕上控制。本版包含连接、电量与设备信息、同步时间、查找手表、表盘切换、手表应用列表和录音同步。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("设置")
        }
        .navigationViewStyle(.stack)
    }
}
