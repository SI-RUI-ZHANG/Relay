import SwiftUI

struct AccountList: View {
    let model: MenuModel
    let stack: RowStack
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drag: Drag?
    /// Unlike `onEnded`, this also resets when the system cancels the gesture.
    @GestureState private var pressing = false

    private struct Drag {
        let key: String
        let distance: CGFloat
    }
    private var settle: Animation? { reduceMotion ? nil : PanelMotion.settle }

    var body: some View {
        if stack.scrolls {
            ScrollViewReader { proxy in
                ScrollView { content.background(OverlayScroller()) }
                    .scrollIndicatorsFlash(onAppear: true)
                    .frame(height: stack.viewport)
                    .onChange(of: drag.flatMap(slot)) { _, slot in
                        if let slot { withAnimation(settle) { proxy.scrollTo(slot) } }
                    }
                    .onChange(of: model.added, initial: true) { _, added in
                        if let slot = added.flatMap(model.index) { proxy.scrollTo(slot) }
                    }
            }
        } else {
            content
        }
    }

    /// Every row has an explicit position. Dropping a row then changes the model without moving
    /// the others, which are already where the new order puts them.
    private var content: some View {
        let rows = model.rows
        let moving = drag.flatMap { model.index($0.key) }
        let lift = moving.map { stack.drag($0, by: drag?.distance ?? 0) }
        let (places, slots) = stack.layout(moving: moving, to: lift?.slot ?? 0)
        let current = model.displayedID.flatMap(model.index)
        let responding = model.respondingID
        let currentBottom = current.map { places[$0].top + places[$0].height }
        return ZStack(alignment: .top) {
            VStack(spacing: 0) {
                ForEach(slots.indices, id: \.self) { Color.clear.frame(height: slots[$0]).id($0) }
            }.accessibilityHidden(true)
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                let lifted = index == moving
                let place = places[index]
                AccountRow(
                    model: model, account: row, selected: index == current, responding: row.id == responding,
                    lifted: lifted, sorting: moving != nil,
                    move: { step in
                        withAnimation(settle) { model.move(row.id, by: step) }
                    }, drag: reorder(row.id)
                )
                .frame(height: lifted ? stack.heights[index] : place.height)
                .overlay(alignment: .top) {
                    if place.top > 0, !lifted, index != current, place.top != currentBottom {
                        Hairline().allowsHitTesting(false)
                    }
                }
                .background {
                    if lifted {
                        RoundedRectangle(cornerRadius: 10).fill(.regularMaterial).shadow(
                            color: .black.opacity(0.13), radius: 8, y: 3
                        )
                        .transition(reduceMotion ? .identity : .opacity.animation(PanelMotion.feedback))
                    }
                }
                .offset(y: lifted ? lift?.top ?? place.top : place.top)
                .zIndex(lifted ? 1 : 0)
                .transition(reduceMotion ? .identity : .opacity)
                .animation(lifted ? nil : settle, value: lift?.slot)
                .transaction { if lifted { $0.animation = nil } }
            }
        }
        .coordinateSpace(name: "rows")
        .onChange(of: pressing) { _, active in
            if !active && drag != nil { withAnimation(settle) { drag = nil } }
        }
    }

    private func slot(_ drag: Drag) -> Int? { model.index(drag.key).map { stack.drag($0, by: drag.distance).slot } }

    private func reorder(_ key: String) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .named("rows"))
            .updating($pressing) { _, pressing, _ in pressing = true }
            .onChanged { value in
                guard !model.blocked, model.rows.count > 1, drag != nil || abs(value.translation.height) >= 3 else {
                    return
                }
                drag = Drag(key: key, distance: value.translation.height)
            }
            .onEnded { value in
                guard drag?.key == key else { return }
                let destination = slot(Drag(key: key, distance: value.translation.height))
                withAnimation(settle) {
                    drag = nil
                    if let destination { model.reorder(key, to: destination) }
                }
            }
    }
}

/// A legacy scroller would take its width from every row and break the shared right rail.
private struct OverlayScroller: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default, name = NSScroller.preferredScrollerStyleDidChangeNotification
            center.removeObserver(self, name: name, object: nil)
            if window != nil {
                center.addObserver(self, selector: #selector(preferenceChanged), name: name, object: nil)
            }
            apply()
        }
        func apply() { enclosingScrollView?.scrollerStyle = .overlay }
        /// Connecting a mouse switches every scroll view to legacy scrollers. Go last.
        @objc private func preferenceChanged() {
            Task { @MainActor [weak self] in self?.apply() }
        }
    }
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.apply() }
}

/// Hugs its text up to a limit, then truncates. A maximum frame width either claims the whole
/// limit or, with a fixed size, lets a long plan name run over the email address.
struct Hug: Layout {
    let limit: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews[0].sizeThatFits(.init(width: min(proposal.width ?? limit, limit), height: proposal.height))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: .init(bounds.size))
    }
}

private struct AccountRow<Move: Gesture>: View {
    let model: MenuModel
    let account: MenuModel.Row
    let selected: Bool
    let responding: Bool
    let lifted: Bool
    let sorting: Bool
    let move: (Int) -> Void
    let drag: Move
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @State private var hoveringSwitch = false

    private var l: Language { model.language }
    private var dark: Bool { scheme == .dark }
    private var waiting: Bool { model.switching && model.requested == account.id && !selected }
    private var recovery: String { model.tr("Sign in again", "重新登录") }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 0) {
                switcher
                name
                actions
            }.padding(.leading, -5).frame(height: 34)
            meters
        }
        .padding(.horizontal, GridMetrics.inset).padding(.top, 11)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            RoundedRectangle(cornerRadius: 10)
                .fill(selected ? Color(relay: dark ? 0x1e382f : 0xe7f6ef) : Color.clear)
                .overlay {
                    if lifted || (hoveringSwitch && canActivate && !selected) {
                        RoundedRectangle(cornerRadius: 10).fill(.primary.opacity(0.05))
                    }
                }
                .padding(.horizontal, 6).padding(.vertical, 3)
                .animation(reduceMotion ? nil : PanelMotion.change, value: selected)
                .animation(reduceMotion ? nil : PanelMotion.feedback, value: hoveringSwitch)
        }
    }

    private var switchLabel: String {
        let label: String
        if !account.connected {
            label = recovery
        } else if (selected || waiting) && model.cancellableSelection != nil {
            label = model.tr("Cancel switch", "取消切换")
        } else if selected {
            label = model.tr("Current account", "当前账号")
        } else if waiting {
            label = model.tr("Switching to", "正在切换到")
        } else {
            label = model.tr("Switch to", "切换到")
        }
        return label + " " + model.accountLabel(account)
    }

    private var canActivate: Bool {
        model.enabled && !model.blocked && !sorting
            && (!account.connected || (!selected && !waiting) || model.cancellableSelection != nil)
    }

    private var switcher: some View {
        let blue = Color(relay: dark ? 0x57b1ff : 0x006fda)
        let green = Color(relay: dark ? 0x59df9a : 0x087d4b)
        let tint = selected ? green : model.enabled ? blue : Color.secondary.opacity(0.5)
        let fill =
            waiting
            ? Color(relay: dark ? 0x503b1e : 0xffefce)
            : model.enabled && !selected ? Color(relay: dark ? 0x203b52 : 0xe2efff) : .clear
        return Button(action: activate) {
            ZStack {
                Image(systemName: "repeat")
                    .font(.system(size: selected ? 15 : 12, weight: .bold))
                    .transaction { $0.animation = nil }
                    .foregroundStyle(tint)
                    .opacity(waiting ? 0 : 1)
                if waiting {
                    Hourglass(animate: model.panelOpen && !reduceMotion)
                        .foregroundStyle(Color(relay: dark ? 0xffc35c : 0xa66100))
                        .transition(reduceMotion ? .identity : .opacity)
                }
            }
            .frame(width: 30, height: 24)
            .background(fill, in: RoundedRectangle(cornerRadius: 7))
            .animation(reduceMotion ? nil : PanelMotion.change, value: waiting)
            .animation(reduceMotion ? nil : PanelMotion.change, value: selected)
            .padding(5).contentShape(Rectangle())
        }
        .buttonStyle(ToolbarPress())
        .onKeyPress(.return) {
            activate(); return .handled
        }
        .disabled(!canActivate)
        .onHover { hoveringSwitch = $0 }
        .help(switchLabel).accessibilityLabel(switchLabel)
        .allowsHitTesting(model.enabled || selected)
        .accessibilityHidden(!model.enabled && !selected)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func activate() {
        guard canActivate else { return }
        if !account.connected {
            model.login(account)
        } else if selected || waiting {
            if let current = model.cancellableSelection { model.choose(current) }
        } else {
            model.choose(account)
        }
    }

    @ViewBuilder private var name: some View {
        let title = HStack(spacing: 9) {
            Text(verbatim: account.email).lineLimit(1).truncationMode(.middle)
                .font(.system(size: 14, weight: selected ? .semibold : .medium))
                .foregroundStyle(Color(relay: dark ? 0xeeeeef : 0x242426))
            if model.sharedEmail(account), let workspace = account.workspace {
                Hug(limit: 90) {
                    Text(verbatim: workspace).font(.system(size: 12, weight: .medium))
                        .lineLimit(1).truncationMode(.middle)
                }.layoutPriority(1)
            }
            Hug(limit: 76) {
                Text(verbatim: account.plan).font(.system(size: 11.5))
                    .foregroundStyle(.secondary).lineLimit(1)
            }.layoutPriority(1)
            if selected {
                Image(systemName: "waveform").foregroundStyle(.green)
                    .opacity(responding ? 1 : 0)
                    .animation(reduceMotion ? nil : PanelMotion.feedback, value: responding)
                    .accessibilityLabel(model.tr("Responding", "响应中"))
                    .accessibilityHidden(!responding)
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 5).padding(.trailing, 8)
        .frame(height: 34).contentShape(Rectangle())
        .accessibilityElement(children: .combine)

        if model.rows.count > 1 && !model.blocked {
            title.gesture(drag)
                .modifier(ReorderCursor(lifted: lifted))
                .focusable(interactions: .activate)
                .onMoveCommand { direction in
                    if direction == .up { move(-1) } else if direction == .down { move(1) }
                }
                .accessibilityAdjustableAction { move($0 == .increment ? 1 : -1) }
                .accessibilityHint(l("move"))
                .help(
                    model.sharedEmail(account)
                        ? account.resetLabel + "\n" + l("move") : model.tr("Drag to reorder", "拖动排序"))
        } else {
            title.help(model.accountLabel(account))
        }
    }

    private var meters: some View {
        VStack(alignment: .leading, spacing: GridMetrics.meterStep - 16) {
            if let usage = account.usage, !usage.windows.isEmpty {
                ForEach(Array(usage.windows.enumerated()), id: \.offset) { _, window in
                    UsageMeter(
                        window: window, language: l, now: model.now,
                        stale: account.usageFailed || !usage.isFresh(at: model.now), selected: selected
                    )
                    .id(window.minutes)
                }
            } else if !account.connected {
                Button(recovery) { model.login(account) }
                    .buttonStyle(.link).disabled(model.blocked).frame(height: 16)
            } else if !account.usageFailed {
                Text(account.loading ? model.tr("Checking…", "读取中…") : model.tr("Usage unavailable", "暂无额度数据"))
                    .foregroundStyle(.secondary).frame(height: 16)
            }
            if account.usageFailed {
                HStack {
                    Text(model.tr("Couldn’t load usage", "无法读取额度")).foregroundStyle(.secondary)
                    Spacer()
                    if account.loading {
                        Text(l("retrying")).foregroundStyle(.secondary)
                    } else {
                        Button(model.tr("Retry", "重试")) { model.refresh(account) }
                            .buttonStyle(.link).accessibilityHint(l("refresh"))
                            .disabled(!model.canRefresh(account.id))
                    }
                }.frame(height: 16)
                    .transition(reduceMotion ? .identity : .opacity.animation(PanelMotion.change))
            }
        }.font(.system(size: 12))
            .animation(reduceMotion ? nil : PanelMotion.feedback, value: account.loading)
    }

    private var actions: some View {
        HStack(spacing: 3) {
            if let resets = account.usage?.resets, resets.count > 0 {
                ResetButton(model: model, account: account, inventory: resets)
                    .transition(reduceMotion ? .identity : .opacity.animation(PanelMotion.change))
            }
            SymbolButton(
                symbol: "rectangle.portrait.and.arrow.right", label: model.tr("Sign out", "退出账号"), highlight: .red
            ) {
                model.signOut(account)
            }
            .buttonStyle(.plain).disabled(!model.canSignOut(account.id))
        }.padding(.trailing, -5)
    }
}

private struct ReorderCursor: ViewModifier {
    let lifted: Bool

    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.pointerStyle(lifted ? .grabActive : .grabIdle)
        } else {
            content.onContinuousHover { phase in
                switch phase {
                case .active: (lifted ? NSCursor.closedHand : NSCursor.openHand).set()
                case .ended: NSCursor.arrow.set()
                }
            }
        }
    }
}

private struct Hourglass: View {
    let animate: Bool
    @State private var degrees = 0.0

    var body: some View {
        Image(systemName: "hourglass").font(.system(size: 14, weight: .medium))
            .rotationEffect(.degrees(degrees))
            .task(id: animate) {
                guard animate else { return }
                do {
                    try await Task.sleep(for: .milliseconds(1190))
                    while !Task.isCancelled {
                        withAnimation(.timingCurve(0.45, 0, 0.25, 1, duration: 0.46)) { degrees += 180 }
                        try await Task.sleep(for: .milliseconds(1650))
                    }
                } catch {}
            }
    }
}
