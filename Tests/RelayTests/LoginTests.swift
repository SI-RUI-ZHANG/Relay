import Foundation
import Testing
@testable import Relay

@Suite(.serialized) @MainActor struct LoginTests {
    @Test(arguments: [false, true])
    func reauthenticationKeepsOrderIfUsageFails(_ signedOut: Bool) async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let quota = try quotaFixture(root)
        let db = try Accounts(root: root)
        let a = try await db.login(quota: quota, isInactive: { _ in true }, open: { _ in true }) { _ in }.link
        let home = quota.location(a.folder)
        let auth = home.appending(path: "auth.json")
        let previous = try Data(contentsOf: auth)
        if signedOut { try FileManager.default.removeItem(at: auth) }
        let other = try usageLink("b")
        try db.add(other)
        try db.select(other.id)
        db.recordIdentity(a.id, matches: false)
        try LocalFiles.write(Data(), at: root.appending(path: "fail-usage-once"))
        var opened = 0
        let starts = root.appending(path: "starts")
        try LocalFiles.write(Data(), at: starts)
        let (owner, usage) = try await db.login(
            replacing: a.id, quota: quota, isInactive: { $0 == a.id },
            open: { _ in
                opened += 1
                return true
            }
        ) { owner in
            #expect(FileManager.default.fileExists(atPath: root.appending(path: "fail-usage-once").path))
        }
        #expect(owner == a && usage == nil && opened == 1)
        let count = try String(contentsOf: starts, encoding: .utf8).split(separator: "\n").count
        #expect(count == (signedOut ? 2 : 3))
        #expect(db.current == other && db.state.accounts == [a, other])
        #expect(try Data(contentsOf: auth) != previous)
        #expect(try await quota.read(owner).remaining == 76)
    }

    @Test(arguments: ["workspace", "user", "email", "previous", "active", "became-active", "duplicate"])
    func invalidLoginDoesNotReplaceTheExistingOwner(_ reason: String) async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let quota = try quotaFixture(root)
        let db = try Accounts(root: root)
        let a = try await db.login(quota: quota, isInactive: { _ in true }, open: { _ in true }) { _ in }.link
        let home = quota.location(a.folder)
        let auth = home.appending(path: "auth.json")
        let previous = try Data(contentsOf: auth)
        if reason == "previous" {
            try LocalFiles.write(Data(), at: home.appending(path: "other-workspace"))
        } else {
            try LocalFiles.write(Data(), at: root.appending(path: "other-" + reason))
        }
        let active = reason == "active" || reason == "became-active"
        let expected: Relay.Issue = active ? .busy : reason == "duplicate" ? .duplicate : .identity
        var opened = false
        await #expect(throws: expected) {
            try await db.login(
                replacing: reason == "duplicate" ? nil : a.id, quota: quota,
                isInactive: { _ in reason != "active" && !(reason == "became-active" && opened) },
                open: { _ in
                    opened = true; return true
                }
            ) { _ in Testing.Issue.record("Unexpected account replacement") }
        }
        #expect(opened == (reason != "active"))
        #expect(try Data(contentsOf: auth) == previous)
        #expect(db.state.accounts == [a])
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("Usage-") } == [
                home.lastPathComponent
            ])
    }

    @Test(arguments: [false, true])
    func failedRegistryCommitRestoresThePreviousFile(_ absent: Bool) async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let quota = try quotaFixture(root)
        let (a, _) = try await quota.link(open: { _ in true }) { _ in }
        let auth = quota.location(a.folder).appending(path: "auth.json")
        if absent { try FileManager.default.removeItem(at: auth) }
        let previous = try? Data(contentsOf: auth)
        await #expect(throws: Relay.Issue.unavailable) {
            try await quota.link(open: { _ in true }, existing: { _ in a.folder }) { owner in
                #expect(owner == a)
                throw Relay.Issue.unavailable
            }
        }
        #expect((try? Data(contentsOf: auth)) == previous)
    }

    @Test func quotaVerificationAppliesOnlyToAnUnchangedLogin() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let quota = try quotaFixture(root)
        let db = try Accounts(root: root)
        let owner = try await db.login(quota: quota, isInactive: { _ in true }, open: { _ in true }) { _ in }.link
        let starts = root.appending(path: "starts")
        try LocalFiles.write(Data(), at: starts)
        let home = try quota.checkedHome(owner.folder)
        let login = try #require(home.login)
        let result = try await quota.read(owner)
        #expect(result.verifiedLogin == login)
        _ = try await quota.verify(owner, cached: result.verifiedLogin)
        #expect(try String(contentsOf: starts, encoding: .utf8).split(separator: "\n").count == 1)
        try LocalFiles.write(Data("replacement".utf8), at: home.url.appending(path: "auth.json"))
        try LocalFiles.write(Data(), at: home.url.appending(path: "other-user"))
        await #expect(throws: Relay.Issue.identity) {
            try await quota.verify(owner, cached: login)
        }
        #expect(try String(contentsOf: starts, encoding: .utf8).split(separator: "\n").count == 2)
    }

    @Test(arguments: ["symlink", "hardlink", "permissions"])
    func loginFileMustBePrivateAndUnlinked(_ reason: String) async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let quota = try quotaFixture(root)
        let db = try Accounts(root: root)
        let a = try await db.login(quota: quota, isInactive: { _ in true }, open: { _ in true }) { _ in }.link
        let home = quota.location(a.folder)
        let auth = home.appending(path: "auth.json")
        let saved = home.appending(path: "saved")
        let previous = try Data(contentsOf: auth)
        switch reason {
        case "symlink":
            try FileManager.default.moveItem(at: auth, to: saved)
            try FileManager.default.createSymbolicLink(at: auth, withDestinationURL: saved)
        case "hardlink":
            try FileManager.default.linkItem(at: auth, to: saved)
        default:
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: auth.path)
        }
        await #expect(throws: Relay.Issue.identity) { try await quota.read(a) }
        await #expect(throws: Relay.Issue.identity) { try await quota.verify(a) }
        await #expect(throws: Relay.Issue.identity) { try await db.signOut(a.id, quota: quota) { _ in true } }
        await #expect(throws: Relay.Issue.identity) {
            try await db.login(replacing: a.id, quota: quota, isInactive: { _ in true }, open: { _ in true }) { _ in }
        }
        #expect(try Data(contentsOf: auth) == previous)
        #expect(db.state.accounts == [a])
    }

    @Test(arguments: [false, true])
    func signOutRechecksActivityAndConfirmation(_ becameActive: Bool) async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let quota = try quotaFixture(root)
        let db = try Accounts(root: root)
        let a = try await db.login(quota: quota, isInactive: { _ in true }, open: { _ in true }) { _ in }.link
        if !becameActive { try LocalFiles.write(Data(), at: root.appending(path: "ignore-logout")) }
        var checks = 0
        await #expect(throws: becameActive ? Relay.Issue.busy : Relay.Issue.identity) {
            try await db.signOut(a.id, quota: quota) { _ in
                checks += 1
                return !becameActive || checks == 1
            }
        }
        #expect(checks == 2 && db.verifiedLink(a.id) == a)
        #expect(FileManager.default.fileExists(atPath: quota.location(a.folder).appending(path: "auth.json").path))
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "signed-out").path) != becameActive)
    }
}
