import SwiftUI

struct SignInPanel: View {
    let model: MenuModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private func tr(_ en: String, _ zh: String) -> String { model.tr(en, zh) }

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: "person.crop.circle.badge.plus")
                .font(.system(size: 27, weight: .regular)).foregroundStyle(Color.accentColor)
                .frame(height: 34).accessibilityHidden(true)
            Text(tr("Add a ChatGPT account", "添加 ChatGPT 账号")).font(.system(size: 16, weight: .semibold)).padding(
                .top, 11)
            if let notice = model.notice {
                Text(notice).foregroundStyle(.orange).multilineTextAlignment(.center).font(.system(size: 13))
                    .frame(width: 320).padding(.top, 7)
            }
            Group {
                if model.signingIn {
                    SignInActions(model: model)
                } else {
                    Button(tr("Sign in with ChatGPT", "使用 ChatGPT 登录")) { model.login() }
                        .buttonStyle(SignInButton()).disabled(!model.ready || model.working)
                        .frame(width: 208)
                }
            }.frame(height: 33).padding(.top, 17)
        }.frame(maxWidth: .infinity).padding(.vertical, 23)
            .animation(reduceMotion ? nil : PanelMotion.feedback, value: model.signingIn)
    }
}

struct SignInActions: View {
    let model: MenuModel

    var body: some View {
        HStack(spacing: 12) {
            Button(model.language("cancel")) { model.cancel() }
                .keyboardShortcut(.cancelAction).buttonBorderShape(.capsule)
            if let reopen = model.reopen {
                Button(model.tr("Reopen browser", "重新打开浏览器"), action: reopen).buttonStyle(.link)
            }
        }
    }
}

private struct SignInButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13, weight: .medium))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity).frame(height: 33)
            .background(Capsule().fill(Color.accentColor))
            .opacity(!enabled ? 0.5 : configuration.isPressed ? 0.7 : 1)
            .contentShape(Capsule())
    }
}
