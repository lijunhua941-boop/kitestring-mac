import Darwin
import Foundation

/// Dev-server preview (helper 0.17.0): the TCP ports a session's own processes listen on, and a
/// gate command that carries one connection to one of them over the phone's SSH link.
///
/// The phone's key stays `restrict` (no `ssh -L`): `vibe-host port-proxy <session> <port>` is a
/// forced-command subcommand like `attach-id`, allowed only for a port that this session's
/// processes listen on right now, and only to this Mac's loopback. Nothing is exposed on the
/// tailnet and nothing goes through any server of ours.
enum SessionPorts {
    struct Listener: Equatable {
        let port: Int
        let process: String
        /// The loopback address to connect to: 127.0.0.1 unless the server listens on IPv6 only.
        let ipv6: Bool
        /// The process that listens.
        var pid: Int32 = 0
    }

    /// The session's processes: the pane's descendant tree plus every process tagged with its
    /// VIBETERM_SESSION_ID (a dev server started with `nohup … &` or by the agent's own tools).
    static func processes(sessionID: String, panePid: Int32) -> [Int32] {
        var all = Set(Reaper.descendants(of: panePid))
        for pid in Reaper.tagged(sessionID) { all.insert(pid) }
        return Array(all)
    }

    /// Listening TCP sockets on loopback or a wildcard address, one per port, sorted by port.
    static func listening(pids: [Int32]) -> [Listener] {
        var byPort: [Int: Listener] = [:]
        for pid in pids {
            for socket in listeningSockets(pid) where byPort[socket.port] == nil || (byPort[socket.port]!.ipv6 && !socket.ipv6) {
                byPort[socket.port] = Listener(port: socket.port, process: processName(pid), ipv6: socket.ipv6, pid: pid)
            }
        }
        return byPort.values.sorted { $0.port < $1.port }
    }

    private static func listeningSockets(_ pid: Int32) -> [(port: Int, ipv6: Bool)] {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: count)
        let got = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard got > 0 else { return [] }
        var out: [(Int, Bool)] = []
        for fd in fds.prefix(Int(got) / MemoryLayout<proc_fdinfo>.stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let infoSize = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, infoSize) == infoSize,
                  info.psi.soi_kind == SOCKINFO_TCP else { continue }
            let tcp = info.psi.soi_proto.pri_tcp
            guard tcp.tcpsi_state == TSI_S_LISTEN else { continue }
            let ini = tcp.tcpsi_ini
            let port = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_lport)))
            guard (1...65535).contains(port) else { continue }
            if ini.insi_vflag & UInt8(INI_IPV4) != 0 {
                let a = ini.insi_laddr.ina_46.i46a_addr4.s_addr
                let host = UInt32(bigEndian: a)
                // 0.0.0.0 (all addresses) or 127.0.0.0/8.
                guard host == 0 || host >> 24 == 127 else { continue }
                out.append((port, false))
            } else if ini.insi_vflag & UInt8(INI_IPV6) != 0 {
                var a = ini.insi_laddr.ina_6
                let any = withUnsafeBytes(of: &a) { $0.allSatisfy { $0 == 0 } }
                let loop = withUnsafeBytes(of: &a) { b in b.prefix(15).allSatisfy { $0 == 0 } && b[15] == 1 }
                guard any || loop else { continue }
                // A dual-stack wildcard socket answers on 127.0.0.1 too.
                out.append((port, loop))
            }
        }
        return out
    }

    /// Build 85: which listeners are web pages worth a preview. Claude Code and Codex listen on
    /// loopback themselves (their IDE and app-server sockets), so in 0.17.0 every agent session
    /// offered 「预览 :50656」 that opened blank. The agent itself (the pane's own process) is never
    /// a dev server; every other listener gets one `HEAD /` over loopback (at most 0.6 s, all at
    /// once) and counts when it answers like a page: 2xx, 3xx, 401 or 403.
    static func webPorts(_ listeners: [Listener], agentPid: Int32?) -> [Int: Bool] {
        var result: [Int: Bool] = [:]
        let candidates = listeners.filter { agentPid == nil || $0.pid != agentPid }
        for listener in listeners where !candidates.contains(listener) { result[listener.port] = false }
        guard !candidates.isEmpty else { return result }
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: min(candidates.count, 16)) { i in
            let ok = answersLikeAPage(port: candidates[i].port, ipv6: candidates[i].ipv6)
            lock.lock(); result[candidates[i].port] = ok; lock.unlock()
        }
        for listener in candidates.dropFirst(16) { result[listener.port] = false }
        return result
    }

    /// `HEAD / HTTP/1.1` to 127.0.0.1 (or [::1]); true when the status line is a page's.
    static func answersLikeAPage(port: Int, ipv6: Bool, timeout: Double = 0.6) -> Bool {
        guard let fd = connectLoopback(port: port, ipv6: ipv6, timeout: timeout) else { return false }
        defer { close(fd) }
        let request = "HEAD / HTTP/1.1\r\nHost: localhost:\(port)\r\nUser-Agent: Kitestring-preview\r\nAccept: text/html\r\nConnection: close\r\n\r\n"
        let bytes = Array(request.utf8)
        guard writeAll(fd, bytes, bytes.count) else { return false }
        var reply = [UInt8]()
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 256)
        while reply.count < 16, Date() < deadline {
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let wait = Int32(max(1, deadline.timeIntervalSinceNow * 1000))
            guard poll(&poller, 1, wait) > 0 else { break }
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            reply += buffer.prefix(n)
        }
        return pageStatus(String(decoding: reply, as: UTF8.self))
    }

    /// "HTTP/1.1 200 OK" → true; 404, 426 (a WebSocket-only server), 5xx or no HTTP at all → false.
    static func pageStatus(_ head: String) -> Bool {
        let parts = head.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/1."), let code = Int(parts[1]) else { return false }
        return (200..<400).contains(code) || code == 401 || code == 403
    }

    /// A non-blocking connect with a deadline, then back to blocking. nil: refused or too slow.
    private static func connectLoopback(port: Int, ipv6: Bool, timeout: Double) -> Int32? {
        let fd = socket(ipv6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var result: Int32
        if ipv6 {
            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size); addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = in_port_t(UInt16(port).bigEndian); addr.sin6_addr = in6addr_loopback
            result = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
        } else {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(UInt16(port).bigEndian); addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            result = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        }
        if result != 0 {
            guard errno == EINPROGRESS else { close(fd); return nil }
            var poller = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard poll(&poller, 1, Int32(timeout * 1000)) > 0,
                  getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0, error == 0 else { close(fd); return nil }
        }
        _ = fcntl(fd, F_SETFL, flags)
        return fd
    }

    static func processName(_ pid: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        let n = proc_name(pid, &buffer, UInt32(buffer.count))
        guard n > 0 else { return "" }
        return String(cString: buffer)
    }

    /// Copies one TCP connection to 127.0.0.1:<port> (or [::1]) between stdin/stdout and the
    /// server until either side closes. Exit 0 after a clean close, 3 when the connection is refused.
    static func proxy(port: Int, ipv6: Bool) -> Int32 {
        let fd = socket(ipv6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return 3 }
        var connected: Int32
        if ipv6 {
            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size); addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = in_port_t(UInt16(port).bigEndian); addr.sin6_addr = in6addr_loopback
            connected = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
        } else {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(UInt16(port).bigEndian); addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            connected = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        }
        guard connected == 0 else { close(fd); return 3 }
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        return relay(fd)
    }

    /// Copies bytes between stdin/stdout and a connected socket until the socket's side ends
    /// (also the `desktop` gate command's relay, Desktop.swift). Closes `fd`; returns 0.
    static func relay(_ fd: Int32) -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        // Phone → server on a thread of its own; when the phone side ends, half-close the socket
        // so the server sees the end of the request, and keep relaying its answer.
        let upstream = Thread {
            var buffer = [UInt8](repeating: 0, count: 65536)
            while true {
                let n = read(STDIN_FILENO, &buffer, buffer.count)
                if n <= 0 { break }
                if !writeAll(fd, buffer, n) { break }
            }
            shutdown(fd, SHUT_WR)
        }
        upstream.start()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            if !writeAll(STDOUT_FILENO, buffer, n) { break }
        }
        close(fd)
        return 0
    }

    private static func writeAll(_ fd: Int32, _ buffer: [UInt8], _ count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let w = buffer.withUnsafeBytes { write(fd, $0.baseAddress! + offset, count - offset) }
            if w < 0 { if errno == EINTR { continue }; return false }
            offset += w
        }
        return true
    }
}

/// The page rule, for the test executable.
public enum PortProbe {
    public static func pageStatus(_ head: String) -> Bool { SessionPorts.pageStatus(head) }
}
