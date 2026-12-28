import Foundation

enum Language: String, CaseIterable {
    case english = "en"
    case chinese = "zh-Hans"

    var locale: Locale { Locale(identifier: rawValue) }
    var title: String { self == .chinese ? "简体中文" : "English" }

    private static let resources: Bundle? = {
        // Resolve within the signed app (or beside a SwiftPM executable). Never ship
        // SwiftPM's generated fallback to a developer's absolute build directory.
        let url =
            Bundle.main.url(forResource: "Relay_Relay", withExtension: "bundle")
            ?? Bundle.main.bundleURL.appending(path: "Relay_Relay.bundle")
        #if DEBUG
            // Tests run inside SwiftPM's helper. Their resources are beside the test bundle.
            let beside = Bundle(for: MenuModel.self).bundleURL.deletingLastPathComponent()
            let found = Bundle(url: url) ?? Bundle(url: beside.appending(path: "Relay_Relay.bundle"))
        #else
            let found = Bundle(url: url)
        #endif
        return found
    }()

    private static let translations: [Self: Bundle] = {
        guard let resources else { return [:] }
        var result = [Self: Bundle]()
        for option in allCases {
            for name in [option.rawValue, option.rawValue.lowercased()] {
                if let path = resources.url(forResource: name, withExtension: "lproj"), let bundle = Bundle(url: path) {
                    result[option] = bundle
                    break
                }
            }
        }
        return result
    }()

    func callAsFunction(_ key: String, _ values: CVarArg...) -> String {
        let raw = Self.translations[self]?.localizedString(forKey: key, value: nil, table: nil) ?? key
        return values.isEmpty ? raw : String(format: raw, locale: locale, arguments: values)
    }

    var readmeURL: URL? {
        Self.resources?.url(forResource: self == .english ? "README" : "README.zh-CN", withExtension: "md")
    }

    func quotaName(_ minutes: Int?) -> String {
        guard let minutes, minutes > 0 else { return self("quota") }
        switch minutes {
        case 300: return self("fiveHours")
        case 1440: return self("daily")
        case 10080: return self("weekly")
        case let m where m % 1440 == 0: return self("days", m / 1440)
        case let m where m % 60 == 0: return self("hours", m / 60)
        default: return self("minutes", minutes)
        }
    }

    func date(_ time: Date, now: Date, full: Bool = false) -> String {
        var calendar = Calendar.autoupdatingCurrent
        calendar.locale = locale
        let distance = calendar.dateComponents(
            [.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: time)
        ).day
        let clock = String(
            format: "%02d:%02d", calendar.component(.hour, from: time), calendar.component(.minute, from: time))
        let day: String
        switch distance ?? -1 {
        case 0: day = self("today")
        case 1: day = self("tomorrow")
        case 2...6 where !full: day = time.formatted(Date.FormatStyle().locale(locale).weekday(.abbreviated))
        default: day = time.formatted(Date.FormatStyle().locale(locale).month(.abbreviated).day())
        }
        return "\(day) \(clock)"
    }

    func countdown(_ seconds: TimeInterval) -> String {
        let minutes = max(1, Int(ceil(seconds / 60)))
        let days = minutes / 1440, hours = (minutes % 1440) / 60, mins = minutes % 60
        var parts: [String] = []
        if days > 0 { parts.append(self("days", days)) }
        if hours > 0 { parts.append(self("hours", hours)) }
        if mins > 0 { parts.append(self("minutes", mins)) }
        return parts.joined(separator: " ")
    }

}
