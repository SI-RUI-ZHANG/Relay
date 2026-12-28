import SwiftUI

struct ResetButton: View {
    let model: MenuModel
    let account: MenuModel.Row
    let inventory: Inventory
    @State private var dismissalClick: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hover = false
    /// Outlives the presentation, so that the content does not change while it fades out.
    @State private var preview: ResetCredit?
    private var showing: Bool { model.resetAccountID == account.id }
    private var l: Language { model.language }
    private var credits: [ResetCredit] { inventory.available(at: model.now) }
    private var urgent: Bool { (credits.first?.expires ?? .distantFuture).timeIntervalSince(model.now) < 86400 }
    private var click: Int? {
        guard let event = NSApp.currentEvent, event.type == .leftMouseDown || event.type == .leftMouseUp else {
            return nil
        }
        return event.eventNumber
    }

    private var presented: Binding<Bool> {
        Binding(
            get: { showing },
            set: { value in
                guard showing && !value else { return }
                dismissalClick = click
                model.resetAccountID = nil
            })
    }

    var body: some View {
        Button {
            // A second click closes the confirmation. Its mouse-down may already have done so.
            if showing { model.resetAccountID = nil; return }
            defer { dismissalClick = nil }
            if let dismissalClick, dismissalClick == click { return }
            // Pin the exact credit presented. Never re-target an open confirmation after refresh.
            preview = inventory.next(at: Date())
            model.resetAccountID = account.id
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "clock.arrow.circlepath").font(.system(size: 12))
                Text(verbatim: String(inventory.count)).monospacedDigit().font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .contentTransition(reduceMotion ? .identity : .numericText(value: Double(inventory.count)))
                    .animation(reduceMotion ? nil : PanelMotion.meter, value: inventory.count)
            }
            .frame(width: 39, height: 24)
            .foregroundStyle(urgent ? Color.orange : .secondary)
            .background(RoundedRectangle(cornerRadius: 8).fill(.primary.opacity(hover || showing ? 0.065 : 0)))
            .animation(reduceMotion ? nil : PanelMotion.feedback, value: hover)
            .contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hover = $0 }.disabled(model.blocked)
            .help(l("creditHint", inventory.count, credits.first.map(expiration) ?? l("creditUnknown")))
            .accessibilityLabel(l("creditTitle") + ", " + l("credits", inventory.count))
            .popover(isPresented: presented, arrowEdge: .bottom) { confirmation }
    }

    private func expiration(_ credit: ResetCredit) -> String {
        guard let date = credit.expires else { return l("noExpiry") }
        return l("expires", l.date(date, now: model.now))
    }
    private var confirmation: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(l("resetTitle")).font(.system(size: 14, weight: .semibold))
                Spacer()
                Text(l("credits", inventory.count)).foregroundStyle(.secondary)
            }
            Text(account.resetLabel).lineLimit(2).truncationMode(.middle).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let credit = preview, credit == inventory.next(at: model.now), account.mayReset(at: model.now) {
                if let information = credit.detail ?? credit.title {
                    Text(verbatim: information).font(.callout).lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true).help(information)
                }
                ForEach(credits.prefix(5)) { item in
                    Divider()
                    HStack {
                        Text(expiration(item)).monospacedDigit()
                        Spacer()
                        if item == credit {
                            Text(l("useFirst")).foregroundStyle(urgent ? Color.orange : .secondary)
                        }
                    }.lineLimit(1).minimumScaleFactor(0.85)
                }
                HStack {
                    Button {
                        model.resetAccountID = nil
                    } label: {
                        Text(l("cancel")).frame(maxWidth: .infinity)
                    }
                    .keyboardShortcut(.cancelAction)
                    Button {
                        guard !model.blocked, !model.switching else { return }
                        model.resetAccountID = nil
                        model.redeem(account, credit)
                    } label: {
                        Text(l("resetNow")).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).disabled(model.blocked || model.switching)
                }.controlSize(.large)
            } else {
                Text(l("creditUnknown")).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(l("refresh")) {
                    model.resetAccountID = nil; model.refresh(account)
                }.disabled(!model.canRefresh(account.id))
            }
        }.font(.system(size: 12)).frame(width: 250).padding(16).environment(\.locale, l.locale)
    }
}
