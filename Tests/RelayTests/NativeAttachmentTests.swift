import Darwin
import Foundation
import Testing
@testable import Relay

@Test func nativeAttachmentRequiresDesktopAndEngineInSameHome() throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let a = root.appending(path: "original")
    let b = root.appending(path: "returning")
    for home in [a, b] {
        try LocalFiles.directory(home.appending(path: "sqlite"))
        for name in ["sqlite/codex.db", "state_5.sqlite", ".codex-global-state.sqlite"] {
            try Data().write(to: home.appending(path: name))
        }
    }
    let home = b
    let original = a
    let privateDB = b.appending(path: "sqlite/codex.db")
    let db = try FileHandle(forReadingFrom: privateDB)
    let shared = try FileHandle(forReadingFrom: b.appending(path: "state_5.sqlite"))
    defer { try? db.close(); try? shared.close() }

    // The test process stands in for Desktop. Each test child waits for its own pipe to close.
    let cli = URL(fileURLWithPath: "/bin/cat")
    func spawn() throws -> (Process, FileHandle) {
        let input = Pipe(), child = Process()
        child.executableURL = cli
        child.standardInput = input
        child.standardOutput = FileHandle.nullDevice
        child.standardError = shared
        try child.run()
        return (child, input.fileHandleForWriting)
    }
    var name = [CChar](repeating: 0, count: 4096)
    try #require(proc_pidpath(getpid(), &name, UInt32(name.count)) > 0)
    let desktop = URL(
        fileURLWithPath: String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
    let check = NativeAttachment(engine: cli, desktop: desktop)
    let app = DesktopProcess(pid: getpid(), launch: Date())
    #expect(!check.matches(app, home))
    let (child, input) = try spawn()
    defer {
        try? input.close()
        child.waitUntilExit()
    }
    #expect(check.enginePIDs(app, home) == [child.processIdentifier])
    #expect(!check.matches(app, original))
    #expect(!NativeAttachment(engine: desktop, desktop: desktop).matches(app, home))
    #expect(!NativeAttachment(engine: cli, desktop: cli).matches(app, home))

    let link = a.appending(path: "sqlite/codex.db")
    let primary = try FileHandle(forReadingFrom: link)
    #expect(!check.matches(app, original))
    try primary.close()
    let (second, extraInput) = try spawn()
    #expect(Set(check.enginePIDs(app, home)) == Set([child.processIdentifier, second.processIdentifier]))
    try extraInput.close()
    second.waitUntilExit()
    #expect(check.enginePIDs(app, home) == [child.processIdentifier])
    try FileManager.default.removeItem(at: link)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: privateDB)
    #expect(!check.matches(app, original))
    try Data("replaced".utf8).write(to: privateDB, options: .atomic)
    #expect(!check.matches(app, home))
    let state = try FileHandle(forReadingFrom: b.appending(path: ".codex-global-state.sqlite"))
    #expect(check.matches(app, home))
    try state.close()
    #expect(!check.matches(app, home))
}

@Test func attachmentFollowsRenamedBundledHelpersOnly() throws {
    let root = try scratch()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: root) }
    let bundle = root.appending(path: "Test.app/Contents")
    let desktop = bundle.appending(path: "MacOS/Host")
    try LocalFiles.directory(desktop.deletingLastPathComponent())
    let source = root.appending(path: "host.c")
    try Data(
        """
        #include <unistd.h>
        #include <fcntl.h>
        #include <sys/wait.h>
        int main(int argc, char **argv) {
            if (open(".codex-global-state.sqlite", O_RDONLY) < 0) return 1;
            if (fork() == 0) {
                execv(argv[1], argv + 1);
                _exit(1);
            }
            return wait(0) < 0;
        }
        """.utf8
    ).write(to: source)
    let build = Process()
    build.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
    build.arguments = [source.path, "-o", desktop.path]
    try build.run()
    build.waitUntilExit()
    try #require(build.terminationStatus == 0)
    let first = bundle.appending(path: UUID().uuidString)
    try fm.copyItem(at: desktop, to: first)
    let cli = URL(fileURLWithPath: "/bin/cat")
    let attachment = NativeAttachment(engine: cli, desktop: desktop)
    let shared = root.appending(path: "state_5.sqlite")
    let account = root.appending(path: ".codex-global-state.sqlite")
    try Data().write(to: shared)
    try Data().write(to: account)
    let db = try FileHandle(forWritingTo: shared)
    defer { try? db.close() }
    for bundled in [true, false] {
        let folder = root.appending(path: bundled ? "Test.app/Contents/Helpers" : "Test.app/Contents-other")
        try LocalFiles.directory(folder)
        let second = folder.appending(path: UUID().uuidString)
        try fm.copyItem(at: desktop, to: second)
        let process = Process(), input = Pipe(), output = Pipe()
        process.currentDirectoryURL = root
        process.executableURL = desktop
        process.arguments = [first.path, second.path, cli.path]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = db
        try process.run()
        defer { try? input.fileHandleForWriting.close(); process.waitUntilExit() }
        let marker = Data([1])
        try input.fileHandleForWriting.write(contentsOf: marker)
        try #require(try output.fileHandleForReading.read(upToCount: 1) == marker)
        let owner = DesktopProcess(pid: process.processIdentifier, launch: Date())
        #expect(attachment.matches(owner, root) == bundled)
    }
}
