import Foundation

struct QuotaWindow: Equatable, Sendable {
    let minutes: Int?
    let used: Double
    let reset: Date?

    init(minutes: Int?, used: Double, reset: Date?) {
        self.minutes = minutes
        self.used = min(100, max(0, used))
        self.reset = reset
    }

    var remaining: Double { 100 - used }

    /// The meter shows *remaining* capacity, so its pace mark moves right to left.
    func pace(at now: Date) -> Double? {
        guard let reset, let minutes, minutes > 0 else { return nil }
        let fraction = reset.timeIntervalSince(now) / (Double(minutes) * 60)
        return fraction > 0 && fraction < 1 ? fraction : nil
    }
}

struct ResetCredit: Equatable, Sendable, Identifiable {
    let id: String
    let expires: Date?
    let title: String?
    let detail: String?

    init(id: String, expires: Date?, title: String? = nil, detail: String? = nil) {
        self.id = id
        self.expires = expires
        self.title = title
        self.detail = detail
    }
}

struct Inventory: Equatable, Sendable {
    let count: Int
    /// Nil means the service only supplied a count. It is not a list of zero credits.
    let credits: [ResetCredit]?

    func available(at now: Date) -> [ResetCredit] {
        let never = Date(timeIntervalSince1970: .infinity)
        return (credits ?? []).filter { ($0.expires ?? never) > now }
            .sorted { ($0.expires ?? never, $0.id) < ($1.expires ?? never, $1.id) }
    }

    func next(at now: Date) -> ResetCredit? {
        // Never select a credit from an incomplete or ambiguous inventory.
        let remaining = available(at: now)
        guard count > 0, remaining.count == count, Set(remaining.map(\.id)).count == count else { return nil }
        return remaining.first
    }
}

struct Usage: Equatable, Sendable {
    let fetched: Date
    let windows: [QuotaWindow]
    let resets: Inventory?
    private(set) var allowedLogin: UUID?
    var verifiedLogin: QuotaSession.LoginFile?
    var remaining: Int? { windows.map { Int($0.remaining.rounded()) }.min() }
    func isFresh(at now: Date) -> Bool {
        let age = now.timeIntervalSince(fetched)
        return (0...300).contains(age) && !windows.contains { ($0.reset ?? .distantFuture) <= now }
    }

    func permitsUsage(for owner: QuotaLink, at now: Date) -> Bool {
        allowedLogin == owner.folder && isFresh(at: now) && !windows.isEmpty && windows.allSatisfy { $0.remaining > 0 }
    }

    static func parse(_ response: JSON, for owner: QuotaLink, now: Date) throws -> Usage {
        guard response["accountId"].text == owner.workspace else { throw Issue.unavailable }
        let bucket = response["rateLimits"]
        guard bucket.dictionary != nil else { throw Issue.unavailable }
        let windows = try [bucket["primary"], bucket["secondary"]].compactMap { v -> QuotaWindow? in
            if v == .null { return nil }
            let used: Double
            switch v["usedPercent"] {
            case .int(let value): used = Double(value)
            case .double(let value): used = value
            default: throw Issue.unavailable
            }
            guard used.isFinite, used >= 0 else { throw Issue.unavailable }
            return QuotaWindow(minutes: v["windowDurationMins"].integer, used: used, reset: v["resetsAt"].date)
        }.sorted { ($0.minutes ?? .max) < ($1.minutes ?? .max) }
        var inventory: Inventory?
        let raw = response["rateLimitResetCredits"]
        if let count = raw["availableCount"].integer, count >= 0 {
            let credits = raw["credits"].items?.compactMap { row -> ResetCredit? in
                guard row["status"] == "available", row["resetType"] == "codexRateLimits",
                    let id = row["id"].nonempty, let expiration = row.dictionary?["expiresAt"],
                    expiration == .null || expiration.date != nil
                else { return nil }
                return ResetCredit(
                    id: id, expires: expiration.date, title: row["title"].nonempty, detail: row["description"].nonempty)
            }
            inventory = Inventory(count: count, credits: credits)
        }
        let permitted =
            response["ordinaryUsageAllowed"] == true && bucket["rateLimitReachedType"] == .null
            && (bucket["spendControlReached"] == .null || bucket["spendControlReached"] == false)
        return Usage(fetched: now, windows: windows, resets: inventory, allowedLogin: permitted ? owner.folder : nil)
    }
}

extension JSON {
    var nonempty: String? { text.flatMap { $0.isEmpty ? nil : $0 } }
    var date: Date? {
        guard let seconds = integer, seconds > 0, seconds < 253402300800 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }
}
