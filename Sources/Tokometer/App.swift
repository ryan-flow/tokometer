import SwiftUI
import Charts
import ServiceManagement

@main
enum Main {
    static func main() {
        if CommandLine.arguments.contains("--dump") { dump(); return }
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            let dark = args.contains("--dark")
            let collapsed = args.firstIndex(of: "--collapse").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
                .map { Set($0.split(separator: ",").compactMap { Source(rawValue: String($0)) }) } ?? []
            let window = args.firstIndex(of: "--window").flatMap { $0 + 1 < args.count ? StatsWindow(rawValue: args[$0 + 1]) : nil }
            MainActor.assumeIsolated { snapshot(to: args[i + 1], dark: dark, collapsed: collapsed, window: window) }
            return
        }
        TokometerApp.main()
    }

    /// `--snapshot <path> [--dark] [--collapse codex,antigravity] [--window 7D]`: renders the panel to a PNG
    /// from cached data (README screenshots). Doesn't touch the app's saved settings.
    @MainActor static func snapshot(to path: String, dark: Bool, collapsed: Set<Source>, window: StatsWindow?) {
        let store = Store()
        store.loadCachedForSnapshot(collapsed: collapsed)
        if let window { store.window = window }
        // The live panel sits on the menu's material; give the image an opaque card instead,
        // and show the whole list rather than a scroll view cut mid-row.
        let card = PanelView(maxListHeight: .infinity)
            .environment(store)
            .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.12)))
        // Render through a real window so AppKit controls draw like they do live.
        let host = NSHostingView(rootView: card)
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        for _ in 0..<3 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            window.setContentSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
        }
        let size = host.bounds.size
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
        rep.size = size  // 2x (Retina) pixels
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    /// `--dump [--days N]`: fresh scan without cache, printing per-model stats (for debugging the parsers).
    static func dump() {
        let args = CommandLine.arguments
        let days = args.firstIndex(of: "--days").flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil } ?? 1
        let scanner = Scanner(lookback: days * 86400, ephemeral: true)
        let t0 = Date()
        let samples = scanner.scan()
        print(String(format: "scanned in %.1fs, %d samples", Date().timeIntervalSince(t0), samples.count))
        for (key, list) in Dictionary(grouping: samples, by: \.key).sorted(by: { $0.key < $1.key }) {
            let tokens = list.reduce(0) { $0 + $1.tokens }, secs = list.reduce(0) { $0 + $1.duration }
            print(String(format: "%-36@ n=%5d  median %6.1f  aggregate %6.1f t/s", key as NSString, list.count,
                         Store.median(list.map(\.tps)), Double(tokens) / secs))
        }
    }
}

struct TokometerApp: App {
    @State private var store: Store = {
        let s = Store()
        s.start()
        return s
    }()

    var body: some Scene {
        MenuBarExtra {
            PanelView().environment(store)
        } label: {
            BarLabel().environment(store)
        }
        .menuBarExtraStyle(.window)
    }
}

struct BarLabel: View {
    @Environment(Store.self) private var store

    var body: some View {
        let active = ActiveLabel(rows:store.menuRows,showName:store.showModelInBar)
        Image(nsImage: active.render()).renderingMode(.template)
            .accessibilityLabel(active.title)
            .help(active.title)
    }
}

struct PanelView: View {
    @Environment(Store.self) private var store
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var listHeight: CGFloat = 0
    @State private var panelHeight: CGFloat = 0
    var maxListHeight: CGFloat = 248

    var body: some View {
        @Bindable var store = store
        let stats = store.stats
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("输出速度 · t/s").font(.headline)
                Spacer()
                Picker("", selection: $store.window) {
                    ForEach(StatsWindow.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 220)
            }

            let threads = store.codexRows
            let codexActive = (store.codexTotal.map { Date().timeIntervalSince1970 - $0.end <= 30 * 60 } ?? false)
                || threads.contains(where: \.running)
                || (store.codexTotal?.end ?? 0) >= (store.agyTotal?.end ?? 0)
            let showCodexCard = store.codexTotal != nil || !threads.isEmpty
            if showCodexCard && codexActive {
                ThreadPanel(total:store.codexTotal, rows:threads)
            }
            let liveRows = store.live.rows.filter { $0.source != .codex }
            ScrollView {
                VStack(alignment:.leading,spacing:10) {
                    if !liveRows.isEmpty {
                        VStack(alignment:.leading,spacing:6) {
                            Text("当前输出活动").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            ScrollView {
                                VStack(alignment:.leading,spacing:6) {
                                    ForEach(liveRows) { row in
                                        HStack {
                                            VStack(alignment:.leading,spacing:2) {
                                                Text("\(row.source.label) · \(row.model)").lineLimit(1).truncationMode(.middle)
                                                Text(row.method).font(.caption).foregroundStyle(.secondary)
                                            }
                                            Spacer()
                                            Text(row.detail).monospacedDigit().fontWeight(.semibold)
                                        }
                                    }
                                }
                            }
                            .frame(height:CGFloat(min(3,liveRows.count))*39)
                        }
                        .padding(9).background(RoundedRectangle(cornerRadius:9).fill(Color.accentColor.opacity(0.1)))
                    }

                    if let sample = store.lastHermes {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("历史 · Hermes 最近一次调用").font(.caption.weight(.semibold))
                                Spacer()
                                Text(Date(timeIntervalSince1970: sample.end), style: .time)
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            HStack(alignment: .firstTextBaseline) {
                                Text(sample.model).lineLimit(1).truncationMode(.middle).font(.body.weight(.medium))
                                Spacer(minLength: 5)
                                Text("\(MeterLine.rate(sample.tps)) t/s")
                                    .font(.body.weight(.semibold)).monospacedDigit()
                            }
                            Text("输出 \(sample.tokens) token · 耗时 \(String(format: "%.1f", sample.duration)) 秒 · 含首字等待")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 9).fill(Color.accentColor.opacity(0.09)))
                        .help("显示最近 24 小时内最后一笔调用，与下方统计时段分开。一次对话可能包含多笔调用。")
                    }

                    if stats.isEmpty {
                        Text(store.scanning ? "正在读取统计…" : "所选时段暂无调用，试试 1H 或 24H。")
                            .foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 60)
                    }

                    modelList(stats)

                    if showCodexCard && !codexActive {
                        ThreadPanel(total:store.codexTotal, rows:threads)
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
            }
            .frame(height: min(listHeight, maxListHeight))

            Divider()
            HStack {
                Toggle("最多两行", isOn: $store.compactPair)
                Spacer()
                Toggle("显示模型名", isOn: $store.showModelInBar)
                Spacer()
                Toggle("登录时启动", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in
                        do { on ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister() }
                        catch { launchAtLogin = SMAppService.mainApp.status == .enabled }
                    }
            }
            .toggleStyle(.checkbox).font(.caption)
            HStack {
                Text(footer).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("退出") { NSApp.terminate(nil) }.controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 400)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { panelHeight = $0 }
        // The menu window doesn't follow content that shrinks (folding a section left an
        // empty band), so size it ourselves.
        .background(WindowFitter(height: panelHeight))
    }

    private func modelList(_ stats: [ModelStats]) -> some View {
        let grouped = Dictionary(grouping: stats, by: \.source)
        let orderedSources = grouped.keys.sorted { a, b in
            let ta = grouped[a]?.map(\.lastSeen).max() ?? 0
            let tb = grouped[b]?.map(\.lastSeen).max() ?? 0
            if ta != tb { return ta > tb }
            return (Source.allCases.firstIndex(of: a) ?? 0) < (Source.allCases.firstIndex(of: b) ?? 0)
        }
        return VStack(alignment: .leading, spacing: 10) {
            ForEach(orderedSources, id: \.self) { source in
                if let rows = grouped[source], !rows.isEmpty {
                    let folded = store.collapsed.contains(source)
                    SectionHeader(source: source, rows: rows, folded: folded) {
                        // No animation: the menu window resizes in one step and can't track it.
                        store.toggleCollapsed(source)
                    }
                    if !folded { ForEach(rows) { ModelRow(stats: $0) } }
                }
            }
        }
    }

    private var footer: String {
        var s = store.pinned == nil
            ? (store.compactPair ? "Codex / Antigravity 最多回看 10 秒。横线表示尚未计入。" : "常驻一行，优先显示正在生成的本地模型。")
            : "已设优先模型。Codex / Antigravity 最多回看 10 秒。横线表示尚未计入。"
        if store.importingHistory { s = "正在导入最近 30 天的统计…" }
        else if store.scanning { s = "正在读取统计…" }
        return s
    }
}

/// Resizes the hosting window so its content area is exactly `height` tall, keeping the
/// top edge fixed (the menu bar panel hangs from the top).
struct WindowFitter: NSViewRepresentable {
    let height: CGFloat

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let height = height
        DispatchQueue.main.async {
            guard height > 0, let window = view.window else { return }
            let frame = window.frame
            let delta = height - window.contentRect(forFrameRect: frame).height
            guard abs(delta) > 0.5 else { return }
            window.setFrame(NSRect(x: frame.minX, y: frame.minY - delta,
                                   width: frame.width, height: frame.height + delta), display: true)
        }
    }
}

/// Provider header; click to fold or unfold its models. Folded, it summarizes them in one line.
struct SectionHeader: View {
    let source: Source
    let rows: [ModelStats]
    let folded: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 5) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .rotationEffect(.degrees(folded ? 0 : 90))
                    .frame(width: 8)
                Text(source.label.uppercased())
                Spacer()
                if folded, let top = rows.max(by: { $0.recent < $1.recent }) {
                    Text("\(rows.count) 个模型 · \(top.name) \(Int(top.recent.rounded())) t/s")
                        .monospacedDigit().lineLimit(1)
                }
            }
            .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.top, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(folded ? "展开 \(source.label)" : "收起 \(source.label)")
    }
}

struct ModelRow: View {
    @Environment(Store.self) private var store
    let stats: ModelStats

    var body: some View {
        let pinned = store.pinned == stats.key
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(stats.name).font(.system(.body, weight: .medium)).lineLimit(1)
                    if pinned { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.tint) }
                }
                Text("中位 \(fmt(stats.median)) · P90 \(fmt(stats.p90)) · \(stats.count) 次")
                    .font(.caption2).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                Text((stats.requested.map { "请求 \($0) · " } ?? "") + "输出 \(stats.tokens) token · \(ago(stats.lastSeen))")
                    .font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
            }
            Spacer(minLength: 4)
            Sparkline(points: stats.points).frame(width: 80, height: 28)
            VStack(alignment: .trailing, spacing: 0) {
                Text(fmt(stats.recent)).font(.title3.weight(.semibold)).monospacedDigit()
                Text("t/s").font(.caption2).foregroundStyle(.secondary)
                if let change = stats.change { ChangeBadge(change: change) }
            }
            .frame(width: 56, alignment: .trailing)
        }
        .padding(.vertical, 6).padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(pinned ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.04)))
        .contentShape(Rectangle())
        .onTapGesture { store.pinned = pinned ? nil : stats.key }
        .help(stats.source == .hermes
              ? "右边显示最近一次调用的输出速度，含请求等待。短回复波动较大。点击可设为优先或取消。"
              : "右边显示最近五次有效回复的中位速度。百分比与近七天的中位数比较。点击可设为优先或取消。")
    }

    private func fmt(_ v: Double) -> String { v >= 100 ? String(Int(v.rounded())) : String(format: "%.1f", v) }
    private func ago(_ t: Double) -> String {
        let d = Date().timeIntervalSince1970 - t
        if d < 60 { return "刚刚" }
        if d < 3600 { return "\(Int(d / 60)) 分钟前" }
        if d < 86400 { return "\(Int(d / 3600)) 小时前" }
        return "\(Int(d / 86400)) 天前"
    }
}

/// Recent speed versus the model's usual: "↓18%" in orange/red when slower, green when faster.
struct ChangeBadge: View {
    let change: Double

    var body: some View {
        let pct = Int((change * 100).rounded())
        Text(abs(pct) < 5 ? "usual" : "\(pct < 0 ? "↓" : "↑")\(abs(pct))%")
            .font(.caption2.weight(.medium)).monospacedDigit()
            .foregroundStyle(color)
    }

    private var color: Color {
        switch change {
        case ..<(-0.25): return .red
        case ..<(-0.10): return .orange
        case 0.10...: return .green
        default: return .secondary
        }
    }
}

struct Sparkline: View {
    let points: [Double]

    var body: some View {
        Chart(Array(points.enumerated()), id: \.offset) { i, v in
            LineMark(x: .value("i", i), y: .value("tps", v))
                .interpolationMethod(.monotone)
                .lineStyle(StrokeStyle(lineWidth: 1.5))
        }
        .chartXAxis(.hidden).chartYAxis(.hidden)
        .chartYScale(domain: 0...max(points.max() ?? 1, 1))
    }
}
