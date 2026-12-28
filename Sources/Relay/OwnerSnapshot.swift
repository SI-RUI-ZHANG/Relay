import CryptoKit
import Darwin
import Foundation
import SQLite3

/// Desktop can retain several inactive owners in the same file. Only the currently
/// referenced scope can supply a route or corroborate a running login.
struct OwnerSnapshot: Sendable {
    private static let ownerKey = "electron-renderer-content-owner"
    private static let documentKey = "local-document-identity"
    private static let routeKey = "desktop-last-route-v1"
    private static let queueKey = "queued-follow-ups"
    private let owner: String?
    private let documentID: String?
    private let queuedThreads: Set<String>?
    var queued: Bool { queuedThreads?.isEmpty != true }

    func hasPendingInput(_ thread: String) -> Bool {
        queuedThreads?.contains(thread.lowercased()) != false
    }
    let route: String?

    static func digest(_ id: String) -> String? {
        let parts = id.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty }), let data = try? JSONEncoder().encode(parts) else {
            return nil
        }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func matches(_ id: String) -> Bool {
        guard let owner, Self.digest(id) == owner else { return false }
        return documentID == nil || documentID == id
    }

    static func read(_ home: URL, poll: LocalQuery.Poll? = nil) throws -> Self {
        let path = home.appending(path: ".codex-global-state").path
        let fields: [String: Any]
        if try exists(path + ".sqlite") {
            fields = try query(path + ".sqlite", poll: poll)
        } else if try exists(path + ".json") {
            let bytes = try Data(contentsOf: URL(fileURLWithPath: path + ".json"))
            guard let root = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
                throw Issue.provider
            }
            let owner = root[ownerKey] as? String
            let scope = owner.flatMap { root["electron-owner-atoms:" + $0] as? [String: Any] }
            var result = [String: Any]()
            result[ownerKey] = root[ownerKey]
            result[queueKey] = root[queueKey]
            result[documentKey] = scope?[documentKey]
            result[routeKey] = scope?[routeKey]
            fields = result
        } else {
            guard try !exists(path + ".json.bak") else { throw Issue.provider }
            fields = [:]
        }
        let owner = fields[ownerKey] as? String
        guard fields[ownerKey] == nil || owner != nil else { throw Issue.identity }
        var identity: String?
        if let raw = fields[documentKey] {
            guard let doc = raw as? [String: Any],
                let user = doc["userId"] as? String, let workspace = doc["accountId"] as? String,
                !user.isEmpty, !workspace.isEmpty, !user.contains("/"), !workspace.contains("/")
            else { throw Issue.identity }
            identity = user + "/" + workspace
        }
        // An unreadable queue must not be interpreted as an empty one.
        var queued: Set<String>? = []
        if let field = fields[queueKey], (field as? [Any])?.isEmpty != true {
            if let map = field as? [String: Any] {
                for (id, raw) in map {
                    guard UUID(uuidString: id) != nil, let items = raw as? [Any] else { queued = nil; break }
                    if !items.isEmpty { queued?.insert(id.lowercased()) }
                }
            } else {
                queued = nil
            }
        }
        let value = fields[routeKey]
        let pathValue = (value as? [String: Any])?["route"] as? String ?? value as? String
        return Self(owner: owner, documentID: identity, queuedThreads: queued, route: pathValue.flatMap(localThread))
    }

    static func localThread(_ route: String) -> String? {
        guard route.hasPrefix("/local/") else { return nil }
        let id = String(route.dropFirst(7).prefix(36))
        guard UUID(uuidString: id) != nil, route == "/local/" + id || route == "/local/" + id + "?hostId=local"
        else { return nil }
        return id.lowercased()
    }

    private static func exists(_ path: String) throws -> Bool {
        var info = stat()
        if lstat(path, &info) != 0 {
            guard errno == ENOENT else { throw Issue.provider }
            return false
        }
        guard info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            throw Issue.provider
        }
        return true
    }

    private static func query(_ path: String, poll: LocalQuery.Poll?) throws -> [String: Any] {
        let sql = """
            SELECT key, value FROM settings
            WHERE (scope = 'global' AND key IN ('\(ownerKey)','\(queueKey)'))
               OR (scope = 'electron-owner-atoms:' || (
                   SELECT json_extract(value, '$') FROM settings
                   WHERE scope = 'global' AND key = '\(ownerKey)'
               ) AND key IN ('\(documentKey)','\(routeKey)'))
            """
        let result = try LocalQuery.read(URL(fileURLWithPath: path), sql, poll: poll) { stmt -> [String: Any]? in
            var fields = [String: Any]()
            while true {
                switch sqlite3_step(stmt) {
                case SQLITE_DONE: return fields
                case SQLITE_ROW:
                    guard let key = sqlite3_column_text(stmt, 0), let v = sqlite3_column_text(stmt, 1) else {
                        throw Issue.provider
                    }
                    let name = String(cString: key)
                    guard fields[name] == nil else { throw Issue.provider }
                    fields[name] = try JSONSerialization.jsonObject(
                        with: Data(bytes: v, count: Int(sqlite3_column_bytes(stmt, 1))), options: .fragmentsAllowed)
                default: return nil
                }
            }
        }
        guard let result else { throw Issue.provider }
        return result
    }
}
