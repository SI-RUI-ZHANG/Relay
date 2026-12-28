import Foundation

struct AppServer: Sendable {
    let executable: URL
    let home: URL
    var accountOnly = false
    var managedLogin = false

    static func environment(home: URL) -> [String: String] {
        [
            "HOME": home.path, "CFFIXED_USER_HOME": home.path, "CODEX_HOME": home.path,
            "CODEX_SQLITE_HOME": home.path, "TMPDIR": NSTemporaryDirectory(),
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        ]
    }
    var arguments: [String] {
        [
            "app-server", "--listen", "stdio://", "-c", "analytics.enabled=false", "-c",
            "check_for_update_on_startup=false",
        ]
            + (managedLogin
                ? ["-c", "cli_auth_credentials_store=\"file\"", "-c", "features.secret_auth_storage=false"] : [])
            + (accountOnly ? ["--disable", "plugins"] : [])
    }

    func run<T: Sendable>(
        timeout: Duration, _ operation: @escaping @Sendable (Client) async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await Task.sleep(for: timeout)
                throw Issue.unavailable
            }
            group.addTask {
                let client = try Client(self)
                defer { client.io.close() }
                _ = try await client.call(
                    "initialize",
                    [
                        "clientInfo": ["name": "relay", "title": "Relay", "version": .string(RelayApp.version)],
                        "capabilities": ["experimentalApi": true],
                    ])
                try client.io.send(["method": "initialized"])
                let result = try await operation(client)
                guard client.io.close() else { throw Issue.provider }
                return result
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw Issue.unavailable }
            return result
        }
    }

    final class Client: QuotaRPC {
        fileprivate let io: Stdio
        private var input: AsyncStream<Data>.Iterator
        private var bytes = Data()
        private var next = 0
        fileprivate init(_ spec: AppServer) throws {
            io = try Stdio(spec)
            input = io.chunks.makeAsyncIterator()
        }

        private func receive() async throws -> JSON {
            while !Task.isCancelled {
                guard let newline = bytes.firstIndex(of: 10) else {
                    guard let data = await input.next() else {
                        try Task.checkCancellation()
                        throw Issue.provider
                    }
                    guard bytes.count + data.count <= 16 * 1024 * 1024 else { throw Issue.provider }
                    bytes.append(data)
                    continue
                }
                let message = try JSONDecoder().decode(JSON.self, from: bytes[..<newline])
                bytes.removeSubrange(...newline)
                guard message["method"] == .null || message["id"] == .null else { throw Issue.provider }
                return message
            }
            throw CancellationError()
        }

        func call(_ method: String, _ params: JSON) async throws -> JSON {
            try Task.checkCancellation()
            next += 1
            try io.send(["id": .int(next), "method": .string(method), "params": params])
            while true {
                let r = try await receive()
                if r["method"] != .null { continue }
                guard r["id"].integer == next, r["error"] == .null else { throw Issue.provider }
                return r["result"]
            }
        }

        func waitForLogin(_ id: String) async throws {
            while true {
                let message = try await receive()
                guard message["method"] == "account/login/completed", message["params"]["loginId"].text == id
                else { continue }
                guard message["params"]["success"] == true else { throw Issue.login }
                return
            }
        }
    }
}
