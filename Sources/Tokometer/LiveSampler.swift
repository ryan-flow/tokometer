import Foundation
import IOKit.ps

/// 只调度实时读数。Codex 的用量记录继续由 Store 的独立文件监听处理。
final class LiveSampler: @unchecked Sendable {
    private let queue = DispatchQueue(label: "tokometer.live", qos: .utility)
    private let reader: LiveReader
    private let onChange: @Sendable (LiveSnapshot) -> Void
    private let economical: () -> Bool
    private let timer: DispatchSourceTimer
    private var sources: [String: DispatchSourceFileSystemObject] = [:]
    private var previous = LiveSnapshot()
    private var lastPoll = -Double.infinity
    private var nextPoll = Double.infinity
    private var checkPowerAt = 0.0
    private var saving = true

    static func usesBatteryOrLowPower() -> Bool {
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled,
              let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return true }
        return type as String != kIOPSACPowerValue
    }

    init(reader: LiveReader = LiveReader(), economical: @escaping () -> Bool = LiveSampler.usesBatteryOrLowPower,
         onChange: @escaping @Sendable (LiveSnapshot) -> Void) {
        self.reader = reader
        self.economical = economical
        self.onChange = onChange
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.poll() }
        timer.schedule(deadline: .now())
        timer.resume()
    }

    deinit {
        timer.cancel()
        for source in sources.values { source.cancel() }
    }

    // 空闲兜底保持在一秒内，避免超过原有 1.4 秒的读数有效期。
    // 只有活跃时或出现文件信号才查电源状态，连续生成期间最多每 5 秒查一次。
    private func interval(now: Double, active: Bool) -> Double {
        guard active else { return 1 }
        if now >= checkPowerAt {
            saving = economical()
            checkPowerAt = now + 5
        }
        return saving ? 1 : 0.5
    }

    private func schedule(active: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        let target = lastPoll + interval(now: now, active: active)
        guard target < nextPoll else { return }
        nextPoll = target
        timer.schedule(deadline: .now() + max(0, target - now), leeway: .milliseconds(active ? 35 : 100))
    }

    private func publish(_ snap: LiveSnapshot) {
        guard previous != snap else { return }
        previous = snap
        onChange(snap)
    }

    private func poll() {
        nextPoll = .infinity
        lastPoll = ProcessInfo.processInfo.systemUptime
        let snap = reader.read { [weak self] rows in
            self?.queue.async { [weak self] in
                guard let self else { return }
                // 直接用刚完成的异步计数，避免多等一轮或重复请求本机服务。
                let updated = self.reader.read(localRows: rows)
                self.publish(updated)
                if !updated.rows.isEmpty { self.schedule(active: true) }
            }
        }
        publish(snap)
        schedule(active: !snap.rows.isEmpty)
        if snap.rows.isEmpty {
            observe(reader.hermes.path, directory: true)
            observe(reader.home.appendingPathComponent("Library/Application Support/RyanLocalAI/models.log").path, directory: false)
        } else if !sources.isEmpty {
            // 生成时由定时器限频，避免每次写入都唤醒应用。
            for source in sources.values { source.cancel() }
            sources.removeAll()
        }
    }

    // 仅监听本地服务日志的写入和 Hermes 缓存目录变化，不读取日志正文。
    private func observe(_ path: String, directory: Bool) {
        guard sources[path] == nil else { return }
        let fd = Darwin.open(path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG) else {
            Darwin.close(fd)
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .revoke], queue: queue)
        sources[path] = source
        source.setCancelHandler { Darwin.close(fd) }
        source.setEventHandler { [weak self] in
            guard let self, let current = self.sources[path], current.handle == fd else { return }
            if !current.data.intersection([.delete, .revoke, .rename]).isEmpty {
                self.sources.removeValue(forKey: path)?.cancel()
            }
            self.schedule(active: true)
        }
        source.resume()
    }
}
