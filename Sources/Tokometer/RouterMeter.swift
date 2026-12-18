import Foundation

struct RouterCounts {
    struct Slot: Decodable {
        struct Token: Decodable { let n_decoded:Int }
        let id:Int
        let id_task:Int?
        let is_processing:Bool
        let next_token:[Token]?
    }
    private struct History {
        let task:Int
        var points:[(Double,Int)]
    }
    private var counts:[String:History]=[:]
    mutating func update(model:String, slots:[Slot], at t:Double) -> [LiveRow] {
        var out:[LiveRow]=[]
        for slot in slots {
            let k=model+"#"+String(slot.id)
            guard slot.is_processing,let task=slot.id_task,let n=slot.next_token?.first?.n_decoded,n>0 else {
                counts[k]=nil
                continue
            }
            var points=counts[k]?.task==task ? counts[k]!.points : []
            if let last=points.last, n<last.1 || t<=last.0 || t-last.0>2 {points=[]}
            if points.last?.1 != n {points.append((t,n))}
            while points.count>2 && t-points[0].0>2.5 {points.removeFirst()}
            counts[k]=History(task:task,points:points)
            guard let first=points.first,let last=points.last,t-last.0<1.6 else{continue}
            let elapsed=last.0-first.0
            let speed=elapsed>0.30 && last.1>first.1 ? Double(last.1-first.1)/elapsed:nil
            out.append(LiveRow(id:"local:"+k,source:.local,model:model,rate:speed,method:"18082 · 服务端已生成 \(n) token"))
        }
        return out
    }
}

// 不代理模型请求，不跟随重定向。仅在用户的本机推理进程正在服务时短暂读取数值。
private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession,task: URLSessionTask,willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,completionHandler: @escaping (URLRequest?)->Void) {
        completionHandler(nil)
    }
}

private struct RouterClient {
    struct Catalog: Decodable {
        struct Model: Decodable {
            struct Status:Decodable {let value:String;let args:[String]}
            let id:String
            let status:Status
            var port:Int? {
                let a=status.args
                guard let i=a.firstIndex(of:"--port"),i+1<a.count else{return nil}
                return Int(a[i+1])
            }
        }
        let data:[Model]
    }
    let session:URLSession
    let port:Int
    let keyURL:URL
    init(port:Int,key:URL) {
        let config=URLSessionConfiguration.ephemeral
        config.urlCache=nil
        config.httpCookieStorage=nil
        config.urlCredentialStorage=nil
        config.connectionProxyDictionary=["HTTPEnable":0,"HTTPSEnable":0,"SOCKSEnable":0,"ProxyAutoConfigEnable":0,"ProxyAutoDiscoveryEnable":0]
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest=0.65
        config.timeoutIntervalForResource=1.0
        self.session=URLSession(configuration:config,delegate:NoRedirect(),delegateQueue:nil)
        self.port=port
        self.keyURL=key
    }
    func get<T:Decodable>(_ type:T.Type,model:String?=nil) async -> T? {
        var parts=URLComponents()
        parts.scheme="http"
        parts.host="127.0.0.1"
        parts.port=port
        parts.path=model == nil ? "/models" : "/slots"
        if let model {parts.queryItems=[.init(name:"model",value:model),.init(name:"autoload",value:"false")]}
        guard let url=parts.url,let token=try? String(contentsOf:keyURL,encoding:.utf8).trimmingCharacters(in:.whitespacesAndNewlines),
              !token.isEmpty,!token.contains("\n"),!token.contains("\r") else{return nil}
        var req=URLRequest(url:url)
        req.setValue("Bearer "+token,forHTTPHeaderField:"Authorization")
        guard let (data,res)=try? await session.data(for:req),let http=res as? HTTPURLResponse,http.statusCode==200,
              data.count<1_048_576 else{return nil}
        return try? JSONDecoder().decode(type,from:data)
    }
}

private actor RouterBackend {
    private var worker:BackendProcess
    private let http:RouterClient
    private var mapping:[Int:String]=[:]
    private var counter=RouterCounts()
    private var lastMap=0.0
    init(executable:String,port:Int,key:URL){
        worker=BackendProcess(executable:executable,port:port)
        http=RouterClient(port:port,key:key)
    }
    deinit {http.session.invalidateAndCancel()}
    func current() async -> [LiveRow] {
        let now=ProcessInfo.processInfo.systemUptime
        guard let pid=worker.find(now) else {return []}
        let active=worker.active(pid)
        if active.isEmpty {
            counter=RouterCounts()
            mapping.removeAll(keepingCapacity:true)
            lastMap=0
            return []
        }
        if active.contains(where:{mapping[$0]==nil}) && now-lastMap>0.5 {
            lastMap=now
            guard let cat=await http.get(RouterClient.Catalog.self) else{return []}
            mapping.removeAll(keepingCapacity:true)
            for entry in cat.data where entry.status.value=="loaded" {
                if let port=entry.port,active.contains(port) {mapping[port]=entry.id}
            }
        }
        var out:[LiveRow]=[]
        for port in active.sorted() {
            guard let name=mapping[port] else {continue}
            let start=ProcessInfo.processInfo.systemUptime
            guard let slots=await http.get([RouterCounts.Slot].self,model:name) else{mapping[port]=nil;continue}
            let finish=ProcessInfo.processInfo.systemUptime
            out+=counter.update(model:name,slots:slots,at:(start+finish)*0.5)
        }
        return out
    }
}

final class RouterMeter: @unchecked Sendable {
    private let backend: RouterBackend
    private let lock=NSLock()
    private var pending=false
    private var updated=0.0
    private var last:[LiveRow]=[]
    init(home:URL,port:Int=18082,key:URL?=nil){
        backend=RouterBackend(executable:home.appendingPathComponent("Work/Windows工具/llama.cpp-b13263/llama-b13263/llama-server").path,
            port:port,key:key ?? home.appendingPathComponent("Library/Application Support/RyanLocalAI/api.key"))
    }
    private func finish(_ rows:[LiveRow]) -> Bool {
        lock.lock()
        defer{lock.unlock()}
        pending=false
        updated=Date().timeIntervalSince1970
        let changed = rows != last
        last=rows
        return changed
    }
    func sample(onChange: (@Sendable ([LiveRow]) -> Void)?=nil) -> [LiveRow] {
        lock.lock()
        defer{lock.unlock()}
        if !pending {
            pending=true
            Task.detached(priority:.utility){[weak self,backend] in
                let rows=await backend.current()
                if self?.finish(rows) == true { onChange?(rows) }
            }
        }
        let age=Date().timeIntervalSince1970-updated
        return age>=0 && age<1.4 ? last:[]
    }
}
