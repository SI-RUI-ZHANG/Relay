import Foundation
import Testing
@testable import Relay

private func profile(_ id: String, workspace: String? = nil, plan: String = "promax") -> JSON {
    [
        "account": ["email": "demo@example.invalid", "type": "chatgpt", "planType": .string(plan)],
        "userId": .string("test-" + id),
        "workspaceRouting": ["chatgptAccountId": .string(workspace ?? "space-" + id)],
    ]
}

func usageLink(_ id: String, workspace: String? = nil) throws -> QuotaLink {
    try QuotaLink(profile: profile(id, workspace: workspace), folder: UUID())
}

@Test func subscriptionNamesPreservePlanIdentity() throws {
    for (name, label) in [
        ("proMax", "Pro 500"), ("pro", "Pro 200"), ("proLite", "Pro 100"), ("plus", "Plus"), ("", ""),
    ] {
        let link = try QuotaLink(profile: profile("me", plan: name), folder: UUID())
        #expect(link.planName == label)
        #expect(link.plan == name.lowercased())
    }
}

private final class NativeRPC: QuotaRPC {
    var before = profile("a")
    var after = profile("a", plan: "pro")
    var limits: JSON = ["accountId": "space-a", "rateLimits": [:]]
    var request: JSON?
    func call(_ method: String, _ params: JSON) async throws -> JSON {
        switch method {
        case "account/read":
            #expect(params == ["refreshToken": false])
            return request == nil ? before : after
        case "account/rateLimits/read":
            request = params
            return limits
        default: throw Relay.Issue.provider
        }
    }
}

@Test func quotaCannotFollowAnotherUserInTheSameWorkspace() async throws {
    let owner = try usageLink("a")
    let rpc = NativeRPC()
    rpc.after = profile("b", workspace: owner.workspace)
    await #expect(throws: Relay.Issue.identity) { try await QuotaSession.snapshot(owner, rpc) }
}

@Test func aWrongQuotaWorkspaceDoesNotInvalidateTheLogin() async throws {
    let owner = try usageLink("a")
    let rpc = NativeRPC()
    rpc.limits = ["accountId": "space-b", "rateLimits": [:]]
    await #expect(throws: Relay.Issue.unavailable) { try await QuotaSession.snapshot(owner, rpc) }
}

private func quota(
    _ owner: QuotaLink, allowed: JSON = true, bucket: JSON = ["primary": ["usedPercent": 99]], at now: Date = Date()
) throws -> Usage {
    try Usage.parse(
        ["accountId": .string(owner.workspace), "ordinaryUsageAllowed": allowed, "rateLimits": bucket],
        for: owner, now: now)
}

@Test func recoveryRequiresNativePermissionAndAvailableWindows() throws {
    let owner = try usageLink("a")
    let now = Date()
    let raw = try quota(owner, bucket: ["primary": ["usedPercent": .double(99.8)]], at: now)
    #expect(raw.remaining == 0 && raw.permitsUsage(for: owner, at: now))
    #expect(try quota(owner, at: now).permitsUsage(for: owner, at: now))
    #expect(!raw.permitsUsage(for: owner, at: now.addingTimeInterval(301)))
    #expect(try !raw.permitsUsage(for: usageLink("a"), at: now))
    for permission: JSON in [false, .null] {
        #expect(try !quota(owner, allowed: permission, at: now).permitsUsage(for: owner, at: now))
    }
    for bucket: JSON in [
        [:], ["primary": ["usedPercent": 100]],
        ["primary": ["usedPercent": 20], "secondary": ["usedPercent": 100]],
        ["primary": ["usedPercent": 20], "spendControlReached": true],
        ["primary": ["usedPercent": 20], "rateLimitReachedType": "rate_limit_reached"],
        ["primary": ["usedPercent": 20, "resetsAt": .int(Int(now.timeIntervalSince1970))]],
    ] {
        #expect(try !quota(owner, bucket: bucket, at: now).permitsUsage(for: owner, at: now))
    }
}

@Test @MainActor func candidatesFollowTheReorderedListAndStopAtTheFirstEligibleLogin() async throws {
    let dir = try scratch()
    defer { try? FileManager.default.removeItem(at: dir) }
    let db = try Accounts(root: dir)
    let a = try usageLink("a"), b = try usageLink("b"), owner = try usageLink("owner")
    let c = try usageLink("c", workspace: owner.workspace), bad = try usageLink("bad"),
        offline = try usageLink("offline")
    for link in [a, b, owner, c, bad, offline] { try db.add(link) }
    try db.select(owner.id)
    try db.edit { $0.accounts.insert($0.accounts.remove(at: 3), at: 1) }
    db.recordIdentity(bad.id, matches: false)
    var reads = [QuotaLink]()
    let next = try await db.candidate(after: owner) { link in
        reads.append(link)
        if link == offline { throw Relay.Issue.unavailable }
        return try quota(link, allowed: .bool(link != a))
    }
    #expect(next == c && reads == [offline, a, c])
    #expect(db.current == owner && db.state.redemptionKeys.isEmpty)
}

@Test @MainActor func noCandidateDoesNotChangeSelectionOrStartASecondPass() async throws {
    let dir = try scratch()
    defer { try? FileManager.default.removeItem(at: dir) }
    let db = try Accounts(root: dir)
    let owner = try usageLink("owner"), a = try usageLink("a"), b = try usageLink("b"), c = try usageLink("c")
    for link in [owner, a, b, c] { try db.add(link) }
    try db.select(owner.id)
    var reads = [QuotaLink]()
    let next = try await db.candidate(after: owner) { link in
        reads.append(link)
        if link == a { return try quota(owner) }
        if link == b { db.recordIdentity(b.id, matches: false); return try quota(b) }
        return nil
    }
    #expect(next == nil && reads == [a, b, c] && db.current == owner)
    await #expect(throws: CancellationError.self) {
        try await db.candidate(after: owner) { _ in throw CancellationError() }
    }
    let stale = try await db.candidate(after: owner) { link in
        try db.select(c.id)
        return try quota(link)
    }
    #expect(stale == nil && db.current == c)
}
