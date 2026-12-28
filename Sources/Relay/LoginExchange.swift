import Darwin
import Foundation

/// While a Relay login is active, its slot holds the original Desktop login.
/// Record the displaced file before swapping, so a restart can identify which side owns it.
struct LoginExchange: Codable, Equatable {
    typealias File = QuotaSession.LoginFile
    let folder: UUID
    let original: File?
    let originalID: String?

    func swap(home: URL, quota: QuotaSession, current: File?, saved: File?) throws {
        let slot = try quota.checkedHome(folder).url
        let slotLock = try Self.lock(slot)
        defer { close(slotLock) }
        guard current != saved,
            try QuotaSession.loginFile(at: home) == current,
            try quota.checkedHome(folder).login == saved
        else { throw Issue.identity }
        let a = home.appending(path: "auth.json").path
        let b = slot.appending(path: "auth.json").path
        let flags = UInt32(current == nil || saved == nil ? RENAME_EXCL : RENAME_SWAP)
        guard renamex_np(current == nil ? b : a, current == nil ? a : b, flags) == 0 else { throw Issue.unavailable }
    }

    static func lock(_ directory: URL) throws -> Int32 {
        var info = stat()
        guard let canonical = realpath(directory.path, nil) else { throw Issue.identity }
        defer { free(canonical) }
        guard String(cString: canonical) == directory.path,
            lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
            info.st_uid == getuid(), info.st_mode & 0o022 == 0
        else { throw Issue.identity }
        let fd = open(
            directory.appending(path: "auth.lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw Issue.unavailable }
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & S_IFMT == S_IFREG,
            flock(fd, LOCK_EX | LOCK_NB) == 0
        else {
            close(fd)
            throw Issue.busy
        }
        return fd
    }
}

extension NativeHandoff {
    struct Switch {
        let previous: LoginExchange?
        let next: LoginExchange?
        var outgoing: LoginExchange.File?
        let incoming: LoginExchange.File?
        var reversed: Self {
            Self(previous: next, next: previous, outgoing: incoming, incoming: outgoing)
        }
    }

    func prepareLogin(_ target: QuotaLink, source: DesktopSession?, verified: LoginExchange.File?) async throws
        -> Switch
    {
        let home = desktop.home
        let before = try QuotaSession.loginFile(at: home)
        let login = try await AppServer(executable: quota.cli, home: home, accountOnly: true).run(timeout: .seconds(15))
        { client in
            let settings = try await client.call("config/read", ["includeLayers": false, "excludeOrigins": true])[
                "config"]
            guard settings["cli_auth_credentials_store"] == "file", settings["features"]["secret_auth_storage"] != true
            else { throw Issue.unavailable }
            let report = try await client.call("account/read", ["refreshToken": false])
            if report.dictionary?["account"] == .null { return nil as String? }
            return try QuotaLink(profile: report, folder: target.folder).id
        }
        guard (login == nil) == (before == nil),
            source?.owner.map({ $0.id == login }) ?? true,
            try QuotaSession.loginFile(at: home) == before
        else { throw Issue.identity }
        let previous = try mounted()
        if let previous, let login, db.state.account(login)?.folder != previous.folder { throw Issue.identity }
        if login == target.id {
            return Switch(previous: previous, next: previous, outgoing: before, incoming: before)
        }
        if let previous, previous.originalID == target.id {
            return Switch(previous: previous, next: nil, outgoing: before, incoming: previous.original)
        }
        guard previous?.folder != target.folder else { throw Issue.login }
        let incoming = try await quota.verify(target, cached: verified)
        let next = LoginExchange(
            folder: target.folder, original: previous == nil ? before : previous?.original,
            originalID: previous == nil ? login : previous?.originalID)
        return Switch(previous: previous, next: next, outgoing: before, incoming: incoming)
    }

    func mounted() throws -> LoginExchange? {
        guard let current = db.state.exchange else { return nil }
        return try quota.checkedHome(current.folder).login == current.original ? current : nil
    }

    func install(_ change: Switch) throws {
        let home = desktop.home
        guard desktop.state() == .closed, desktop.released(),
            try mounted() == change.previous, try QuotaSession.loginFile(at: home) == change.outgoing
        else { throw Issue.identity }
        if change.previous == change.next { return }
        let lock = try LoginExchange.lock(home)
        defer { close(lock) }
        if let prev = change.previous, change.outgoing != prev.original {
            try prev.swap(home: home, quota: quota, current: change.outgoing, saved: prev.original)
        }
        do {
            try db.edit { $0.exchange = change.next }
            if let next = change.next {
                try next.swap(home: home, quota: quota, current: next.original, saved: change.incoming)
            }
        } catch {
            // The previous login is already back in its slot. Restore its ownership record before reactivating it.
            if db.state.exchange != change.previous { try db.edit { $0.exchange = change.previous } }
            if let prev = change.previous, change.outgoing != prev.original {
                try prev.swap(home: home, quota: quota, current: prev.original, saved: change.outgoing)
            }
            throw error
        }
    }

    func restoreIfClosed(_ id: String) async throws {
        guard let owner = db.state.account(id), db.state.exchange?.folder == owner.folder else { return }
        guard let loan = try mounted() else {
            try db.edit { $0.exchange = nil }
            return
        }
        guard desktop.state() == .closed, desktop.released() else { throw Issue.busy }
        let current = try QuotaSession.loginFile(at: desktop.home)
        if current != nil {
            try await sessions(for: owner).session(owner.folder) { client in
                try owner.matches(await client.call("account/read", ["refreshToken": false]))
            }
        }
        try install(Switch(previous: loan, next: nil, outgoing: current, incoming: loan.original))
    }
}
