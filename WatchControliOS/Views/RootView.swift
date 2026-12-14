import SwiftUI

struct RootView: View {
    @EnvironmentObject var controller: WatchController

    var body: some View {
        TabView {
            DeviceView()
                .tabItem { Label("设备", systemImage: "watchface") }
            ControlView()
                .tabItem { Label("控制", systemImage: "slider.horizontal.3") }
            RecordingsView()
                .tabItem { Label("录音", systemImage: "waveform") }
            SettingsView()
                .tabItem { Label("设置", systemImage: "gearshape") }
        }
        .overlay(alignment: .bottom) {
            if !controller.note.isEmpty {
                Text(controller.note)
                    .font(.footnote)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(controller.noteIsError ? Color.red.opacity(0.9) : Color.gray.opacity(0.92), in: Capsule())
                    .foregroundColor(.white)
                    .padding(.bottom, 56)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: controller.note)
    }
}

/// 连接状态用的小圆点。
struct StatusDot: View {
    let state: LinkState

    var color: Color {
        switch state {
        case .ready: return .green
        case .idle: return .gray
        case .error: return .red
        case .scanning, .connecting, .negotiating, .retrying: return .orange
        }
    }

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 10, height: 10)
    }
}

extension LinkState {
    var title: String {
        switch self {
        case .idle: return "未连接"
        case .scanning: return "搜索中"
        case .connecting: return "连接中"
        case .negotiating: return "验证协议"
        case .ready: return "已连接"
        case .retrying: return "等待重连"
        case .error: return "连接出错"
        }
    }
}

enum RecordingText {
    static let time: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    static let day: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy年M月d日 EEEE"
        return formatter
    }()

    static let full: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy年M月d日 HH:mm"
        return formatter
    }()
}
