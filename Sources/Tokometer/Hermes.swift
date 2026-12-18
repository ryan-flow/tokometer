import Foundation
import CryptoKit

// Hermes 的 INFO 行在一次 API 调用结束时才包含权威的输出 token 数和耗时。
// 只接受运行时记录的固定结构，跳过消息正文、工具、请求转储和用量缺失的行。
enum HermesUsage {
    static let pattern = try! NSRegularExpression(pattern:
        #"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}[,.]\d{3}) INFO (?:\[[^\]\r\n]{1,256}\] )?agent\.(?:conversation_loop|turn_usage): API call #\d+: model=([A-Za-z0-9._+:/@-]{1,150}) provider=[A-Za-z0-9._+:/@-]{1,100} in=\d+ out=(\d{1,8}) total=\d+ latency=(\d{1,6}(?:\.\d{1,6})?)s(?=\s|$)"#)

    // Hermes 使用本机时间。将 Swift 格式化器限制到本地日志的固定格式。
    static func dateParser() -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd HH:mm:ss,SSS"
        f.isLenient = false
        return f
    }

    static func parse(_ line: UnsafeRawBufferPointer, dates: DateFormatter) -> (Sample, String)? {
        guard line.count >= 88, line.count <= 4096,
              bytesContains(line, "API call #"), bytesContains(line, " latency=") else { return nil }
        let raw = String(decoding: line, as: UTF8.self)
        guard let m = pattern.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)) else { return nil }
        func field(_ index: Int) -> String {
            guard let r = Range(m.range(at: index), in: raw) else { return "" }
            return String(raw[r])
        }
        guard let end = dates.date(from: field(1).replacingOccurrences(of: ".", with: ",")),
              let tokens = Int(field(3)), tokens > 0, tokens <= 10_000_000,
              let seconds = Double(field(4)), seconds > 0, seconds < 86400 else { return nil }
        // 文件轮换后同一行可能在不同文件被看到。哈希仅用于去重，不保存会话和请求标识。
        let id = "hermes:" + Data(SHA256.hash(data: Data(field(0).utf8))).base64EncodedString()
        return (Sample(source: .hermes, model: field(2), end: end.timeIntervalSince1970,
                       duration: seconds, tokens: tokens), id)
    }

    static func isLog(_ name: String) -> Bool {
        if name == "agent.log" { return true }
        let prefix = "agent.log."
        guard name.hasPrefix(prefix) else { return false }
        let n = name.dropFirst(prefix.count)
        return !n.isEmpty && n.allSatisfy { $0.isASCII && $0.isNumber }
    }
}

extension Scanner {
    var hermesLogs: URL {
        (hermesHome ?? home.appendingPathComponent(".hermes")).appendingPathComponent("logs")
    }

    // 与原有扫描器共用增量读取、FSEvents 通知和历史记录。轮换时按文件标识重置偏移。
    func scanHermes(now: Double, seenKeys: inout Set<String>?, _ out: inout [Sample]) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: hermesLogs.path) else { return }
        var dates: DateFormatter?
        for name in names where HermesUsage.isLog(name) {
            let path = hermesLogs.appendingPathComponent(name).path
            guard let a = try? fm.attributesOfItem(atPath: path),
                  a[.type] as? FileAttributeType == .typeRegular,
                  let stamp = (a[.modificationDate] as? Date)?.timeIntervalSince1970, stamp >= now - lookback,
                  let inode = (a[.systemFileNumber] as? NSNumber)?.uint64Value,
                  let size = (a[.size] as? NSNumber)?.uint64Value else { continue }
            seenKeys?.insert(path)
            var st = cache.files[path] ?? FileState()
            if st.hermesInode != inode || st.size > size || (st.size == size && st.stamp != stamp) {
                st = FileState()
            }
            if st.hermesInode == inode && st.offset == size && st.stamp == stamp { continue }
            if dates == nil { dates = HermesUsage.dateParser() }
            guard let parser = dates else { continue }
            st.offset = forEachLine(path: path, from: st.offset) { line in
                guard let (s, id) = HermesUsage.parse(line, dates: parser),
                      s.end <= now + 2 else { return }
                self.add(s, id: id, now: now, &out)
            }
            st.size = size
            st.stamp = stamp
            st.hermesInode = inode
            if !ephemeral { cache.files[path] = st }
        }
    }
}
