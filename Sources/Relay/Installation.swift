import Foundation
import Security

/// Only run the executable inside the user's signed Desktop installation, never a PATH lookup.
struct Installation: Sendable {
    static let bundleID = "com.openai.codex"
    let engine: URL
    let desktop: URL

    enum Failure: Error { case notInstalled, signature, unsupportedLayout }

    static func verified(at url: URL) async throws -> Self {
        try await Task.detached(priority: .userInitiated) { try Self(appURL: url) }.value
    }

    init(appURL: URL) throws {
        let app = appURL.standardizedFileURL.resolvingSymlinksInPath()
        guard let bundle = Bundle(url: app), bundle.bundleIdentifier == Self.bundleID else {
            throw Failure.notInstalled
        }
        guard let executable = bundle.executableURL else { throw Failure.unsupportedLayout }
        desktop = executable.resolvingSymlinksInPath()
        try Self.check(app, id: Self.bundleID, bundle: true)
        let resources = app.appending(path: "Contents/Resources")
        let paths = ["codex-cli/CodexCLI.app/Contents/MacOS/codex", "codex"]
        guard
            let engine = paths.map({ resources.appending(path: $0) }).first(where: {
                FileManager.default.isExecutableFile(atPath: $0.path)
            }), engine.resolvingSymlinksInPath().path == engine.path
        else { throw Failure.unsupportedLayout }
        try Self.check(engine, id: "codex", bundle: false)
        self.engine = engine
    }

    private static func check(_ url: URL, id: String, bundle: Bool) throws {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let rule = "anchor apple generic and certificate leaf[subject.OU] = \"2DC432GLL2\" and identifier \"\(id)\""
        // Validate the two signed executables directly, not hundreds of MB of unrelated app assets.
        let flags: SecCSFlags = bundle ? SecCSFlags(rawValue: kSecCSDoNotValidateResources) : []
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
            SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
            let requirement, SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
        else { throw Failure.signature }
    }
}
