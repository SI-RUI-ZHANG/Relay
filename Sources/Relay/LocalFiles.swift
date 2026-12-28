import Foundation
import Darwin

/// Private coordination and registry files live outside the native Codex directory.
enum LocalFiles {
    static let recordLimit = 2_000_000
    static var support: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/Relay Preview")
    }

    static func directory(_ url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try requireDirectory(url)
    }

    static func requireDirectory(_ url: URL) throws {
        var stat = stat()
        guard lstat(url.path, &stat) == 0, stat.st_uid == getuid(),
            stat.st_mode & S_IFMT == S_IFDIR, stat.st_mode & 0o077 == 0
        else {
            throw CocoaError(.fileReadNoPermission)
        }
    }

    static func read<T: Decodable>(_ type: T.Type, at url: URL) throws -> T {
        var stat = stat()
        guard lstat(url.path, &stat) == 0, stat.st_uid == getuid(),
            stat.st_mode & S_IFMT == S_IFREG, stat.st_nlink == 1, stat.st_mode & 0o077 == 0, stat.st_size < recordLimit
        else {
            throw CocoaError(.fileReadNoPermission)
        }
        return try JSONDecoder().decode(type, from: Data(contentsOf: url))
    }

    static func save<T: Encodable>(_ value: T, at url: URL) throws {
        try write(JSONEncoder().encode(value), at: url)
    }

    static func write(_ bytes: Data, at url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try requireDirectory(dir)
        guard bytes.count < recordLimit else { throw CocoaError(.fileWriteOutOfSpace) }
        let temp = dir.appending(path: UUID().uuidString)
        let fd = Darwin.open(temp.path, O_EXCL | O_WRONLY | O_CLOEXEC | O_CREAT, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        try handle.write(contentsOf: bytes)
        try handle.synchronize()
        try handle.close()
        guard rename(temp.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}
