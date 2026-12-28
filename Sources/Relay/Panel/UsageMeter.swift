import SwiftUI

extension Color {
    init(relay hex: UInt32) {
        self.init(
            .sRGB, red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255,
            blue: Double(hex & 0xff) / 255)
    }
}

struct GridMetrics {
    static let width: CGFloat = 434
    static let inset: CGFloat = 20
    static let header: CGFloat = 54
    static let footer: CGFloat = 46
    static let rowHeight: CGFloat = 87
    static let meterStep: CGFloat = 26
    static func height(_ account: MenuModel.Row) -> CGFloat {
        let meters = (account.usage?.windows.count ?? 0) + (account.usageFailed ? 1 : 0)
        return rowHeight + CGFloat(max(0, meters - 1)) * meterStep
    }
}

struct UsageMeter: View {
    let window: QuotaWindow
    let language: Language
    let now: Date
    let stale: Bool
    let selected: Bool
    @Environment(\.displayScale) private var scale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    private var dark: Bool { scheme == .dark }
    private var track: Color {
        if selected { return Color(relay: dark ? 0x375047 : 0xcfe6db) }
        return Color(relay: dark ? 0x3e4043 : 0xe6e8ec)
    }
    private var tint: Color {
        if stale { return .secondary }
        if window.remaining < 10 { return Color(relay: dark ? 0xffad53 : 0xc16606) }
        return Color(relay: dark ? 0x3d9cff : 0x147ee8)
    }
    private var figure: Color {
        if stale { return .secondary }
        if window.remaining == 0 { return .red }
        return window.remaining < 10 ? tint : Color(relay: dark ? 0xeeeeef : 0x242426)
    }
    private var reset: String {
        guard let at = window.reset else { return language("unknownTime") }
        return at > now ? language("resetAt", language.date(at, now: now)) : language("checking")
    }
    private var info: String {
        var lines: [String] = []
        if let pace = window.pace(at: now) {
            lines.append(language("pace", Int((pace * 100).rounded()), Int(window.remaining.rounded())))
        }
        if let at = window.reset, at > now {
            lines.append(
                language(
                    "resetDetail", language.date(at, now: now, full: true),
                    language.countdown(at.timeIntervalSince(now))))
        } else {
            lines.append(reset)
        }
        if stale { lines.append(language("stale")) }
        return lines.joined(separator: "\n")
    }
    var body: some View {
        let name = language.quotaName(window.minutes)
        let details = info
        HStack(spacing: 0) {
            HStack(spacing: 0) {
                Text(name).foregroundStyle(Color(relay: dark ? 0xb7b9be : 0x54565d))
                Spacer(minLength: 4)
                Text("\(Int(window.remaining.rounded()))%")
                    .font(.system(size: 13, weight: .medium).monospacedDigit())
                    .foregroundStyle(figure)
                    .contentTransition(reduceMotion ? .identity : .numericText(value: window.remaining))
            }.frame(width: language == .english ? 84 : 74).padding(.trailing, 16)
            GeometryReader { geometry in
                let width = geometry.size.width
                ZStack(alignment: .leading) {
                    Capsule().fill(track).frame(height: 4)
                    Capsule().fill(tint)
                        .frame(width: max(0, width * window.remaining / 100), height: 4)
                    if let pace = window.pace(at: now) {
                        let x = (width * pace * scale).rounded() / scale - 0.75
                        let background =
                            selected ? Color(relay: dark ? 0x1e382f : 0xe7f6ef) : Color(nsColor: .windowBackgroundColor)
                        Capsule().fill(Color(relay: dark ? 0xb0b4ba : 0x646973)).frame(width: 1.5, height: 8)
                            .background(Capsule().fill(background).padding(-1))
                            .offset(x: max(0, min(width - 1.5, x)))
                    }
                }.frame(height: geometry.size.height)
            }
            Text(reset).monospacedDigit().foregroundStyle(Color(relay: dark ? 0xa0a1a8 : 0x6c7179))
                .frame(width: 106, alignment: .trailing).padding(.leading, 8)
        }
        .animation(reduceMotion ? nil : PanelMotion.meter, value: window.remaining)
        .font(.system(size: 12)).lineLimit(1).minimumScaleFactor(0.8)
        .frame(height: 16).contentShape(Rectangle()).help(details)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(language("usageLabel", name, Int(window.remaining.rounded())))
        .accessibilityValue(details)
    }
}
