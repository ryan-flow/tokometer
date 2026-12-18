import Foundation
import Darwin

// 只核对当前用户的 llama-server 父子进程。子进程接到推理请求时才允许读计数，避免空闲轮询唤醒模型。
struct BackendProcess {
    let executable: String
    let port: Int
    private var cached: pid_t = 0
    private var retryAt = 0.0
    init(executable: String, port: Int) { self.executable=executable;self.port=port }
    func isServer(_ pid:pid_t) -> Bool {
        guard pid>0 else {return false}
        var path=[CChar](repeating:0,count:4096)
        let n=path.withUnsafeMutableBytes {proc_pidpath(pid,$0.baseAddress,UInt32($0.count))}
        guard n>0,String(cString:path)==executable else {return false}
        var info=proc_bsdinfo()
        let size=Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid,PROC_PIDTBSDINFO,0,&info,size)==size && info.pbi_uid==getuid()
    }
    private func ports(_ pid:pid_t, state: Int32, match: Int? = nil) -> Set<Int> {
        var list=[proc_fdinfo](repeating:proc_fdinfo(),count:512)
        let n=list.withUnsafeMutableBytes {proc_pidinfo(pid,PROC_PIDLISTFDS,0,$0.baseAddress,Int32($0.count))}
        var result=Set<Int>()
        guard n>0 else{return result}
        for fd in list.prefix(Int(n)/MemoryLayout<proc_fdinfo>.stride) where fd.proc_fdtype==PROX_FDTYPE_SOCKET {
            var socket=socket_fdinfo()
            let size=Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid,fd.proc_fd,PROC_PIDFDSOCKETINFO,&socket,size)==size,
                  socket.psi.soi_kind==SOCKINFO_TCP, socket.psi.soi_family==AF_INET else {continue}
            let tcp=socket.psi.soi_proto.pri_tcp
            guard tcp.tcpsi_state==state, tcp.tcpsi_ini.insi_laddr.ina_46.i46a_addr4.s_addr==inet_addr("127.0.0.1") else {continue}
            let p=Int(UInt16(bigEndian:UInt16(truncatingIfNeeded:tcp.tcpsi_ini.insi_lport)))
            if let match,match != p {continue}
            result.insert(p)
        }
        return result
    }
    mutating func find(_ now:Double)->pid_t? {
        if isServer(cached) {return cached}
        guard now>=retryAt else{return nil}
        retryAt=now+4
        var ids=[pid_t](repeating:0,count:4096)
        let count=ids.withUnsafeMutableBytes {proc_listpids(UInt32(PROC_UID_ONLY),getuid(),$0.baseAddress,Int32($0.count))}
        guard count>0 else{return nil}
        for pid in ids.prefix(Int(count)/MemoryLayout<pid_t>.stride) where isServer(pid) {
            if ports(pid,state:TCPS_LISTEN,match:port).contains(port) {cached=pid;return pid}
        }
        return nil
    }
    func active(_ pid:pid_t)->Set<Int> {
        var ids=[pid_t](repeating:0,count:48)
        let count=ids.withUnsafeMutableBytes {proc_listchildpids(pid,$0.baseAddress,Int32($0.count))}
        var result=Set<Int>()
        if count>0 {
            for child in ids.prefix(Int(count)) where isServer(child) {
                let held=ports(child,state:TCPS_ESTABLISHED)
                if !held.isEmpty {result.formUnion(held.intersection(ports(child,state:TCPS_LISTEN)))}
            }
        }
        return result
    }
}
