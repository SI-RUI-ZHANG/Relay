import Foundation
import Testing
@testable import Relay

@Test @MainActor func accountRegistryIsPrivateAndSingleWriter() throws {
    let dir = try scratch()
    defer { try? FileManager.default.removeItem(at: dir) }
    let db = try Accounts(root: dir)
    #expect(throws: Relay.Issue.busy) { try Accounts(root: dir) }
    try db.add(usageLink("A"))
    let file = dir.appending(path: "accounts.json")
    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
    #expect(attributes[.posixPermissions] as? Int == 0o600)
}

private final class Coupons: QuotaRPC {
    var owner: JSON = [
        "account": ["type": "chatgpt", "email": "a@example.invalid", "planType": "pro"], "userId": "user-a",
        "workspaceRouting": ["chatgptAccountId": "workspace"],
    ]
    var record: JSON = [
        "accountId": "workspace", "rateLimits": ["primary": ["usedPercent": 12, "windowDurationMins": 300]],
        "rateLimitResetCredits": [
            "availableCount": 1,
            "credits": [
                ["id": "available", "status": "available", "resetType": "codexRateLimits", "expiresAt": .null]
            ],
        ],
    ]
    var writes: [JSON] = []
    var fail = false
    func call(_ method: String, _ params: JSON) async throws -> JSON {
        switch method {
        case "account/read": return owner
        case "account/rateLimits/read": return record
        case "account/rateLimitResetCredit/consume":
            writes.append(params)
            if fail { throw Relay.Issue.unavailable }
            return ["outcome": "reset"]
        default: throw Relay.Issue.provider
        }
    }
}

@Test func explicitResetMatchesInventoryAndOwner() async throws {
    let rpc = Coupons()
    let owner = try QuotaLink(profile: rpc.owner, folder: UUID())
    let usage = try await QuotaSession.snapshot(owner, rpc)
    #expect(usage.remaining == 88)
    let credit = try #require(usage.resets?.next(at: Date()))
    let id = UUID()
    await #expect(throws: Relay.Issue.creditChanged) {
        try await QuotaSession.redeem(ResetCredit(id: "changed", expires: nil), owner: owner, key: id, on: rpc)
    }
    #expect(rpc.writes.isEmpty)
    let ok = try await QuotaSession.redeem(credit, owner: owner, key: id, on: rpc)
    #expect(ok == "reset" && rpc.writes.count == 1)
    #expect(rpc.writes[0]["creditId"] == "available")
    #expect(rpc.writes[0]["idempotencyKey"].text == id.uuidString)
    rpc.fail = true
    await #expect(throws: Relay.Issue.unknownReset) {
        try await QuotaSession.redeem(credit, owner: owner, key: id, on: rpc)
    }
    #expect(rpc.writes.count == 2)
    rpc.owner = .null
    await #expect(throws: Relay.Issue.identity) {
        try await QuotaSession.redeem(credit, owner: owner, key: id, on: rpc)
    }
    #expect(rpc.writes.count == 2)
}

@Test func incompleteAndExpiredInventoryCannotRedeem() {
    let now = Date()
    let expired = ResetCredit(id: "yesterday", expires: now.addingTimeInterval(-300))
    let later = ResetCredit(id: "tomorrow", expires: now.addingTimeInterval(36000))
    let sooner = ResetCredit(id: "today", expires: now.addingTimeInterval(600))
    #expect(Inventory(count: 2, credits: [later, expired, sooner]).next(at: now) == sooner)
    #expect(Inventory(count: 2, credits: [later, later]).next(at: now) == nil)
    #expect(Inventory(count: 2, credits: [sooner]).next(at: now) == nil)
    #expect(Inventory(count: 1, credits: nil).next(at: now) == nil)
}

@Test func earliestValidCreditWinsAndNonExpiringCreditsComeLast() {
    let now = Date()
    let expired = ResetCredit(id: "expired", expires: now)
    let unlimited = ResetCredit(id: "a", expires: nil)
    let last = ResetCredit(id: "b", expires: .distantFuture.addingTimeInterval(1))
    let next = ResetCredit(id: "c", expires: now.addingTimeInterval(1))
    let tie = ResetCredit(id: "d", expires: next.expires)
    let inventory = Inventory(count: 4, credits: [expired, unlimited, last, tie, next])
    #expect(inventory.available(at: now) == [next, tie, last, unlimited])
    #expect(inventory.next(at: now) == next)
    #expect(Inventory(count: 1, credits: [expired, unlimited]).next(at: now) == unlimited)
}

@Test func anEarlierCreditAppearingBeforeConfirmationPreventsRedemption() async throws {
    let rpc = Coupons()
    let owner = try QuotaLink(profile: rpc.owner, folder: UUID())
    let usage = try await QuotaSession.snapshot(owner, rpc)
    let credit = try #require(usage.resets?.next(at: Date()))
    let earlier: JSON = [
        "id": "sooner", "status": "available", "resetType": "codexRateLimits",
        "expiresAt": .int(Int(Date().timeIntervalSince1970) + 600),
    ]
    let original = try #require(rpc.record["rateLimitResetCredits"]["credits"].items?.first)
    rpc.record = [
        "accountId": "workspace", "rateLimits": [:],
        "rateLimitResetCredits": ["availableCount": 2, "credits": [original, earlier]],
    ]
    await #expect(throws: Relay.Issue.creditChanged) {
        try await QuotaSession.redeem(credit, owner: owner, key: UUID(), on: rpc)
    }
    #expect(rpc.writes.isEmpty)
}

@Test(arguments: [false, true])
func confirmedResetSurvivesARefreshFailure(_ failAfterReset: Bool) async throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let quota = try quotaFixture(root, redeem: true)
    let (owner, usage) = try await quota.link(open: { _ in true }, onAuthorized: { _ in })
    #expect(usage?.remaining == 76)
    let credit = try #require(usage?.resets?.next(at: Date()))
    if failAfterReset { try LocalFiles.write(Data(), at: root.appending(path: "fail-after-reset")) }
    let key = UUID()
    let result = try await quota.apply(credit, owner: owner, key: key)
    #expect(result.outcome == "reset")
    #expect(result.usage?.remaining == (failAfterReset ? nil : 100))
    #expect(result.usage?.resets?.next(at: Date()) == nil)
    let reads = quota.location(owner.folder).appending(path: "reads")
    let pids = try String(contentsOf: reads, encoding: .utf8).split(separator: "\n")
    #expect(pids.count == 3 && pids[1] == pids[2])
    let consumed = try String(contentsOf: root.appending(path: "consumed"), encoding: .utf8)
    #expect(consumed.split(whereSeparator: \.isNewline).map(String.init) == [key.uuidString])
}

@Test @MainActor func previewReorderingAndReset() throws {
    let model = MenuModel(demo: true, english: true)
    try #require(model.rows.count == 3)
    let row = model.rows[0]
    let coupon = try #require(row.usage?.resets?.next(at: Date()))
    model.choose(row)
    model.reorder(row.id, to: 2)
    #expect(model.selected == row.id && model.rows[2].id == row.id)
    model.redeem(row, coupon)
    #expect(model.rows[2].usage?.resets?.count == 1)
    #expect(model.rows[2].usage?.remaining == 100)
    #expect(model.remaining == 100)
    #expect(model.rows[0].usage?.resets?.count == 1)
}

@Test @MainActor func draggingAnUnselectedRowKeepsTheSamePlan() throws {
    let model = MenuModel(demo: true)
    let selected = model.selected, remaining = model.remaining
    let ids = model.rows.map(\.id)
    for i in [0, 2] {
        let usage = try #require(model.rows[i].usage)
        model.rows[i].usage = Usage(
            fetched: usage.fetched, windows: Array(usage.windows.prefix(1)), resets: usage.resets)
    }
    let layout = RowStack(heights: model.rows.map(GridMetrics.height))
    #expect(layout.heights == [87, 113, 87])
    #expect(layout.drag(0, by: 56).slot == 0)
    #expect(layout.drag(0, by: 57).slot == 1)
    let moving = layout.layout(moving: 0, to: 2)
    #expect(moving.places.map(\.top) == [200, 0, 113])
    #expect(moving.slots == [113, 87, 87])
    #expect(layout.drag(0, by: 171).top == 171)
    #expect(layout.drag(0, by: 400).top == 200)
    #expect(layout.drag(2, by: -400).top == 0)
    let backwards = layout.layout(moving: 2, to: 0)
    #expect(backwards.places.map(\.top) == [87, 174, 0])
    #expect(backwards.slots == [87, 87, 113])
    model.reorder(ids[0], to: layout.drag(0, by: 200).slot)
    #expect(model.rows.map(\.id) == [ids[1], ids[2], ids[0]])
    #expect(model.selected == selected && model.remaining == remaining)
    let reordered = RowStack(heights: model.rows.map(GridMetrics.height))
    model.reorder(ids[0], to: reordered.drag(2, by: -200).slot)
    #expect(model.rows.map(\.id) == ids)
    #expect(model.selected == selected && model.remaining == remaining)
}

@Test @MainActor func quotaRowsFitWholeAccountsInTheViewport() throws {
    var row = MenuModel(demo: true).rows[0]
    let height = GridMetrics.height(row)
    let four = RowStack(heights: Array(repeating: height, count: 4))
    let five = RowStack(heights: Array(repeating: height, count: 5))
    #expect(four.viewport == 452 && !four.scrolls)
    #expect(five.viewport == four.viewport && five.scrolls && five.layout().places[4].top == four.viewport)
    let usage = try #require(row.usage)
    let daily = QuotaWindow(minutes: 1440, used: 10, reset: nil)
    row.usage = Usage(fetched: usage.fetched, windows: usage.windows + [daily], resets: usage.resets)
    #expect(GridMetrics.height(row) == 139)
    row.usageFailed = true
    #expect(GridMetrics.height(row) == 165)
}

@Test @MainActor func previewRetargetsAndCancelsAgainstTheSameCurrentAccount() throws {
    let model = MenuModel(demo: true)
    let original = model.rows[1]
    #expect(model.cancellableSelection == nil)
    model.previewSwitch()
    #expect(model.requested == model.rows[0].id && model.cancellableSelection?.id == original.id)
    model.choose(model.rows[2])
    #expect(model.requested == model.rows[2].id && model.selected == original.id)
    model.choose(try #require(model.cancellableSelection))
    #expect(!model.switching && model.active == original.id && model.selected == original.id)
    #expect(model.cancellableSelection == nil)
}

@Test @MainActor func closedPreviewHasNoPreselection() {
    let model = MenuModel(demo: true)
    model.restartPhase = .open
    model.selected = nil
    model.choose(model.rows[1])
    #expect(model.requested == nil && model.displayedID == nil)
    model.setLoginItem(true)
    #expect(model.loginItem && model.selected == nil && !model.switching)
    model.restartPhase = .connected
    model.setLoginItem(false)
    #expect(!model.loginItem && model.selected == nil)
}

@Test(arguments: Language.allCases)
func autoResumeHelpLinksToLocalizedReadme(_ language: Language) throws {
    let url = try #require(language.readmeURL)
    #expect(url.lastPathComponent == (language == .english ? "README.md" : "README.zh-CN.md"))
    let content = try String(contentsOf: url, encoding: .utf8)
    #expect(content.contains("## " + language("autoResume") + "\n"))
    let lines = language("autoResumeSummary").split(separator: "\n")
    #expect(lines.count == (language == .english ? 1 : 2))
    #expect(lines.last?.contains(language == .english ? "“Continue”" : "“继续”") == true)
    for key in ["autoResume", "autoResumeAbout", "autoResumeSummary", "learnMore", "retrying", "refreshing"] {
        #expect(language(key) != key && !language(key).isEmpty)
    }
}

@Test func mixedHeightRowsKeepTheirLastMeterAndRetryVisible() {
    for heights: [CGFloat] in [
        [87, 139, 113, 139], [87, 87, 87, 87, 113], [113, 87, 139, 113, 165], [139, 139, 113, 87, 165],
    ] {
        let stack = RowStack(heights: heights)
        #expect(stack.scrolls)
        for source in heights.indices {
            for target in heights.indices {
                var ordered = heights
                ordered.insert(ordered.remove(at: source), at: target)
                let result = stack.layout(moving: source, to: target)
                #expect(zip(ordered, result.slots).allSatisfy { abs($0 - $1) <= 8 })
                #expect(result.places[source].height == result.slots[target])
            }
        }
    }
}

@Test @MainActor func waitingKeepsUnrelatedRetriesAvailable() throws {
    let menu = MenuModel(demo: true)
    let ids = menu.rows.map(\.id)
    menu.previewSwitch()
    #expect(!menu.canRefresh(ids[0]) && !menu.canRefresh(ids[1]) && menu.canRefresh(ids[2]))
    menu.choose(try #require(menu.cancellableSelection))
    #expect(ids.allSatisfy { menu.canRefresh($0) })
}

@Test @MainActor func duplicateEmailsIdentifyTheWorkspaceAfterReordering() {
    let menu = MenuModel(demo: true)
    let first = MenuModel.Row(id: "one", email: "a@example.invalid", connected: true, workspace: "Studio")
    let second = MenuModel.Row(id: "two", email: "A@example.invalid", connected: true, workspace: "Design")
    menu.rows = [first, second]
    menu.reorder(first.id, to: 1)
    #expect(menu.accountLabel(menu.rows[0]) == "A@example.invalid · Design")
    #expect(menu.accountLabel(menu.rows[1]) == "a@example.invalid · Studio")
    menu.rows = [first]
    #expect(menu.accountLabel(first) == first.email)
    #expect(menu.hasLogin)
    menu.rows = [MenuModel.Row(id: "one", email: first.email, connected: false)]
    #expect(!menu.hasLogin)
}
