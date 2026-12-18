import AppKit
import Foundation

// Codex 在工具调用和等待期间保持可见。切换模型、待机或三位数时均使用同一宽度。
struct MeterLine: Equatable {
    let name: String
    let value: String

    var text: String { name + " " + value }

    static func label(_ sample: Sample) -> String {
        let name = sample.model.lowercased()
        if name.contains("qwen4") { return name.contains("huihui") ? "Q4-H" : "Qwen4" }
        if name.contains("qwen3.5") { return "Q3.5" }
        if name.contains("qwen") { return "Qwen" }
        if name.contains("gemma") { return "Gemma" }
        if name.contains("deepseek") { return name.contains("r1") ? "DS R1" : "DS V4" }
        if name == "gemini 4" { return "Gemini 4" }
        if name == "antigravity" { return "Gemini" }
        if name.contains("astra") { return "Astra" }
        if name.contains("neon") { return "Neon" }
        if name.contains("hydrogen") { return "Hydro" }
        if name.contains("carbon") { return "Carbon" }
        if name.contains("gemini") { return "Gemini" }
        if name.contains("opus") { return "Opus" }
        if name.contains("sonnet") { return "Sonnet" }
        if name.contains("gpt-") { return "GPT" + name.dropFirst(4).prefix(3) }
        return String(sample.model.prefix(6))
    }

    static func rate(_ speed: Double?) -> String {
        guard let v = speed, v > 0, v.isFinite else { return "—" }
        if v < 0.1 { return "<0.1" }
        if v >= 1000 { return String(format: "%.1fk", v / 1000) }
        return v >= 99.95 ? String(Int(v.rounded())) : String(format: "%.1f", v)
    }
}

struct ActiveLabel {
    let rows: [LiveRow]
    let showName: Bool
    static let size = NSSize(width: 75, height: 22)
    var title: String {
        rows.isEmpty ? "Tokometer" : rows.map { row in
            if row.isSettled {
                let base = row.source.label
                let model = row.model == base ? "" : " · \(row.label)"
                return "\(base) 全部对话\(model) · \(row.detail)"
            }
            return "\(row.source.label) \(row.model) \(row.detail)"
        }.joined(separator:" · ")
    }
    @MainActor func render() -> NSImage {
        let image = NSImage(size: Self.size, flipped: false) { _ in
            func draw(_ s: String, x: CGFloat, y: CGFloat, width: CGFloat, alignRight: Bool,
                      size: CGFloat, weight: NSFont.Weight, digits: Bool = false) {
                let str = s as NSString
                let font = digits ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
                    : NSFont.systemFont(ofSize: size, weight: weight)
                let attrs: [NSAttributedString.Key:Any] = [.font:font, .foregroundColor:NSColor.black]
                let actual = str.size(withAttributes: attrs).width
                let scale = min(1.0, width / max(1, actual))
                guard let ctx = NSGraphicsContext.current?.cgContext else { return }
                ctx.saveGState()
                ctx.translateBy(x: x + (alignRight ? width - actual * scale : 0), y: y)
                ctx.scaleBy(x: scale, y: 1)
                str.draw(at: .zero, withAttributes: attrs)
                ctx.restoreGState()
            }
            for (i,row) in rows.prefix(2).enumerated() {
                let single=rows.count==1
                let y:CGFloat=single ? 3 : (i==0 ? 10.5 : -0.5)
                let label=showName ? row.label : String(row.source.label.prefix(2))
                // 一行时利用整条菜单栏高度。保留数值与单位间的空隙，避免长模型名挤掉数字。
                if single {
                    let needsRoom = label.count>5 || label.lowercased().hasPrefix("qwen")
                    let cut: CGFloat = label.count>=7 ? 37 : (needsRoom ? 35 : 30)
                    let labelSize: CGFloat = label.count>=7 ? 11.5 : (needsRoom ? 12.5 : 13.5)
                    draw(label,x:0,y:y,width:cut,alignRight:false,size:labelSize,weight:.medium)
                    if row.rate != nil || row.isSettled {
                        draw(row.value,x:cut+2,y:y,width:60-cut-2,alignRight:true,size:13.5,weight:.medium,digits:true)
                        draw("t/s",x:61.5,y:y+0.5,width:13.5,alignRight:false,size:11,weight:.medium)
                    } else {
                        draw("输出中",x:cut+2,y:y,width:73-cut,alignRight:true,size:12.5,weight:.medium)
                    }
                } else {
                    draw(label,x:0,y:y,width:31,alignRight:false,size:10,weight:.medium)
                    if row.rate != nil || row.isSettled {
                        draw(row.value,x:32,y:y,width:29,alignRight:true,size:10,weight:.semibold,digits:true)
                        draw("t/s",x:62,y:y+0.5,width:13,alignRight:false,size:9,weight:.medium)
                    } else {
                        draw("输出中",x:34,y:y,width:39,alignRight:true,size:10,weight:.medium)
                    }
                }
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = title
        return image
    }
}
