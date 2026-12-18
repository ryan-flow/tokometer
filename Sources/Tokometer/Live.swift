import Foundation
import SQLite3

// 区分已结算的 Codex 均速与正在生成的服务端计数。
struct LiveRow: Equatable, Identifiable, Sendable {
    let id: String
    let source: Source
    let model: String
    let rate: Double?
    let method: String
    var key: String { ModelKey.make(source, model, nil) }
    var label: String { MeterLine.label(Sample(source:source, model:model,end:0,duration:1,tokens:0)) }
    var isSettled: Bool { id == "codex-average" || id == "antigravity-average" }
    var value: String {
        if isSettled { return rate.map { MeterLine.rate($0) } ?? "—" }
        return rate.map { ([.antigravity,.local].contains(source) ? "" : "≈") + MeterLine.rate($0) } ?? "···"
    }
    var detail: String {
        if isSettled { return rate.map { MeterLine.rate($0) + " t/s" } ?? "暂无有效样本" }
        guard rate != nil else {return "正在输出"}
        return value + (source == .codex ? " 段/s" : " t/s")
    }
}

// 每轮查询有时间上限。SQL 只返回分段时间、标识及模型，不取会话正文。
private func query(_ url: URL, _ sql: String, _ floor: Int64, body: (OpaquePointer)->Void) {
    var db: OpaquePointer?
    guard sqlite3_open_v2(url.path,&db,SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX,nil)==SQLITE_OK else {
        if let db { sqlite3_close(db) }
        return
    }
    defer { sqlite3_close(db) }
    _ = sqlite3_busy_timeout(db,12)
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db,sql,-1,&stmt,nil)==SQLITE_OK,let stmt else { return }
    defer { sqlite3_finalize(stmt) }
    if sqlite3_bind_parameter_count(stmt)>0 { sqlite3_bind_int64(stmt,1,floor) }
    while sqlite3_step(stmt)==SQLITE_ROW { body(stmt) }
}
private func field(_ s: OpaquePointer,_ i: Int32) -> String {
    sqlite3_column_text(s,i).map { String(cString:$0) } ?? ""
}

struct LiveSnapshot: Equatable, Sendable {
    var rows: [LiveRow] = []
    // 文字增量可能成批落盘或短暂停止，既不代表 token 数，也不决定常驻项的可见性。
    func menuRows(codex:CodexTotal?,agy:CodexTotal?=nil,pin:String?,two:Bool,
                  now:Double=Date().timeIntervalSince1970) -> [LiveRow] {
        let staleWindow:Double=30*60
        let codexAnchor=LiveRow(id:"codex-average",source:.codex,model:codex?.label ?? "Codex",
                                rate:codex?.tps,method:"Codex 全部对话合计")
        let pinParsed=pin.flatMap(ModelKey.split)
        let pinSource=pinParsed?.source
        let codexPinned=pinSource == .codex
        let agyPinned=pinSource == .antigravity
        let codexFresh=codex.map { now-$0.end<=staleWindow } ?? false
        let agyFresh=agy.map { now-$0.end<=staleWindow } ?? false

        let agyRow=agy.map {
            LiveRow(id:"antigravity-average",source:.antigravity,model:$0.label,
                    rate:$0.tps,method:"Antigravity 全部对话合计")
        }

        let anchors:[LiveRow]
        if let agyRow, let agy {
            if let codex {
                let showCodex=codexPinned || codexFresh || (!agyFresh && !agyPinned && codex.end>=agy.end)
                let showAgy=agyPinned || agyFresh || (!codexFresh && !codexPinned && agy.end>codex.end)
                var list:[LiveRow]=[]
                if showCodex { list.append(codexAnchor) }
                if showAgy { list.append(agyRow) }
                if list.isEmpty { list=[agy.end>codex.end ? agyRow : codexAnchor] }
                list.sort { a, b in
                    if a.source == pinSource { return true }
                    if b.source == pinSource { return false }
                    let ta=a.source == .antigravity ? agy.end : codex.end
                    let tb=b.source == .antigravity ? agy.end : codex.end
                    return ta>tb
                }
                anchors=list
            } else {
                anchors=[agyRow]
            }
        } else {
            anchors=[codexAnchor]
        }

        let others=LiveSnapshot(rows:rows.filter { $0.source != .codex }).showing(pin:pin,two:two)
        // 两个模型同时解码时优先保证两行原生计数均可见。
        if others.count>=2 {return others}
        if let other=others.first {
            if !two {return [other]}
            if let primary=anchors.first(where: { $0.source != other.source && ($0.source == .codex ? codex != nil : true) }) {
                return [primary,other]
            }
            return [other]
        }
        return two ? anchors : [anchors[0]]
    }

    func showing(pin: String?,two: Bool) -> [LiveRow] {
        var r = rows
        if let pin,let key = ModelKey.split(pin),
           let i = r.firstIndex(where: { $0.model == key.model && ($0.source == key.source || (key.source == .hermes && $0.source == .local)) }) {
            r.insert(r.remove(at:i),at:0)
        }
        return Array(r.prefix(two ? 2:1))
    }
}

final class LiveReader: @unchecked Sendable {
    let home: URL
    let codex: URL
    let hermes: URL
    private let router:RouterMeter?
    var agyDirs: [URL]
    private var nextRefresh = 0.0
    private var paths: [URL] = []
    private var agySeries: [String:[(Double,Int)]] = [:]
    private var oldOrder: [String] = []
    private var lastCodexStamp: Double = -1
    private var codexRows: [(Double,LiveRow)] = []
    private var names: [String:(String,Double)] = [:]
    init(home: URL = FileManager.default.homeDirectoryForCurrentUser, agy: [URL]? = nil) {
        self.home=home
        router = home == FileManager.default.homeDirectoryForCurrentUser ? RouterMeter(home:home):nil
        let root=home.appendingPathComponent(".codex")
        codex=root.appendingPathComponent("logs_2.sqlite")
        hermes=home.appendingPathComponent("Library/Caches/io.github.dzeveckij.tokometer/live")
        agyDirs=agy ?? Scanner(ephemeral:true).antigravityConversationDirs()
    }
    private func readCodex(_ now:Double) -> [LiveRow] {
        let stamp=max(fastStat(codex.path)?.mtime ?? 0,fastStat(codex.path+"-wal")?.mtime ?? 0)
        if stamp == lastCodexStamp {
            return codexRows.filter { now-$0.0 < 1.4 && now >= $0.0-0.1 }.map { $0.1 }
        }
        lastCodexStamp=stamp
        codexRows.removeAll(keepingCapacity:true)
        guard stamp>0 else { return [] }
        let sql="""
        SELECT ts+ts_nanos*1e-9,process_uuid,
          CASE WHEN target='codex_app_server::outgoing_message' THEN 0
               WHEN instr(feedback_log_body,'handle_output_item_done:')>0 THEN 2 ELSE 1 END,
          CASE WHEN target='codex_core::stream_events_utils' AND instr(feedback_log_body,' model=')>0
            THEN substr(feedback_log_body,instr(feedback_log_body,' model=')+7,96) END,thread_id
        FROM logs WHERE ts>=? AND (
          (target='codex_app_server::outgoing_message' AND feedback_log_body LIKE 'app-server event: item/agentMessage/delta%')
          OR (target='codex_core::stream_events_utils' AND instr(feedback_log_body,'Output item item_type="message"')>0))
          ORDER BY ts,ts_nanos,id LIMIT 4096
        """
        var points: [String:[Double]] = [:]
        var opened: [String:Set<String>] = [:]
        names=names.filter { now-$0.value.1<180 }
        query(codex,sql,Int64(now)-6) { s in
            let ts=sqlite3_column_double(s,0), pid=field(s,1), kind=sqlite3_column_int(s,2), thread=field(s,4)
            guard ts<=now+0.1 else { return }
            if kind==1 {
                opened[pid,default:[]].insert(thread)
                let name=String(field(s,3).prefix { $0.isLetter || $0.isNumber || "-._:/".contains($0) })
                names[pid]=(name.isEmpty ? "Codex":name,ts)
                points[pid]=[]
            } else if kind==2 {
                opened[pid]?.remove(thread)
                points[pid]=[]
                names[pid]=nil
            } else {
                if let last=points[pid]?.last,ts-last>1.4 { points[pid]=[] }
                points[pid,default:[]].append(ts)
            }
        }
        for pid in points.keys.sorted() {
            guard let p=points[pid],let last=p.last,now-last<1.4 else { continue }
            let window=p.filter { last-$0<=2.5 }
            let dt=last-window[0]
            // 桌面端通知没有 token 长度。以可见增量的到达频率估算，不写入正式用量。
            let ambiguous=(opened[pid]?.count ?? 0)>1
            let rate:Double? = dt>=0.38 && window.count>=4 && !ambiguous ? Double(window.count-1)/dt:nil
            let name=ambiguous ? "Codex" : (names[pid]?.0 ?? "Codex")
            codexRows.append((last,LiveRow(id:"c"+pid,source:.codex,model:name,rate:rate,method:"文字分段通知频率")))
        }
        return codexRows.map { $0.1 }
    }
    private struct Pulse: Decodable { let model:String; let time:Double; let rate:Double? }
    private func readHermes(_ now:Double) -> [LiveRow] {
        let files=(try? FileManager.default.contentsOfDirectory(atPath:hermes.path)) ?? []
        return files.sorted().compactMap { name -> LiveRow? in
            guard name.hasSuffix(".json"),name.count<80 else { return nil }
            let url=hermes.appendingPathComponent(name)
            guard let info=fastStat(url.path),info.size<1024,now-info.mtime<2.5,
                  let data=try? Data(contentsOf:url), let p=try? JSONDecoder().decode(Pulse.self,from:data),
                  p.time <= now+0.2,now-p.time<1.6,!p.model.isEmpty,p.model.count<=128 else { return nil }
            let r=p.rate.flatMap { $0.isFinite && $0>0 ? $0:nil }
            return LiveRow(id:"h"+name,source:.hermes,model:p.model,rate:r,method:r==nil ? "等待可用计数" : "按可见文本本机分词")
        }
    }
    private func readAgy(_ now:Double) -> [LiveRow] {
        // 只使用未完成记录里的递增 token 数。只有终值的客户端仍留在历史页。
        if now>=nextRefresh {
            nextRefresh=now+1
            paths=agyDirs.flatMap { (try? FileManager.default.contentsOfDirectory(at:$0,includingPropertiesForKeys:nil)) ?? [] }.filter{$0.pathExtension=="db" || $0.lastPathComponent.hasSuffix(".db-wal")}.compactMap {
                guard let st=fastStat($0.path),now-st.mtime<4 else {return nil}
                return $0.pathExtension=="db" ? $0:URL(fileURLWithPath:String($0.path.dropLast(4)))
            }
            paths=Array(Set(paths)).sorted { $0.path<$1.path }
        }
        var rows:[LiveRow]=[]
        agySeries=agySeries.filter { now-($0.value.last?.0 ?? 0)<2.5 }
        for path in paths.prefix(24) {
            query(path,"SELECT idx,metadata FROM steps WHERE step_type=15 ORDER BY idx DESC LIMIT 1",0) { s in
                guard let bytes=sqlite3_column_blob(s,1) else {return}
                let v=PBView(base:bytes.assumingMemoryBound(to:UInt8.self),count:Int(sqlite3_column_bytes(s,1)))
                let key=path.path+"#"+String(sqlite3_column_int64(s,0))
                var tokens=0,done=false,model="Antigravity"
                v.forEachField { f,w,_,d in
                    guard w==2 else {return}
                    if f==7 {done=true}
                    if f==9 {d.forEachField { k,t,n,_ in if k==3 && t==0 {tokens=Int(clamping:n)} }}
                    if f==24 {d.forEachField { k,t,_,x in if k==8 && t==2 && x.count<140 {model=x.utf8String() ?? model} }}
                }
                guard !done,tokens>0 else {agySeries[key]=nil;return}
                var p=(agySeries[key] ?? []).filter{now-$0.0<3}
                if let last=p.last, tokens<last.1 {p=[]}
                if p.last?.1 != tokens {p.append((now,tokens))}
                agySeries[key]=p
                guard p.count>=2,let first=p.first,let last=p.last,now-last.0<1.6,last.0-first.0>0.15 else {return}
                rows.append(LiveRow(id:"a"+key,source:.antigravity,model:model,rate:Double(last.1-first.1)/(last.0-first.0),method:"当前输出计数差值"))
            }
        }
        return rows
    }
    // 同一模型的 Hermes 文本脉冲用作回退。优先采用服务端原生计数，保留其他并发模型。
    static func merged(local:[LiveRow],hermes:[LiveRow]) -> [LiveRow] {
        func canonical(_ s:String)->String {
            String(s.lowercased().split(whereSeparator:{$0=="/" || $0==":"}).last ?? "")
        }
        let ids=Set(local.map{canonical($0.model)})
        return local+hermes.filter{!ids.contains(canonical($0.model))}
    }
    func read(now:Double=Date().timeIntervalSince1970, localRows:[LiveRow]?=nil,
              onRouterChange: (@Sendable ([LiveRow]) -> Void)?=nil) -> LiveSnapshot {
        let local=localRows ?? router?.sample(onChange: onRouterChange) ?? []
        var rows=readCodex(now)+Self.merged(local:local,hermes:readHermes(now))+readAgy(now)
        rows.sort { (oldOrder.firstIndex(of:$0.id) ?? Int.max)<(oldOrder.firstIndex(of:$1.id) ?? Int.max) }
        oldOrder=rows.map(\.id)
        return LiveSnapshot(rows:rows)
    }
}
