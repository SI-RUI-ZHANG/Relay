import Darwin
import Foundation

struct NativeAttachment: Sendable {
    let engine: URL
    let desktop: URL

    func matches(_ process: DesktopProcess, _ home: URL) -> Bool {
        !enginePIDs(process, home).isEmpty
    }

    func enginePIDs(_ process: DesktopProcess, _ home: URL) -> [pid_t] {
        let app = process.pid
        guard app > 1, executable(app) == desktop.path else { return [] }
        let desktopDBs = ["sqlite/codex.db", ".codex-global-state.sqlite"].compactMap {
            FileID(home.appending(path: $0))
        }
        guard !desktopDBs.isEmpty, let history = FileID(home.appending(path: "state_5.sqlite"))
        else { return [] }

        // Follow only this app's bundled hosts. Tools launched by an engine are not Desktop engines.
        let contents = desktop.deletingLastPathComponent().deletingLastPathComponent().path + "/"
        var hosts = [(app, false)]
        var engines = [pid_t]()
        while let (pid, inherited) = hosts.popLast() {
            let ownsHome = inherited || holds(pid, desktopDBs)
            for child in children(pid) {
                guard let path = executable(child) else { continue }
                if path == engine.path {
                    if ownsHome && holds(child, [history]) { engines.append(child) }
                } else if path.hasPrefix(contents) {
                    hosts.append((child, ownsHome))
                }
            }
        }
        return engines
    }

    private struct FileID {
        let dev: UInt32
        let inode: UInt64
        init?(_ url: URL) {
            var st = stat()
            guard let raw = realpath(url.path, nil) else { return nil }
            defer { free(raw) }
            guard String(cString: raw) == url.path, lstat(url.path, &st) == 0, st.st_uid == getuid(),
                st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1
            else { return nil }
            dev = UInt32(bitPattern: st.st_dev)
            inode = st.st_ino
        }
    }

    private func holds(_ pid: pid_t, _ targets: [FileID]) -> Bool {
        let stride = Int32(MemoryLayout<proc_fdinfo>.stride)
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return false }
        var list = [proc_fdinfo](repeating: .init(), count: Int(bytes / stride) + 8)
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &list, Int32(list.count) * stride)
        for fd in list.prefix(max(0, Int(size / stride))) where fd.proc_fdtype == PROX_FDTYPE_VNODE {
            var info = vnode_fdinfo()
            let n = Int32(MemoryLayout.size(ofValue: info))
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEINFO, &info, n) == n else { continue }
            let file = info.pvi.vi_stat
            if targets.contains(where: { $0.dev == file.vst_dev && $0.inode == file.vst_ino }) { return true }
        }
        return false
    }

    private func executable(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return buffer.withUnsafeBufferPointer { String(validatingCString: $0.baseAddress!) }
    }

    private func children(_ pid: pid_t) -> [pid_t] {
        var ids = [pid_t](repeating: 0, count: 128)
        let n = proc_listchildpids(pid, &ids, Int32(ids.count * MemoryLayout<pid_t>.stride))
        return ids.prefix(max(0, Int(n))).filter { $0 > 1 }
    }
}
