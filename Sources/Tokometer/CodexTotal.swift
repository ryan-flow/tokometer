import Foundation

/// 菜单栏专用统计。使用扫描器已筛选、去重的输出片段，不把合计写回历史。
struct CodexTotal: Equatable, Sendable {
    let source: Source
    let end: Double
    let duration: Double
    let tps: Double
    let segments: Int
    let models: [String]
    let estimated: Bool
    let contributions: [String: Double]

    var label: String {
        if models.count == 1 { return models[0] }
        if source == .antigravity, !models.isEmpty {
            if models.allSatisfy({ $0.lowercased().hasPrefix("gemini-4") }) { return "Gemini 4" }
            if models.allSatisfy({ $0.lowercased().hasPrefix("gemini-") }) { return "Gemini" }
        }
        return source.label
    }
    var tokenText: String {
        (estimated ? "约 " : "") + String(format: "%.0f", tps * duration)
    }

    static func latest(_ samples: [Sample], source: Source = .codex) -> Self? {
        let valid = samples.lazy.filter {
            $0.source == source && $0.end.isFinite && $0.duration > 0 &&
                $0.tps.isFinite && $0.tps > 0
        }
        // 同时完成时取共同覆盖的最短周期，结果不依赖文件扫描顺序。
        guard let latest = valid.max(by: {
            $0.end == $1.end ? $0.duration > $1.duration : $0.end < $1.end
        }) else { return nil }
        // 以最新片段为准，最多回看十秒，避免长请求把很久以前的工作算进来。
        let duration = min(10.0, latest.duration)
        var rate = 0.0
        var count = 0
        var models = Set<String>()
        var contributions = [String: Double]()
        var estimated = false
        for item in valid {
            let overlap = min(item.duration, duration - (latest.end - item.end))
            // 相接的两段没有并行输出。容差仅用于消除浮点时间戳误差。
            guard overlap > 0.000001 else { continue }
            let part = item.tps * (overlap / duration)
            rate += part
            if source == .codex, let id = item.codexThread { contributions[id, default: 0] += part }
            estimated = estimated || overlap + 0.000001 < item.duration
            count += 1
            models.insert(item.model)
        }
        return Self(source: source, end: latest.end, duration: duration, tps: rate, segments: count,
                    models: models.sorted(), estimated: estimated, contributions: contributions)
    }
}
