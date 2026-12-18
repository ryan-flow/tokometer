import Foundation

/// 仅在扫描队列上读取 Codex 的本地名称索引。对话名不写入速度缓存。
final class CodexThreadIndex {
    private var stamp: (Double, UInt64)?
    private var names: [String: String] = [:]
    private struct Entry: Decodable {
        var id: String
        var thread_name: String
    }

    func snapshot(home: URL, files: [String: FileState]) -> [String: CodexTask] {
        let path = home.appendingPathComponent(".codex/session_index.jsonl").path
        if let stat = fastStat(path), stamp?.0 != stat.mtime || stamp?.1 != stat.size {
            var titles: [String: String] = [:]
            let decoder = JSONDecoder()
            let offset = forEachLine(path: path, from: 0) { bytes in
                guard bytes.count < 65536, let record = try? decoder.decode(Entry.self, from: Data(bytes)) else { return }
                let title = record.thread_name.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                titles[record.id] = String(title.prefix(140))
            }
            if offset == stat.size {
                names = titles
                stamp = (stat.mtime, stat.size)
            }
        }
        var result: [String: CodexTask] = [:]
        for (key, file) in files where key.hasPrefix("codex/") {
            let id = file.threadId ?? key
            let title = names[id] ?? ""
            let task = CodexTask(title: title.isEmpty ? nil : title, child: file.parentThread != nil,
                                 started: file.codexStarted, changed: file.codexActivity ?? 0,
                                 tool: file.codexTool ?? false)
            if let old = result[id], old.changed > task.changed { continue }
            result[id] = task
        }
        return result
    }
}

struct CodexTask: Equatable, Sendable {
    let title: String?
    let child: Bool
    let started: Double?
    let changed: Double
    let tool: Bool
}

struct CodexThreadRow: Identifiable, Equatable {
    let id: String
    let title: String
    let status: String
    let running: Bool
    let latest: Double?
    let contribution: Double?
    let updated: Double?
    let child: Bool

    static func list(tasks: [String: CodexTask], samples: [Sample], total: CodexTotal?,
                     now: Double = Date().timeIntervalSince1970) -> [Self] {
        var latest: [String: Sample] = [:]
        var ids = Set(total?.contributions.keys.map { $0 } ?? [])
        for (id, task) in tasks where task.started != nil && now - task.changed <= 900 { ids.insert(id) }
        for s in samples where s.source == .codex {
            guard let id = s.codexThread, ids.contains(id), s.end > (latest[id]?.end ?? 0) else { continue }
            latest[id] = s
        }
        let repeats = Dictionary(grouping: ids.compactMap { tasks[$0]?.title }, by: { $0 })
        return ids.map { id -> Self in
            let task = tasks[id]
            let age = now - (task?.changed ?? 0)
            let running = task?.started != nil && age <= 180
            let sample = latest[id].flatMap { $0.end >= (task?.started ?? 0) ? $0 : nil }
            let name = task?.title ?? (task?.child == true ? "子 Agent" : "未命名对话")
            let suffix = task?.title == nil || (repeats[name]?.count ?? 0) > 1 ? " · " + String(id.suffix(6)) : ""
            let status = running ? (task?.tool == true ? "工具调用" : "进行中")
                : (task?.started != nil ? "暂无新记录" : "已结束")
            return Self(id: id, title: name + suffix, status: status, running: running,
                        latest: sample?.tps, contribution: total?.contributions[id], updated: sample?.end,
                        child: task?.child ?? false)
        }.sorted {
            if $0.running != $1.running { return $0.running }
            let a = tasks[$0.id]?.started ?? 0, b = tasks[$1.id]?.started ?? 0
            return a == b ? $0.id < $1.id : a < b
        }
    }
}
