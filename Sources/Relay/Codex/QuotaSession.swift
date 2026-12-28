import Darwin
import Foundation

struct QuotaLink: Codable, Sendable, Equatable, Identifiable {
    let folder: UUID
    let user: String
    let workspace: String
    let email: String
    let label: String
    let plan: String
    var id: String { user + "/" + workspace }

    init(profile: JSON, folder: UUID) throws {
        let account = profile["account"]
        guard account["type"] == "chatgpt", let email = account["email"].nonempty,
            let user = profile["userId"].nonempty, !user.contains("/"),
            let workspace = profile["workspaceRouting"]["chatgptAccountId"].nonempty, !workspace.contains("/")
        else { throw Issue.identity }
        self.folder = folder
        self.email = email
        self.user = user
        self.workspace = workspace
        label = account["workspaceName"].nonempty ?? workspace
        plan = account["planType"].nonempty?.lowercased() ?? ""
    }

    var planName: String {
        switch plan {
        case "promax": "Pro 500"
        case "pro": "Pro 200"
        case "prolite": "Pro 100"
        default: plan.capitalized
        }
    }

    func matches(_ profile: JSON) throws {
        let current = try QuotaLink(profile: profile, folder: folder)
        guard current.user == user, current.workspace == workspace, current.email == email else { throw Issue.identity }
    }
}

protocol QuotaRPC {
    func call(_ method: String, _ params: JSON) async throws -> JSON
}

struct QuotaSession: Sendable {
    let root: URL
    let cli: URL
    var active: (folder: UUID, home: URL)? = nil

    func location(_ id: UUID) -> URL { root.appending(path: "Usage-" + id.uuidString) }

    // The CLI owns the file. Relay only checks its metadata and never opens it.
    struct LoginFile: Equatable, Codable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: time_t
        let nanos: Int
    }

    static func loginFile(at home: URL) throws -> LoginFile? {
        var info = stat()
        guard lstat(home.appending(path: "auth.json").path, &info) == 0 else {
            guard errno == ENOENT else { throw Issue.identity }
            return nil
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1,
            info.st_mode & 0o077 == 0, info.st_size > 0
        else { throw Issue.identity }
        return LoginFile(
            device: info.st_dev, inode: info.st_ino, size: info.st_size,
            seconds: info.st_mtimespec.tv_sec, nanos: info.st_mtimespec.tv_nsec)
    }

    func checkedHome(_ id: UUID) throws -> (url: URL, login: LoginFile?) {
        let home = location(id)
        guard let canonical = realpath(home.path, nil) else { throw Issue.identity }
        defer { free(canonical) }
        guard String(cString: canonical) == home.path,
            (try? LocalFiles.requireDirectory(root)) != nil,
            (try? LocalFiles.requireDirectory(home)) != nil
        else { throw Issue.identity }
        return (home, try Self.loginFile(at: home))
    }

    /// Only for a scratch login. Signing out never removes an account directory.
    func forget(_ id: UUID) throws {
        let dir = location(id)
        try LocalFiles.requireDirectory(root)
        try LocalFiles.requireDirectory(dir)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let registry = root.appending(path: "accounts.json")
        if FileManager.default.fileExists(atPath: registry.path) {
            let saved = try LocalFiles.read(Library.self, at: registry)
            guard saved.exchange?.folder != id,
                !saved.accounts.contains(where: { $0.folder == id })
            else { throw Issue.busy }
        }
        if names.isEmpty {
            guard rmdir(dir.path) == 0 else { throw Issue.busy }
            return
        }
        guard
            !names.contains(where: {
                $0.hasPrefix(".codex-global-state")
                    || ["sessions", "archived_sessions", "thread-writer-locks"].contains($0)
            })
        else { throw Issue.busy }
        try FileManager.default.removeItem(at: dir)
    }

    func session<T: Sendable>(
        _ id: UUID, login: Bool = false,
        operation: @escaping @Sendable (AppServer.Client) async throws -> T
    ) async throws -> T {
        let native = active.flatMap { $0.folder == id ? $0.home : nil }
        let dir = try native ?? checkedHome(id).url
        return try await AppServer(executable: cli, home: dir, accountOnly: true, managedLogin: native == nil).run(
            timeout: login ? .seconds(330) : .seconds(30), operation)
    }

    func verify(_ link: QuotaLink, cached: LoginFile? = nil) async throws -> LoginFile {
        guard let login = try checkedHome(link.folder).login else { throw Issue.login }
        if cached == login { return login }
        try await session(link.folder) { c in
            try link.matches(await c.call("account/read", ["refreshToken": false]))
        }
        guard try checkedHome(link.folder).login == login else { throw Issue.identity }
        return login
    }

    func logout(
        _ owner: QuotaLink, isInactive: @escaping @MainActor @Sendable (String) -> Bool
    ) async throws {
        try await session(owner.folder) { c in
            let profile = try await c.call("account/read", ["refreshToken": false])
            let signedOut = profile.dictionary?["account"] == .null
            if !signedOut { try owner.matches(profile) }
            guard await isInactive(owner.id) else { throw Issue.busy }
            if signedOut { return }
            _ = try await c.call("account/logout", .null)
            let after = try await c.call("account/read", ["refreshToken": false])
            guard after.dictionary?["account"] == .null else { throw Issue.identity }
        }
        guard try checkedHome(owner.folder).login == nil else { throw Issue.identity }
    }

    func read(_ owner: QuotaLink) async throws -> Usage {
        let file = active?.folder == owner.folder ? nil : try checkedHome(owner.folder).login
        var usage = try await session(owner.folder) { c in try await Self.snapshot(owner, c) }
        if let file, try checkedHome(owner.folder).login == file { usage.verifiedLogin = file }
        return usage
    }

    @MainActor func sessionWithUsage<Value: Sendable>(
        _ id: UUID, login: Bool = false,
        operation: @escaping @Sendable (AppServer.Client) async throws -> (Value, QuotaLink?)
    ) async throws -> (Value, Usage?) {
        // The session timeout can win even after the operation committed.
        var committed: Value?
        let confirm: @MainActor @Sendable (Value) -> Void = { committed = $0 }
        do {
            return try await session(id, login: login) { c in
                let (value, owner) = try await operation(c)
                // A returning owner still needs a clean CLI exit before the login can be installed.
                guard let owner else { return (value, nil) }
                await confirm(value)
                return (value, try await Self.snapshot(owner, c))
            }
        } catch {
            guard let committed else { throw error }
            if !login, error as? Issue == .identity { throw Issue.unknownReset }
            return (committed, nil)
        }
    }

    static func snapshot(_ owner: QuotaLink, _ c: any QuotaRPC) async throws -> Usage {
        try owner.matches(await c.call("account/read", ["refreshToken": false]))
        let response = try await c.call("account/rateLimits/read", ["excludeResetCreditDetails": false])
        try owner.matches(await c.call("account/read", ["refreshToken": false]))
        return try Usage.parse(response, for: owner, now: Date())
    }

    func apply(_ credit: ResetCredit, owner: QuotaLink, key: UUID) async throws -> (outcome: String, usage: Usage?) {
        try await sessionWithUsage(owner.folder) { c in
            (try await Self.redeem(credit, owner: owner, key: key, on: c), owner)
        }
    }

    static func redeem(_ credit: ResetCredit, owner: QuotaLink, key: UUID, on c: any QuotaRPC) async throws -> String {
        let current = try await snapshot(owner, c)
        guard current.resets?.next(at: Date()) == credit else { throw Issue.creditChanged }
        try Task.checkCancellation()
        do {
            let reply = try await c.call(
                "account/rateLimitResetCredit/consume",
                ["creditId": .string(credit.id), "idempotencyKey": .string(key.uuidString)])
            guard let code = reply["outcome"].text,
                ["reset", "nothingToReset", "noCredit", "alreadyRedeemed"].contains(code)
            else { throw Issue.unknownReset }
            return code
        } catch { throw Issue.unknownReset }
    }
}
