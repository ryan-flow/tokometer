import SwiftUI

struct ThreadPanel: View {
    let total: CodexTotal?
    let rows: [CodexThreadRow]

    private func heading(_ label: String) -> some View {
        Text(label).font(.caption).foregroundStyle(.secondary)
            .frame(width: 66, alignment: .trailing)
    }

    private func line(_ row: CodexThreadRow) -> some View {
        HStack(spacing: 7) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: row.title).font(.system(size: 12, weight: .medium))
                    .lineLimit(1).truncationMode(.middle).help(row.title)
                HStack(spacing: 4) {
                    Circle().fill(row.running ? Color.green : Color.secondary.opacity(0.55))
                        .frame(width: 6, height: 6)
                    Text((row.child ? "子 Agent · " : "") + row.status)
                    if let end = row.updated {
                        Text(Date(timeIntervalSince1970:end),format:.dateTime.hour().minute().second())
                            .monospacedDigit()
                    }
                }
                .lineLimit(1).font(.caption2).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(row.latest == nil && row.running ? "待测速" : MeterLine.rate(row.latest))
                .monospacedDigit().frame(width:66, alignment:.trailing)
            Text(MeterLine.rate(row.contribution)).fontWeight(.semibold)
                .monospacedDigit().frame(width:66, alignment:.trailing)
        }.frame(height: 39)
    }

    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            HStack(spacing: 6) {
                Text("Codex").font(.headline)
                Text("\(rows.filter(\.running).count) 个任务进行中").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text("\(MeterLine.rate(total?.tps)) t/s").font(.headline).monospacedDigit()
            }
            if let total {
                HStack(spacing: 4) {
                    Text("最近合计")
                    Text(Date(timeIntervalSince1970:total.end),format:.dateTime.hour().minute().second())
                    Text("· \(total.tokenText) token · \(String(format:"%.1f",total.duration)) 秒")
                }.font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            if !rows.isEmpty {
                Divider()
                HStack(spacing:7) {
                    Text("对话 · t/s").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    heading("最近一段")
                    heading("计入合计")
                }
                ScrollView {
                    VStack(spacing:0) {
                        ForEach(rows) { row in line(row) }
                    }
                }
                .frame(height: CGFloat(min(4,rows.count))*39)
                .scrollDisabled(rows.count<=4)
            }
            Text("最近一段含首字等待，至少 200 token。合计按重叠时长折算。")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius:10).fill(Color.accentColor.opacity(0.09)))
    }
}
