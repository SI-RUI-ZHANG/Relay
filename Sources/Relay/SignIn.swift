import Darwin
import Foundation

extension QuotaSession {
    /// A new login is private until account/read identifies its user and workspace.
    @MainActor func link(
        open: @escaping @MainActor @Sendable (URL) -> Bool,
        existing: @escaping @MainActor @Sendable (QuotaLink) throws -> UUID? = { _ in nil },
        onAuthorized: @escaping @MainActor @Sendable (QuotaLink) throws -> Void
    ) async throws -> (link: QuotaLink, usage: Usage?) {
        let folder = UUID()
        try LocalFiles.requireDirectory(root)
        guard mkdir(location(folder).path, 0o700) == 0 else { throw Issue.unavailable }
        var discard = true
        defer { if discard { try? forget(folder) } }

        var stagedFile: LoginFile?
        let (link, usage) = try await sessionWithUsage(folder, login: true) { client in
            let profile = try await Self.authorize(client, open: open)
            let owner = try QuotaLink(profile: profile, folder: folder)
            guard let file = try checkedHome(folder).login else { throw Issue.login }
            return try await MainActor.run { () throws -> (QuotaLink, QuotaLink?) in
                try Task.checkCancellation()
                if let home = try existing(owner) {
                    // Close the staging CLI first. It may refresh the file while reading usage.
                    stagedFile = file
                    return (try QuotaLink(profile: profile, folder: home), nil)
                }
                try onAuthorized(owner)
                discard = false
                return (owner, owner)
            }
        }
        guard link.folder != folder else { return (link, usage) }

        try Task.checkCancellation()
        guard try existing(link) == link.folder else { throw Issue.identity }
        let home = try checkedHome(link.folder)
        if home.login != nil {
            try await session(link.folder) { client in
                try link.matches(await client.call("account/read", ["refreshToken": false]))
            }
            try Task.checkCancellation()
            guard try existing(link) == link.folder, try checkedHome(link.folder) == home else { throw Issue.identity }
        }
        let stage = try checkedHome(folder)
        guard let stagedFile, stage.login == stagedFile else { throw Issue.login }
        let source = stage.url.appending(path: "auth.json").path
        let target = home.url.appending(path: "auth.json").path
        let flags = UInt32(home.login == nil ? RENAME_EXCL : RENAME_SWAP)
        guard renamex_np(source, target, flags) == 0 else { throw Issue.unavailable }
        do {
            try onAuthorized(link)
        } catch {
            guard (try? checkedHome(link.folder))?.login == stagedFile,
                (try? checkedHome(folder))?.login == home.login, renamex_np(target, source, flags) == 0
            else {
                // An unexpected writer appeared. Preserve both files for recovery.
                discard = false
                throw Issue.unavailable
            }
            throw error
        }
        // Retire the superseded inactive login before the first potentially slow quota read.
        try? forget(folder)
        discard = false
        return (link, try? await read(link))
    }

    private static func authorize(
        _ c: AppServer.Client, open: @escaping @MainActor @Sendable (URL) -> Bool
    ) async throws -> JSON {
        let start = try await c.call("account/login/start", ["type": "chatgpt"])
        guard start["type"] == "chatgpt", let id = start["loginId"].nonempty,
            let link = start["authUrl"].nonempty, let url = URL(string: link), url.scheme == "https",
            url.port == nil, url.user == nil, url.password == nil,
            ["auth.openai.com", "login.openai.com", "chatgpt.com"].contains(url.host ?? ""),
            await open(url)
        else { throw Issue.login }
        try await c.waitForLogin(id)
        return try await c.call("account/read", ["refreshToken": false])
    }
}
