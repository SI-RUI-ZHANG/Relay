import SwiftUI

enum PanelMotion {
    static let resize = 0.18
    static let layout = Animation.easeOut(duration: resize)
    static let settle = Animation.timingCurve(0.2, 0.78, 0.28, 1, duration: 0.16)
    static let feedback = Animation.easeOut(duration: 0.1)
    static let change = Animation.easeOut(duration: 0.14)
    static let meter = Animation.timingCurve(0.23, 0.78, 0.32, 1, duration: 0.36)
}

struct Hairline: View {
    @Environment(\.displayScale) private var scale
    var body: some View {
        Rectangle().fill(.primary.opacity(0.14)).frame(height: 1 / scale)
            .padding(.horizontal, GridMetrics.inset)
    }
}

struct ToolbarPress: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.92 : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(reduceMotion ? nil : PanelMotion.feedback, value: configuration.isPressed)
    }
}

private struct SymbolFace: View {
    let symbol: String
    var highlight = Color.primary
    var refreshing = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hover = false
    @State private var angle = 0.0

    var body: some View {
        let active = enabled && hover
        let spin = refreshing && !reduceMotion
        Image(systemName: symbol).font(.system(size: 14))
            .frame(width: 28, height: 28)
            .rotationEffect(.degrees(angle))
            .foregroundStyle(refreshing ? Color.orange : active ? highlight : .secondary)
            .background(Circle().fill(highlight.opacity(active ? 0.1 : 0)))
            .animation(reduceMotion ? nil : PanelMotion.feedback, value: active)
            .animation(reduceMotion ? nil : PanelMotion.change, value: refreshing)
            .contentShape(Circle()).onHover { hover = $0 }
            .task(id: spin) {
                if spin {
                    while !Task.isCancelled {
                        withAnimation(.linear(duration: 0.18)) { angle += 90 }
                        try? await Task.sleep(for: .milliseconds(180))
                    }
                } else {
                    let rest = (angle / 360).rounded(.up) * 360
                    guard rest != angle else { return }
                    let duration = 0.12 + (rest - angle) / 1000
                    withAnimation(reduceMotion ? nil : .easeOut(duration: duration)) { angle = rest }
                }
            }
    }
}

struct SymbolButton: View {
    let symbol: String
    let label: String
    var highlight = Color.primary
    var refreshing = false
    let action: () -> Void
    var body: some View {
        Button(action: action) { SymbolFace(symbol: symbol, highlight: highlight, refreshing: refreshing) }
            .accessibilityLabel(label).help(label)
    }
}

struct RelayPanel: View {
    let model: MenuModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var l: Language { model.language }
    private func tr(_ en: String, _ zh: String) -> String { model.tr(en, zh) }
    @Environment(\.displayScale) private var scale
    private var setup: Bool { model.rows.isEmpty }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                if setup {
                    Text(verbatim: "Relay").font(.system(size: 16, weight: .semibold))
                }
                if model.demo {
                    Text(l("demo")).font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary).padding(
                        .horizontal, 6
                    ).padding(.vertical, 1).background(Capsule().fill(.primary.opacity(0.06)))
                }
                Group {
                    if let failure = model.setupFailure, !model.signingIn {
                        HStack {
                            Text(failure)
                            Button(tr("Retry", "重试")) { Task { await model.start() } }
                                .buttonStyle(.link).disabled(model.blocked)
                        }
                    } else if !setup && model.signingIn {
                        SignInActions(model: model)
                    } else if !setup {
                        if let notice = model.notice {
                            Button {
                                model.notice = nil
                            } label: {
                                Text(notice).multilineTextAlignment(.leading).help(notice)
                            }.buttonStyle(.plain)
                        } else if model.working || !model.ready {
                            ProgressView().controlSize(.small)
                        } else if model.switching {
                            Text(model.switchLabel)
                        }
                    }
                }.font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2).minimumScaleFactor(0.85)
                Spacer(minLength: 0)
                HStack(spacing: 2) {
                    Menu {
                        ForEach(Language.allCases, id: \.rawValue) { lang in
                            Button {
                                model.english = lang == .english
                            } label: {
                                if lang == l { Label(lang.title, systemImage: "checkmark") } else { Text(lang.title) }
                            }
                        }
                    } label: {
                        SymbolFace(symbol: "globe")
                    }.menuStyle(.button).menuIndicator(.hidden).fixedSize().help(l("language"))
                    if !setup {
                        let manual = model.panelOpen && model.refreshing == .manual
                        SymbolButton(
                            symbol: "arrow.clockwise", label: l(manual ? "refreshing" : "refresh"), refreshing: manual
                        ) { model.refresh() }
                        .id(!model.panelOpen && model.refreshing == .manual)
                        .keyboardShortcut("r")
                        .disabled(model.refreshing != nil || !model.rows.contains { model.canRefresh($0.id) })
                        SymbolButton(symbol: "plus", label: l("add")) { model.login() }.disabled(
                            !model.ready || model.blocked || model.switching || model.demo)
                    }
                    SymbolButton(symbol: "power", label: l("quit"), highlight: .red) { model.quit() }.keyboardShortcut(
                        "q"
                    ).disabled(model.working && !model.signingIn)
                }.buttonStyle(ToolbarPress())
            }.padding(.leading, GridMetrics.inset).padding(.trailing, GridMetrics.inset - 5).frame(
                height: GridMetrics.header)
            Hairline()
            ZStack(alignment: .top) {
                if setup {
                    SignInPanel(model: model).transition(page)
                } else {
                    accounts.transition(page)
                }
            }
            .animation(reduceMotion ? nil : PanelMotion.layout, value: setup)
        }.environment(\.locale, l.locale).frame(width: GridMetrics.width).fixedSize(horizontal: false, vertical: true)
            .task(id: model.panelOpen) {
                guard !model.demo, model.panelOpen else { return }
                while !Task.isCancelled {
                    await model.refreshActivity()
                    try? await Task.sleep(for: .seconds(1))
                }
            }
    }

    private var page: AnyTransition {
        reduceMotion
            ? .identity
            : .asymmetric(
                insertion: .opacity.animation(PanelMotion.change),
                removal: .opacity.animation(.easeOut(duration: 0.06)))
    }

    private var accounts: some View {
        let stack = RowStack(heights: model.rows.map(GridMetrics.height))
        return VStack(spacing: 0) {
            AccountList(model: model, stack: stack)
            Hairline()
            footer
        }
        .animation(reduceMotion ? nil : PanelMotion.layout, value: stack.heights)
        .frame(height: stack.viewport + GridMetrics.footer + 1 / scale, alignment: .top)
    }

    private var footer: some View {
        @Bindable var model = model
        return HStack(spacing: 0) {
            Toggle(l("autoResume"), isOn: $model.autoResume)
                .toggleStyle(FooterSwitchStyle(help: model)).fixedSize().disabled(model.committing)
            Spacer(minLength: 6)
            if model.restartPhase.pending {
                RestartRow(model: model)
                Spacer(minLength: 6)
            }
            Toggle(
                tr("Open at Login", "登录 Mac 时启动"),
                isOn: Binding(
                    get: { model.loginItem }, set: { model.setLoginItem($0) })
            )
            .toggleStyle(FooterSwitchStyle()).fixedSize()
            .disabled(model.committing || model.changingLoginItem)
        }.font(.system(size: 12))
            .padding(.horizontal, GridMetrics.inset).frame(height: GridMetrics.footer)
            .animation(reduceMotion ? nil : PanelMotion.change, value: model.restartPhase.pending)
    }
}

private struct FooterSwitchStyle: ToggleStyle {
    var help: MenuModel?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var drag: CGFloat?

    func makeBody(configuration: Configuration) -> some View {
        let travel: CGFloat = 13
        let origin = configuration.isOn ? travel : 0
        let pressed = drag.map { abs($0) < 3 } == true
        let extra: CGFloat = pressed && !reduceMotion ? 2 : 0
        let offset = min(travel, max(0, origin + (pressed ? 0 : drag ?? 0)))
        let on = offset >= travel / 2
        let gray = scheme == .dark ? Color(white: 0.38) : Color(white: 0.73)
        let slide = DragGesture(minimumDistance: 0)
            .updating($drag) { value, distance, _ in distance = value.translation.width }
            .onEnded { value in
                let delta = value.translation
                if abs(delta.width) < 3 {
                    if abs(delta.height) < 3 { configuration.isOn.toggle() }
                } else {
                    configuration.isOn = origin + delta.width >= travel / 2
                }
            }
        return HStack(spacing: help == nil ? 8 : 2) {
            configuration.label.foregroundStyle(.secondary)
                .frame(minHeight: 36).contentShape(Rectangle()).gesture(slide)
                .accessibilityHidden(true)
            if let help { AutoResumeHelp(model: help) }
            Capsule().fill(on ? Color.blue : gray)
                .frame(width: 32, height: 19)
                .overlay(alignment: .leading) {
                    Capsule().fill(.white).frame(width: 16 + extra, height: 16)
                        .shadow(color: .black.opacity(0.12), radius: 1, y: 0.5)
                        .offset(x: 1.5 + offset * (travel - extra) / travel)
                }
                .animation(reduceMotion ? nil : PanelMotion.feedback, value: pressed)
                .animation(
                    reduceMotion || drag != nil ? nil : .timingCurve(0.2, 0.72, 0.23, 1, duration: 0.17), value: offset
                )
                .frame(minHeight: 36).contentShape(Rectangle()).gesture(slide)
                .focusable(interactions: .activate)
                .onKeyPress(keys: [.return, .space]) { _ in
                    configuration.isOn.toggle(); return .handled
                }
                .accessibilityRepresentation {
                    Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch)
                }
        }
    }
}

private struct AutoResumeHelp: View {
    let model: MenuModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @State private var inset: CGFloat = 0
    @State private var overIcon = false
    @State private var overHelp = false
    @State private var presented = false
    @State private var fading = false
    private var l: Language { model.language }

    var body: some View {
        Button {
            presented.toggle()
            if !presented { overIcon = false; overHelp = false }
            fading = false
        } label: {
            Image(systemName: "exclamationmark.circle")
                .font(.system(size: 12))
                .foregroundStyle(presented ? Color.primary : .secondary)
                .frame(width: 18, height: 32).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(l("autoResumeAbout"))
        .onGeometryChange(for: CGFloat.self) {
            $0.frame(in: .global).minX
        } action: {
            inset = $0 - 10
        }
        .onHover { overIcon = $0 }
        .task(id: overIcon || overHelp) {
            do {
                if overIcon || overHelp {
                    if !presented { try await Task.sleep(for: .milliseconds(170)) }
                    guard model.panelOpen && model.resetAccountID == nil else { return }
                    fading = false
                    presented = true
                } else if presented {
                    try await Task.sleep(for: .milliseconds(110))
                    if !reduceMotion {
                        fading = true
                        try await Task.sleep(for: .milliseconds(75))
                    }
                    presented = false
                    fading = false
                }
            } catch {}
        }
        .overlay(alignment: .bottomLeading) {
            if presented {
                bubble
                    .opacity(fading ? 0 : 1)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.075), value: fading)
                    .offset(x: -inset, y: -32)
                    .transition(reduceMotion ? .identity : .asymmetric(insertion: .opacity, removal: .identity))
            }
        }
        .animation(reduceMotion ? nil : PanelMotion.feedback, value: presented)
        .onChange(of: model.panelOpen && model.resetAccountID == nil) { _, available in
            if !available { presented = false; overIcon = false; overHelp = false; fading = false }
        }
    }

    private var bubble: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(l("autoResumeSummary")).foregroundStyle(.primary)
            if let url = l.readmeURL {
                Link(l("learnMore"), destination: url)
            }
        }
        .font(.system(size: 13))
        .frame(width: 240, alignment: .leading)
        .padding(14)
        .background {
            ZStack(alignment: .bottomLeading) {
                RoundedRectangle(cornerRadius: 14)
                RoundedRectangle(cornerRadius: 2).frame(width: 12, height: 12)
                    .rotationEffect(.degrees(45)).offset(x: inset + 3, y: 5)
            }
            .foregroundStyle(Color(relay: scheme == .dark ? 0x363638 : 0xffffff))
            .compositingGroup().shadow(color: .black.opacity(0.18), radius: 9, y: 3)
        }
        .padding(.bottom, 9)
        .fixedSize()
        .contentShape(Rectangle()).onHover { overHelp = $0 }
    }
}
