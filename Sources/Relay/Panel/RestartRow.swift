import SwiftUI

struct RestartRow: View {
    let model: MenuModel
    private var phase: RestartPhase { model.restartPhase }
    private func tr(_ en: String, _ zh: String) -> String { model.tr(en, zh) }
    private var blocked: Bool { phase == .blocked || !model.hasLogin }
    private var disabledHelp: String {
        if !model.hasLogin { return tr("Sign in again to open ChatGPT.", "请先重新登录账号。") }
        return tr("A task is running. Restart will be available when it finishes.", "任务运行中，结束后可重启。")
    }
    private var text: String {
        switch phase {
        case .checking: return tr("Checking active tasks…", "正在检查任务…")
        case .ready, .blocked: return tr("Restart ChatGPT", "重启 ChatGPT")
        case .open: return tr("Open ChatGPT", "打开 ChatGPT")
        case .connected: return ""
        case .opening: return tr("Opening ChatGPT…", "正在打开 ChatGPT…")
        }
    }
    var body: some View {
        HStack(spacing: 0) {
            if phase == .ready || phase == .open || blocked {
                Button {
                    if model.demo { model.restartPhase = .connected } else { model.openDesktop() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: phase == .open ? "arrow.up.forward.app" : "arrow.clockwise")
                            .accessibilityHidden(true)
                        Text(text).fontWeight(.semibold).lineLimit(1)
                    }
                }
                .buttonStyle(RestartStyle(blocked: blocked))
                .fixedSize().disabled(blocked || model.blocked || model.switching)
                .help(blocked ? disabledHelp : "")
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).frame(width: 15)
                    Text(text).lineLimit(1).minimumScaleFactor(0.85)
                }
            }
        }
    }
}

private struct RestartStyle: ButtonStyle {
    let blocked: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let dark = scheme == .dark
        configuration.label
            .padding(.horizontal, 9).frame(height: 26)
            .foregroundStyle(blocked ? Color(relay: dark ? 0xb6b6ba : 0x68686e) : .white)
            .background(blocked ? Color(relay: dark ? 0x38383a : 0xededf0) : .blue, in: Capsule())
            .contentShape(Capsule())
            .opacity(!enabled && !blocked ? 0.5 : configuration.isPressed ? 0.82 : 1)
    }
}
