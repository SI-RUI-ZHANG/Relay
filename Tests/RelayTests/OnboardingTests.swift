import Foundation
import Testing
@testable import Relay

@Test @MainActor func loginPreservesSelectionOrderAndResetKeys() throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let old = root.appending(path: "plans.json")
    try LocalFiles.write(Data("legacy".utf8), at: old)
    let a = try usageLink("a"), b = try usageLink("b")
    let replacement = try QuotaLink(
        profile: [
            "account": ["type": "chatgpt", "email": .string(a.email), "planType": "plus"],
            "userId": .string(a.user), "workspaceRouting": ["chatgptAccountId": .string(a.workspace)],
        ], folder: a.folder)
    let credit = ResetCredit(id: "one", expires: nil)
    let key: UUID
    do {
        let db = try Accounts(root: root)
        try db.add(a)
        #expect(db.current == nil && db.state.selected == nil)
        try db.select(a.id)
        try db.add(b)
        try db.edit { $0.accounts.reverse() }
        key = try db.redemptionKey(credit, owner: a)
        #expect(try db.redemptionKey(credit, owner: b) != key)
        #expect(throws: Relay.Issue.duplicate) { try db.add(replacement) }
        #expect(throws: Relay.Issue.identity) { try db.add(usageLink("a"), replacing: a.id) }
        #expect(throws: Relay.Issue.identity) { try db.add(usageLink("b", workspace: a.workspace), replacing: a.id) }
        #expect(throws: Relay.Issue.identity) { try db.add(usageLink("a", workspace: b.workspace), replacing: a.id) }
        #expect(db.current == a && db.state.accounts == [b, a])
        db.recordIdentity(a.id, matches: false)
        #expect(db.current == nil && db.verifiedLink(a.id) == nil)
        #expect(throws: Relay.Issue.login) { try db.select(a.id) }
        try db.add(replacement, replacing: a.id)
        #expect(db.current == replacement)
        #expect(throws: Relay.Issue.identity) { try db.redemptionKey(credit, owner: a) }
    }
    let db = try Accounts(root: root)
    #expect(db.state.accounts == [b, replacement] && db.current == replacement)
    #expect(try db.redemptionKey(credit, owner: replacement) == key)
    #expect(try String(contentsOf: old, encoding: .utf8) == "legacy")
}

func quotaFixture(_ root: URL, redeem: Bool = false) throws -> QuotaSession {
    if redeem { try LocalFiles.write(Data(), at: root.appending(path: "coupons")) }
    let cli = root.appending(path: "fixture")
    let script = #"""
        #!/usr/bin/python3 -B
        import json, os, pathlib, sys, time
        here = pathlib.Path.cwd()
        assert all(os.environ[k] == str(here) for k in ("CODEX_HOME", "CODEX_SQLITE_HOME", "HOME"))
        assert 'cli_auth_credentials_store="file"' in sys.argv
        assert 'features.secret_auth_storage=false' in sys.argv
        assert sys.argv[-2:] == ['--disable','plugins']
        os.umask(0o077)
        starts = here.parent / "starts"
        if starts.exists():
            with starts.open("a") as log:
                print(os.getpid(), file=log)
        login = here / "auth.json"
        fresh = False
        redeemed = False
        def send(**body):
            print(json.dumps(body), flush=True)
        for line in sys.stdin:
            q = json.loads(line)
            m = q["method"]
            if m == "initialized": continue
            if m == "initialize": reply = {}
            elif m == "account/login/start":
                assert q["params"] == {"type": "chatgpt"} and not login.exists()
                send(id=q["id"], result={"type":"chatgpt","loginId":"this","authUrl":"https://auth.openai.com/test"})
                send(method="account/login/completed", params={"loginId":"other","success":False})
                fresh = True
                login.write_text(str(os.getpid()))
                send(method="account/login/completed", params={"loginId":"this","success":True})
                continue
            elif m == "account/read":
                if not login.exists():
                    send(id=q["id"], result={"account":None})
                    continue
                assert q["params"] == {"refreshToken": False}
                def wrong(field):
                    name = "other-" + field
                    return (here / name).exists() or (fresh and (here.parent / name).exists())
                reply = {"account":{"type":"chatgpt","email":"b@example.invalid" if wrong("email") else "a@example.invalid",
                                    "planType":"pro"}, "userId":"user-b" if wrong("user") else "user-a",
                         "workspaceRouting":{"chatgptAccountId":"space-b" if wrong("workspace") else "space-a"}}
            elif m == "account/rateLimits/read":
                with (here / "reads").open("a") as log:
                    print(os.getpid(), file=log)
                deadline = time.monotonic() + 45
                while (here.parent / "hold-usage").exists() and time.monotonic() < deadline:
                    time.sleep(0.01)
                if redeemed and (here.parent / "fail-after-reset").exists():
                    send(id=q["id"], error={"code":-32000,"message":"offline"})
                    continue
                failure = here.parent / "fail-usage-once"
                if failure.exists():
                    mismatch = failure.read_bytes() == b"mismatch"
                    failure.unlink()
                    if mismatch:
                        send(id=q["id"], result={"accountId":"space-b","rateLimits":{}})
                    else:
                        send(id=q["id"], error={"code":-32000,"message":"offline"})
                    continue
                reply = {"accountId":"space-a","ordinaryUsageAllowed":True,
                         "rateLimits":{"primary":{"usedPercent":0 if redeemed else 24}}}
                if (here.parent / "coupons").exists():
                    credits = [] if redeemed else [{"id":"available", "status":"available",
                        "resetType":"codexRateLimits","expiresAt":None}]
                    reply["rateLimitResetCredits"] = {"availableCount":len(credits),"credits":credits}
            elif m == "account/rateLimitResetCredit/consume":
                assert q["params"]["creditId"] == "available"
                with (here.parent / "consumed").open("a") as log:
                    print(q["params"]["idempotencyKey"], file=log)
                redeemed = True
                reply = {"outcome":"reset"}
            elif m == "account/logout":
                if not (here.parent / "ignore-logout").exists():
                    login.unlink()
                (here.parent / "signed-out").touch()
                reply = {}
            else: raise AssertionError()
            send(id=q["id"], result=reply)
        """#
    try LocalFiles.write(Data(script.utf8), at: cli)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
    return QuotaSession(root: root, cli: cli)
}

@Test @MainActor func onePrivateLoginSupportsUsageAndNativeHome() async throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let quota = try quotaFixture(root)
    let db = try Accounts(root: root)
    let other = try usageLink("b")
    let shared = root.appending(path: "chats")
    try LocalFiles.directory(shared)
    try LocalFiles.directory(quota.location(other.folder))
    var opens = 0
    let (account, usage) = try await db.login(
        quota: quota, isInactive: { _ in true },
        open: { url in
            opens += 1
            return url.absoluteString == "https://auth.openai.com/test"
        }
    ) { link in
        #expect(db.verifiedLink(link.id) == link)
        #expect(!FileManager.default.fileExists(atPath: quota.location(link.folder).appending(path: "reads").path))
    }
    try db.add(other)
    try db.select(account.id)
    #expect(usage?.remaining == 76)
    let home = quota.location(account.folder)
    #expect(opens == 1)
    let loginPID = try String(contentsOf: home.appending(path: "auth.json"), encoding: .utf8)
    let reads = try String(contentsOf: home.appending(path: "reads"), encoding: .utf8)
    #expect(reads == loginPID + "\n")
    let coupon = ResetCredit(id: "available", expires: nil)
    _ = try db.redemptionKey(coupon, owner: account)
    let key = try db.redemptionKey(coupon, owner: other)
    try LocalFiles.write(Data("fixture".utf8), at: quota.location(other.folder).appending(path: "auth.json"))
    await #expect(throws: Relay.Issue.identity) { try await db.signOut(other.id, quota: quota) { _ in true } }
    #expect(db.state.account(other.id) == other && db.current == account)
    #expect(!FileManager.default.fileExists(atPath: root.appending(path: "signed-out").path))
    try await db.signOut(account.id, quota: quota) { _ in true }
    #expect(db.state.accounts == [other] && db.state.selected == nil)
    #expect(db.state.redemptionKeys[account.id] == nil && db.state.redemptionKeys[other.id]?[coupon.id] == key)
    #expect(FileManager.default.fileExists(atPath: root.appending(path: "signed-out").path))
    try LocalFiles.requireDirectory(home)
    #expect(!FileManager.default.fileExists(atPath: home.appending(path: "auth.json").path))
    try LocalFiles.requireDirectory(shared)
    try LocalFiles.requireDirectory(quota.location(other.folder))
}

@Test func aMissingOrLinkedLoginCannotAccessAnotherDirectory() async throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let quota = try quotaFixture(root)
    let owner = try usageLink("a")
    await #expect(throws: Relay.Issue.identity) { try await quota.read(owner) }
    let shared = root.appending(path: "chats")
    try LocalFiles.directory(shared)
    try FileManager.default.createSymbolicLink(at: quota.location(owner.folder), withDestinationURL: shared)
    await #expect(throws: Relay.Issue.identity) { try await quota.read(owner) }
    #expect(throws: CocoaError.self) { try quota.forget(owner.folder) }
    try LocalFiles.requireDirectory(shared)
}

@Test func failedBrowserOpenRemovesOnlyThePendingLogin() async throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let quota = try quotaFixture(root)
    await #expect(throws: Relay.Issue.login) {
        try await quota.link(open: { _ in false }, onAuthorized: { _ in Testing.Issue.record("Unexpected login") })
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["fixture"])
}

@MainActor private func loginMenu(_ db: Accounts, _ quota: QuotaSession) -> MenuModel {
    let model = MenuModel(english: true)
    let desktop = Desktop(
        state: { .closed }, check: { _, _ in .clear }, quit: { _, _ in false },
        launch: { _, _ in throw Relay.Issue.provider })
    model.configure(db, quota: quota, desktop: desktop)
    return model
}

@MainActor private func waitUntil(_ check: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(30)
    while ContinuousClock.now < deadline {
        if check() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    try #require(check())
}

private enum FirstRead: String, CaseIterable { case success, retry, mismatch }

@Test(arguments: FirstRead.allCases)
@MainActor private func addAccountUsesOneLogin(_ action: FirstRead) async throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let db = try Accounts(root: root)
    let quota = try quotaFixture(root)
    if action != .success {
        try LocalFiles.write(Data(action.rawValue.utf8), at: root.appending(path: "fail-usage-once"))
    }
    let model = loginMenu(db, quota)
    let starts = root.appending(path: "starts")
    try LocalFiles.write(Data(), at: starts)
    var opens = 0, presentations = 0
    model.showPanel = { [weak model] in
        presentations += 1
        #expect(model?.signingIn == false && model?.rows.first?.loading == true)
    }
    model.login { url in
        opens += 1
        return url.absoluteString == "https://auth.openai.com/test"
    }
    await model.pending?.value
    let account = try #require(db.state.accounts.first)
    let home = quota.location(account.folder)
    let loginPID = try String(contentsOf: home.appending(path: "auth.json"), encoding: .utf8)
    let reads = home.appending(path: "reads")
    #expect(try String(contentsOf: reads, encoding: .utf8) == loginPID + "\n")
    #expect(try String(contentsOf: starts, encoding: .utf8) == loginPID + "\n")
    #expect(model.added == account.id && model.restartPhase == .open && !model.switching)
    #expect(model.requested == nil && model.displayedID == nil && db.current == nil)
    #expect(model.accountLabel(model.rows[0]) == account.email)
    if action != .success {
        let row = try #require(model.rows.first)
        #expect(row.connected && row.usageFailed && !row.loading && row.usage == nil)
        model.refresh(row)
        let retry = try #require(model.rows.first)
        #expect(retry.usageFailed && retry.loading && GridMetrics.height(retry) == GridMetrics.height(row))
        model.refresh(row)
        try await waitUntil { model.rows.first?.loading == false }
        #expect(try String(contentsOf: reads, encoding: .utf8).split(separator: "\n").count == 2)
    }
    #expect(model.rows.first?.usage?.remaining == 76 && model.rows.first?.usageFailed == false)
    #expect(opens == 1 && presentations == 1 && model.notice == nil)
}

@Test @MainActor func slowInitialUsageDoesNotHoldTheMenuOrUndoLoginOnCancellation() async throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let db = try Accounts(root: root)
    let quota = try quotaFixture(root)
    let other = try usageLink("b")
    try db.add(other)
    try db.select(other.id)
    let model = loginMenu(db, quota)
    try LocalFiles.write(Data(), at: root.appending(path: "hold-usage"))
    model.login { _ in true }
    let task = try #require(model.pending)
    defer { task.cancel() }
    try await waitUntil { db.state.accounts.count == 2 }
    let account = try #require(db.state.accounts.last)
    let home = quota.location(account.folder)
    try await waitUntil { FileManager.default.fileExists(atPath: home.appending(path: "reads").path) }
    #expect(!model.blocked && !model.signingIn && model.rows.last?.loading == true)
    model.reorder(account.id, to: 0)
    #expect(db.state.accounts == [account, other] && db.current == other)
    task.cancel()
    await task.value
    #expect(db.state.accounts == [account, other] && model.rows.first?.usageFailed == true)
    try LocalFiles.requireDirectory(home)
}

@Test(arguments: [false, true])
@MainActor func cancelledOrMismatchedLoginKeepsTheExistingAccount(_ cancel: Bool) async throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let db = try Accounts(root: root)
    let quota = try quotaFixture(root)
    let old = try usageLink("b")
    try db.add(old)
    let model = loginMenu(db, quota)
    model.login(model.rows.first) { _ in
        if cancel { model.cancel() }
        return true
    }
    await model.pending?.value
    #expect(db.state.accounts == [old] && !model.signingIn && (model.notice == nil) == cancel)
    let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
    #expect(!files.contains { $0.hasPrefix("Usage-") })
}

@Test @MainActor func refreshOnlyTheSelectedAccountWhileClosed() throws {
    let model = MenuModel(demo: true)
    let selected = try #require(model.selected)
    let other = try #require(model.rows.first(where: { $0.id != selected }))
    #expect(model.needsUsage(selected, onlyStale: false))
    #expect(!model.needsUsage(other.id, onlyStale: false))
    model.panelOpen = true
    #expect(model.needsUsage(other.id, onlyStale: false))
    model.choose(other)
    model.panelOpen = false
    #expect(model.needsUsage(other.id, onlyStale: false))
    #expect(!model.needsUsage(selected, onlyStale: false))
}

@Test @MainActor func refreshSourceAndRetryKeepLastKnownUsageStable() async throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let db = try Accounts(root: root)
    let quota = try quotaFixture(root)
    let model = loginMenu(db, quota)
    model.login { _ in true }
    await model.pending?.value
    let row = try #require(model.rows.first)
    let height = GridMetrics.height(row)
    let fail = root.appending(path: "fail-usage-once")
    let hold = root.appending(path: "hold-usage")
    model.panelOpen = true
    #expect(model.refreshing == .automatic)
    try await waitUntil { model.refreshing == nil }
    try LocalFiles.write(Data(), at: fail)
    model.refresh()
    #expect(model.refreshing == .manual)
    model.refresh(onlyStale: true)
    #expect(model.refreshing == .manual)
    try await waitUntil { model.refreshing == nil }
    let failed = try #require(model.rows.first)
    #expect(failed.usageFailed && failed.usage?.remaining == row.usage?.remaining)
    let expanded = GridMetrics.height(failed)
    #expect(expanded == height + GridMetrics.meterStep)
    try LocalFiles.write(Data(), at: hold)
    try LocalFiles.write(Data(), at: fail)
    model.refresh(failed)
    let retry = try #require(model.rows.first)
    #expect(retry.loading && retry.usageFailed && !retry.mayReset(at: Date()))
    #expect(GridMetrics.height(retry) == expanded && model.refreshing == nil)
    try FileManager.default.removeItem(at: hold)
    try await waitUntil { model.rows.first?.loading == false }
    #expect(GridMetrics.height(model.rows[0]) == expanded)
    model.refresh(model.rows[0])
    try await waitUntil { model.rows.first?.loading == false }
    #expect(!model.rows[0].usageFailed && GridMetrics.height(model.rows[0]) == height)
    #expect(await model.prepareToQuit())
}
