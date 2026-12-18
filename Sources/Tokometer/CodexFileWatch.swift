import Foundation
import Darwin

/// 仅在 Store 的串行队列上使用。只发送文件变化通知，不解析会话内容。
final class CodexFileWatch {
    private struct Entry {
        let inode: ino_t
        let source: DispatchSourceFileSystemObject
    }
    private var entries: [String: Entry] = [:]
    private var needsDiscovery = true
    private var directory: String?

    func cancelAll() {
        for entry in entries.values { entry.source.cancel() }
        entries.removeAll()
    }

    func discoverIfUnknown(_ path: String) {
        if entries[path] == nil { needsDiscovery = true }
    }

    // 在原有全量扫描、日期切换及新会话出现时更新监听范围。
    func refresh(home: URL, full: Bool, queue: DispatchQueue, changed: @escaping (String?) -> Void) -> Set<String> {
        let root = home.appendingPathComponent(".codex/sessions")
        let date = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: Date())
        let day = String(format: "%04d/%02d/%02d", date.year!, date.month!, date.day!)
        var folder = root.appendingPathComponent(day)
        while folder.path != root.path && !FileManager.default.fileExists(atPath: folder.path) {
            folder.deleteLastPathComponent()
        }
        guard full || needsDiscovery || directory != folder.path else { return [] }
        needsDiscovery = false
        directory = folder.path
        var added = Set<String>()
        // 先监听目录，避免发现文件时错过新会话。
        attach(folder.path, isDirectory: true, queue: queue, changed: changed)
        var recent: [DiscoveredFile] = []
        let cutoff = Date().timeIntervalSince1970 - 86400
        fastWalkFiles(root: root.path, matchName: { $0.hasSuffix(".jsonl") }) { file in
            if file.mtime >= cutoff { recent.append(file) }
        }
        let paths = Set(recent.sorted { $0.mtime > $1.mtime }.prefix(16).map(\.path))
        for path in Array(entries.keys) where path != directory && !paths.contains(path) {
            entries.removeValue(forKey: path)?.source.cancel()
        }
        for path in paths {
            if attach(path, isDirectory: false, queue: queue, changed: changed) { added.insert(path) }
        }
        return added
    }

    @discardableResult
    private func attach(_ path: String, isDirectory: Bool, queue: DispatchQueue,
                        changed: @escaping (String?) -> Void) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0,
              (st.st_mode & S_IFMT) == (isDirectory ? S_IFDIR : S_IFREG) else { return false }
        let inode = st.st_ino
        guard entries[path]?.inode != inode else { return false }
        entries.removeValue(forKey: path)?.source.cancel()
        let fd = Darwin.open(path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        guard fstat(fd, &st) == 0, st.st_ino == inode else { Darwin.close(fd); return false }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .extend, .rename, .delete, .revoke], queue: queue)
        entries[path] = Entry(inode: inode, source: source)
        source.setCancelHandler { Darwin.close(fd) }
        source.setEventHandler { [weak self] in
            guard let self, let current = self.entries[path], current.inode == inode else { return }
            if !current.source.data.intersection([.rename, .delete, .revoke]).isEmpty {
                self.entries.removeValue(forKey: path)?.source.cancel()
                self.needsDiscovery = true
            }
            if isDirectory { self.needsDiscovery = true }
            changed(isDirectory ? nil : path)
        }
        source.resume()
        return true
    }
}
