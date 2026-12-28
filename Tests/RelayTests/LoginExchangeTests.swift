import Darwin
import Foundation
import Testing
@testable import Relay

@MainActor struct LoginExchangeTests {
    @Test(arguments: [true, false])
    func returnsUpdatedLoginToItsSlot(signedIn: Bool) throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appending(path: "desktop")
        try LocalFiles.directory(home)
        let quota = QuotaSession(root: root, cli: root)
        let b = UUID()
        let store = quota.location(b)
        try LocalFiles.directory(store)
        let auth = home.appending(path: "auth.json")
        let slot = store.appending(path: "auth.json")
        if signedIn { try LocalFiles.write(Data("A".utf8), at: auth) }
        try LocalFiles.write(Data("B".utf8), at: slot)
        let original = try QuotaSession.loginFile(at: home)
        let saved = try #require(try quota.checkedHome(b).login)
        let change = LoginExchange(folder: b, original: original, originalID: nil)
        try change.swap(home: home, quota: quota, current: original, saved: saved)
        #expect(try QuotaSession.loginFile(at: home) == saved)
        #expect(try quota.checkedHome(b).login == original)
        try LocalFiles.write(Data("B refreshed".utf8), at: auth)
        let updated = try QuotaSession.loginFile(at: home)
        try change.swap(home: home, quota: quota, current: updated, saved: original)
        #expect(try QuotaSession.loginFile(at: home) == original)
        #expect(try quota.checkedHome(b).login == updated)
    }

    @Test func lockedDestinationRestoresPreviousLoginAndRegistry() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try Accounts(root: root)
        let home = root.appending(path: "desktop")
        let desktop = Desktop(
            state: { .closed }, check: { _, _ in .clear }, quit: { _, _ in false }, launch: { _, _ in 0 }, home: home)
        let quota = QuotaSession(root: root, cli: root)
        let handoff = NativeHandoff(db: db, quota: quota, desktop: desktop)
        let b = try usageLink("B"), c = try usageLink("C")
        for owner in [b, c] { try db.add(owner) }
        for (dir, id) in [(home, "A"), (quota.location(b.folder), "B"), (quota.location(c.folder), "C")] {
            try LocalFiles.directory(dir)
            try LocalFiles.write(Data(id.utf8), at: dir.appending(path: "auth.json"))
        }
        let a = try #require(try QuotaSession.loginFile(at: home))
        let second = try #require(try quota.checkedHome(b.folder).login)
        let third = try #require(try quota.checkedHome(c.folder).login)
        let first = LoginExchange(folder: b.folder, original: a, originalID: nil)
        let next = LoginExchange(folder: c.folder, original: a, originalID: nil)
        try db.edit { $0.exchange = first }
        #expect(try handoff.mounted() == nil)
        try handoff.install(.init(previous: nil, next: first, outgoing: a, incoming: second))
        let lock = try LoginExchange.lock(quota.location(c.folder))
        defer { close(lock) }
        #expect(throws: Relay.Issue.busy) {
            try handoff.install(.init(previous: first, next: next, outgoing: second, incoming: third))
        }
        #expect(try handoff.mounted() == first)
        #expect(try QuotaSession.loginFile(at: home) == second)
        #expect(try quota.checkedHome(b.folder).login == a)
        #expect(try quota.checkedHome(c.folder).login == third)
        #expect(try LocalFiles.read(Library.self, at: root.appending(path: "accounts.json")).exchange == first)
    }
}
