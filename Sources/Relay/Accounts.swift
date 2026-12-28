import Darwin
import Foundation

enum Issue: Error, Equatable {
    case busy, unavailable, provider
    case login, identity, duplicate
    case creditChanged, unknownReset
}

struct Library: Codable {
    var exchange: LoginExchange?
    var accounts = [QuotaLink]()
    var selected: String?
    var redemptionKeys = [String: [String: UUID]]()

    func accepts(_ link: QuotaLink) -> Bool {
        accounts.allSatisfy { ($0.id == link.id) == ($0.folder == link.folder) }
    }

    func account(_ id: String) -> QuotaLink? { accounts.first { $0.id == id } }
}

@MainActor final class Accounts {
    private(set) var state = Library()
    let root: URL
    private let file: URL
    private var lock: Int32 = -1
    private var changing = Set<String>()
    private var mismatches = [String: UUID]()
    var changed: () -> Void = {}

    init(root: URL) throws {
        self.root = root
        file = root.appending(path: "accounts.json")
        try LocalFiles.directory(root)
        let fd = Darwin.open(root.appending(path: "app.lock").path, O_CLOEXEC | O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Issue.unavailable }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(fd); throw Issue.busy }
        lock = fd
        if FileManager.default.fileExists(atPath: file.path) {
            state = try LocalFiles.read(Library.self, at: file)
        }
    }
    deinit { if lock >= 0 { Darwin.close(lock) } }

    func edit(_ change: (inout Library) throws -> Void) throws {
        var next = state
        try change(&next)
        try LocalFiles.save(next, at: file)
        state = next
        changed()
    }

    var current: QuotaLink? { state.selected.flatMap(verifiedLink) }

    func verifiedLink(_ id: String) -> QuotaLink? {
        guard let link = state.account(id), state.accepts(link), mismatches[id] != link.folder, !changing.contains(id)
        else { return nil }
        return link
    }

    func recordIdentity(_ id: String, matches: Bool) {
        mismatches[id] = matches ? nil : state.account(id)?.folder
    }

    func add(_ link: QuotaLink, replacing id: String? = nil) throws {
        guard !changing.contains(link.id) else { throw Issue.busy }
        if id == nil, state.account(link.id) != nil { throw Issue.duplicate }
        guard state.accepts(link) else { throw Issue.identity }
        try edit { db in
            if let id {
                guard id == link.id, let index = db.accounts.firstIndex(where: { $0.id == id }),
                    db.accounts[index].email == link.email
                else { throw Issue.identity }
                db.accounts[index] = link
            } else {
                db.accounts.append(link)
            }
        }
        mismatches[link.id] = nil
    }

    func login(
        replacing id: String? = nil, quota: QuotaSession, isInactive: @escaping @MainActor @Sendable (String) -> Bool,
        open: @escaping @MainActor @Sendable (URL) -> Bool,
        onAuthorized: @escaping @MainActor @Sendable (QuotaLink) -> Void
    ) async throws -> (link: QuotaLink, usage: Usage?) {
        guard quota.root.path == root.path else { throw Issue.identity }
        let old = id.flatMap(state.account)
        if let id {
            guard let old, state.accepts(old) else { throw Issue.identity }
            guard isInactive(id), !changing.contains(id) else { throw Issue.busy }
        }
        return try await quota.link(
            open: open,
            existing: { owner in
                if let old {
                    guard old.id == owner.id, old.email == owner.email, self.state.account(old.id) == old else {
                        throw Issue.identity
                    }
                } else if self.state.account(owner.id) != nil {
                    throw Issue.duplicate
                }
                guard let folder = old?.folder else { return nil }
                guard self.state.exchange?.folder != folder else { throw Issue.busy }
                guard !self.changing.contains(owner.id), isInactive(owner.id) else { throw Issue.busy }
                return folder
            }
        ) { link in
            try self.add(link, replacing: id)
            onAuthorized(link)
        }
    }

    func select(_ id: String) throws {
        guard verifiedLink(id) != nil else { throw Issue.login }
        try edit { $0.selected = id }
    }

    func candidate(
        after owner: QuotaLink, read: @MainActor (QuotaLink) async throws -> Usage?
    ) async throws -> QuotaLink? {
        try Task.checkCancellation()
        let order = state.accounts
        guard current == owner, let start = order.firstIndex(of: owner) else { return nil }
        for offset in 1..<order.count {
            let link = order[(start + offset) % order.count]
            guard link.id != owner.id, verifiedLink(link.id) == link else { continue }
            let usage: Usage?
            do { usage = try await read(link) } catch is CancellationError { throw CancellationError() } catch {
                usage = nil
            }
            try Task.checkCancellation()
            guard current == owner, state.accounts == order else { return nil }
            if verifiedLink(link.id) == link, usage?.permitsUsage(for: link, at: Date()) == true {
                return link
            }
        }
        return nil
    }

    func signOut(
        _ id: String, quota: QuotaSession, isInactive: @escaping @MainActor @Sendable (String) -> Bool
    ) async throws {
        guard quota.root.path == root.path, let owner = state.account(id), state.accepts(owner) else {
            throw Issue.identity
        }
        guard state.exchange?.folder != owner.folder, isInactive(id), changing.insert(id).inserted else {
            throw Issue.busy
        }
        defer { changing.remove(id) }
        try await quota.logout(owner, isInactive: isInactive)
        try edit { db in
            db.accounts.removeAll { $0.id == id }
            db.redemptionKeys[id] = nil
            if db.selected == id { db.selected = nil }
        }
        mismatches[id] = nil
    }

    func redemptionKey(_ credit: ResetCredit, owner: QuotaLink) throws -> UUID {
        guard verifiedLink(owner.id) == owner else { throw Issue.identity }
        if let key = state.redemptionKeys[owner.id]?[credit.id] { return key }
        let key = UUID()
        try edit { $0.redemptionKeys[owner.id, default: [:]][credit.id] = key }
        return key
    }
}
