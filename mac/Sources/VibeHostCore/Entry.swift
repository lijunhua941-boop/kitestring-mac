import Foundation
import Darwin

func stderr(_ message: String) { FileHandle.standardError.write(Data((message + "\n").utf8)) }
func stdout(_ message: String) { FileHandle.standardOutput.write(Data((message + "\n").utf8)) }

extension HostService {
    /// `local`: a window on the Mac (vibeterm attach / show / claude / codex / login); otherwise the
    /// phone (attach-id over SSH). The phone sizes the session it is on: see WindowSizing.
    /// `language`: the phone's, after the id (0.14.0, `attach_lang`); without it (an older App) the
    /// phone's lines stay Chinese, as before.
    func attach(_ id: String, local: Bool = false, language: HostLanguage? = nil) -> Int32 {
        do {
            guard validUUID(id) else { throw HostError("invalid_id", "无效的会话 UUID") }
            let s = try resolve(id)
            let dryRun = ProcessInfo.processInfo.environment["VIBETERM_GATE_DRYRUN"] == "1"
            let sizing = WindowSizing(paths: paths, tmux: tmux)
            // The phone (0.16.1, E-14): the pane listing, the hooks, the clients, `copy-mode -q`
            // and the size flags take two tmux clients instead of four (WindowSizing.phoneAttaching).
            // Sizing off, or its lock busy: the separate steps below, as before.
            var merged: WindowSizing.PhoneAttach = .off
            if !local, !dryRun { merged = try sizing.phoneAttaching(s.tmuxName) { tmux.livePane(s, $0) } }
            let found: Pane?
            if case .listed(let pane, _) = merged { found = pane } else { found = tmux.livePane(s, try tmux.panes()) }
            guard let pane = found else {
                // The Mac in the terminal's language, the phone in its own (Chinese when it sent none).
                let n = display(s.number)
                stderr((local ? HostLanguage.current : language ?? .zh).pick("会话 \(n) 已消失，不能连接", "Session \(n) has ended; it can’t be attached",
                                                                             "La sesión \(n) ha terminado; no se puede conectar"))
                return 3
            }
            guard let bin = paths.tmux else { throw HostError("tmux_missing", "找不到 tmux") }
            // Every attach starts live: a pane left in tmux copy-mode (history scrolled from the
            // phone, then disconnected) would take the first keys as copy-mode commands. Every
            // pane, not just the active one: focus may move to another pane later.
            // Separate from the attach itself, and best effort: it must never keep a live session
            // from attaching.
            var leftHistory = false
            if case .listed(_, let left) = merged { leftHistory = left }
            if !dryRun, !leftHistory { try? tmux.leaveHistory(s, pane: pane) }
            // Best effort too: sizing never keeps a session from attaching.
            var ignoreSize = false
            if local { ignoreSize = sizing.macAttaching(session: s.tmuxName, installHooks: !dryRun) }
            else if case .off = merged, !dryRun { sizing.phoneAttaching(session: s.tmuxName) }
            // .busy: registered already, the sync skipped — the next event sizes it, as before.
            let args = [bin, "-u", "-S", paths.socket, "-f", paths.config,
                        "attach-session", "-t", "=" + s.tmuxName] + (ignoreSize ? ["-f", "ignore-size"] : [])
            if dryRun {
                emitJSON(["argv": args]); return 0
            }
            _ = unsetenv("TMUX")
            let cstrings = args.map { strdup($0) }
            defer { for p in cstrings { free(p) } }
            var argv = cstrings + [nil]
            let result = argv.withUnsafeMutableBufferPointer { buffer in execv(bin, buffer.baseAddress) }
            if result == -1 { throw HostError("tmux_failed", "无法连接 tmux 会话") }
            return 0
        } catch {
            let e = error as? HostError ?? HostError("internal", "连接失败：\(error)")
            // On the Mac in the terminal's language; the phone in its own, or the message as it is.
            stderr(local ? cliErrorText(error, fallback: HostLanguage.current.pick("连接失败：\(error)", "Could not attach: \(error)",
                                                                                  "No se pudo conectar: \(error)"))
                         : language.map { HostText.error(e, $0) } ?? e.message)
            // 75 (EX_TEMPFAIL): momentarily busy, the phone retries; 2: needs the user (doctor).
            if e.code == "lock_timeout" { return 75 }
            return e.code == "session_not_found" ? 4 : 2
        }
    }
    /// `open` a .command file rather than scripting Terminal: no Automation permission prompt.
    func showInTerminal(_ s: SessionRecord) throws -> Int32 {
        let dir = paths.state + "/show"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = dir + "/vibeterm-\(display(s.number)).command"
        let vibeterm = paths.home + "/.local/bin/vibeterm"
        // s.id is a validated UUID, so it is safe inside the script.
        let script = "#!/bin/zsh\nprintf '\\e]0;VibeTerm \(display(s.number))\\a'\nexec '\(vibeterm.replacingOccurrences(of: "'", with: "'\\''"))' attach \(s.id)\n"
        try script.write(toFile: file, atomically: true, encoding: .utf8)
        _ = chmod(file, 0o700)
        if ProcessInfo.processInfo.environment["VIBETERM_GATE_DRYRUN"] == "1" { emitJSON(["command_file": file]); return 0 }
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = ["-a", "Terminal", file]
        try open.run(); open.waitUntilExit()
        guard open.terminationStatus == 0 else { throw HostError("internal", "无法打开 Terminal") }
        let n = display(s.number)
        stdout(HostLanguage.current.pick("已在 Mac 上打开终端窗口：会话 \(n)（与手机同时可见、同时可操作）",
                                         "Opened a Terminal window on the Mac: session \(n) (visible and usable on the phone at the same time)",
                                         "Se abrió una ventana del Terminal en el Mac: sesión \(n) (visible y utilizable a la vez en el teléfono)"))
        return 0
    }
    /// What the gate prints when it refuses, exactly as before: it cannot know whose language, and
    /// the App words exit status 126 itself.
    static let gateRefused = "SSH 命令不被允许"
    func gate() -> Int32 {
        let original = ProcessInfo.processInfo.environment["SSH_ORIGINAL_COMMAND"] ?? ""
        let prefix: String
        if original.hasPrefix(".local/share/vibeterm/bin/vibe-host ") { prefix = ".local/share/vibeterm/bin/vibe-host " }
        else if original.hasPrefix("vibe-host ") { prefix = "vibe-host " }
        else { stderr(Self.gateRefused); return 126 }
        let tail = String(original.dropFirst(prefix.count))
        if tail == "rpc" { return rpc() }
        if tail == "put" { return put() }
        if tail == "file-get" { return fileGet() }
        if tail == "file-put" { return filePut() }
        if tail == "dictate" { return dictate() }
        // Remote windows (docs/DESKTOP.md): bytes only, to the Mac App's DesktopService socket.
        if tail == "desktop" { return DesktopRelay.run(paths) }
        // "attach-id <uuid>", or "attach-id <uuid> <zh-Hans|en|es>" (0.14.0, `attach_lang`).
        if tail.hasPrefix("attach-id ") {
            let words = tail.dropFirst("attach-id ".count).split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            if words.count == 1, validUUID(words[0]) { return attach(words[0]) }
            if words.count == 2, validUUID(words[0]), let language = HostLanguage.exact(words[1]) { return attach(words[0], language: language) }
        }
        // "port-proxy <uuid> <port>" (0.17.0): one connection to a port this session listens on.
        if tail.hasPrefix("port-proxy ") {
            let words = tail.dropFirst("port-proxy ".count).split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            if words.count == 2, validUUID(words[0]), let port = Int(words[1]), (1...65535).contains(port), String(port) == words[1] {
                return portProxy(words[0], port: port)
            }
        }
        stderr(Self.gateRefused)
        return 126
    }
    /// Exit 4: the session is gone or no longer listens on that port; 3: the connection was refused.
    func portProxy(_ id: String, port: Int) -> Int32 {
        guard let s = try? resolve(id), let panes = try? tmux.panes(), let pane = tmux.livePane(s, panes), !pane.dead else { return 4 }
        // The pane's own tree first (cheap, the usual case: a browser opens several connections
        // per page); the environment scan for tagged processes only when the port is not there.
        let root = Int32(pane.pid != 0 ? pane.pid : s.panePid)
        let near = SessionPorts.listening(pids: Reaper.descendants(of: root)).first(where: { $0.port == port })
        guard let listener = near ?? SessionPorts.listening(pids: SessionPorts.processes(sessionID: s.id, panePid: root))
            .first(where: { $0.port == port }) else { return 4 }
        return SessionPorts.proxy(port: port, ipv6: listener.ipv6)
    }
    /// The help text in the terminal's language (CLIText).
    static var usage: String { CLIText.usage() }
    func local(_ args: [String]) -> Int32 {
        guard let action = args.first else { stderr(Self.usage); return 2 }
        if ["help", "-h", "--help"].contains(action) { stdout(Self.usage); return 0 }
        let l = HostLanguage.current
        var unknownCommand = false
        do {
            if ["list", "fingerprint", "repair", "version", "inbox", "uninstall-check"].contains(action), args.count != 1 {
                throw HostError("bad_request", "用法：vibeterm \(action)")
            }
            switch action {
            case "start":
                guard args.count == 1 else { throw HostError("bad_request", "用法：vibeterm start") }
                // Set by the login item's script (vibeterm-start.command).
                guard try serverStart(automatic: ProcessInfo.processInfo.environment["VIBETERM_AUTOMATIC_START"] == "1") else {
                    stdout(l.pick("会话服务是你停止的，没有自动启动；要用时运行 vibeterm start", "You stopped the session service, so it was not started; run vibeterm start when you need it",
                                  "Detuviste el servicio de sesiones, así que no se inició; ejecuta vibeterm start cuando lo necesites"))
                    return 0
                }
                let origin = serverInfo()["origin"] as? String ?? "unknown"
                stdout(l.pick("受管 tmux server 已运行，来源：\(origin)", "The managed tmux server is running (origin: \(origin))",
                              "El servidor tmux gestionado está en marcha (origen: \(origin))"))
                return 0
            case "stop-server":
                guard args.count == 1 else { throw HostError("bad_request", "用法：vibeterm stop-server") }
                try stopServer()
                stdout(l.pick("受管 tmux server 已停止", "The managed tmux server has stopped", "El servidor tmux gestionado se ha detenido"))
                return 0
            case "login":
                guard args.count == 2, ["claude", "codex"].contains(args[1]) else { throw HostError("bad_request", "用法：vibeterm login claude|codex") }
                let result = try execute("create", params: ["agent": args[1], "cwd": paths.home, "login": true], requestId: nil, localCreate: true)
                guard let id = result["id"] as? String else { throw HostError("internal", "创建会话没有返回 ID") }
                return attach(id, local: true)
            case "claude", "codex", "agy", "kimi", "minimax", "shell":
                var cwd = FileManager.default.currentDirectoryPath, title: String? = nil, agentArgs: [String] = []
                var detach = false
                var i = 1
                while i < args.count {
                    if args[i] == "--" { agentArgs = Array(args.dropFirst(i + 1)); break }
                    // --detach: create only (used by the /vibe hand-off from a running local agent).
                    if args[i] == "--detach" { detach = true; i += 1; continue }
                    if args[i] == "--cwd", i + 1 < args.count {
                        // Local convenience: allow relative directories, resolved against the caller's cwd.
                        let raw = args[i + 1]
                        cwd = raw.hasPrefix("/") ? raw : URL(fileURLWithPath: raw, relativeTo: URL(fileURLWithPath: cwd)).standardizedFileURL.path
                        i += 2; continue
                    }
                    if args[i] == "--title", i + 1 < args.count { title = args[i + 1]; i += 2; continue }
                    throw HostError("bad_request", args[i] == "--cwd" || args[i] == "--title"
                        ? "\(args[i]) 后面缺少值"
                        : "未知参数：\(args[i])（传给 \(action) 的参数请放在 -- 之后，例如 vibeterm \(action) -- --resume）")
                }
                var params: [String: Any] = ["agent": action, "cwd": cwd]
                if let title { params["title"] = title }
                let result = try execute("create", params: params, requestId: nil, agentArgs: agentArgs, localCreate: true)
                guard let id = result["id"] as? String else { throw HostError("internal", "创建会话没有返回 ID") }
                if action == "claude", serverInfo()["origin"] as? String == "ssh-direct" {
                    stderr(l.pick("警告：当前受管 server 由 SSH 启动，Claude Code 可能读不到钥匙串中的登录凭证。可在关闭全部受管会话后运行 `vibeterm stop-server && vibeterm start` 从本机终端重新启动。",
                                  "Warning: the managed server was started over SSH, so Claude Code may not be able to read its login from the keychain. Close all managed sessions, then run `vibeterm stop-server && vibeterm start` in a terminal on this Mac to restart it.",
                                  "Aviso: el servidor gestionado se inició por SSH, así que es posible que Claude Code no pueda leer sus credenciales del llavero. Cierra todas las sesiones gestionadas y ejecuta `vibeterm stop-server && vibeterm start` en un terminal de este Mac para reiniciarlo."))
                }
                let n = "\(result["display_number"] ?? "?")"
                if detach {
                    let target = "\(result["display_number"] ?? id)"
                    stdout(l.pick("已创建 \(n) \(action)（未连接）：手机 VibeTerm 列表里可见；本地连接用 vibeterm attach \(target)",
                                  "Session \(n) \(action) created (not attached): it shows in the session list on the phone; to attach here: vibeterm attach \(target)",
                                  "Sesión \(n) \(action) creada (sin conectar): aparece en la lista de sesiones del teléfono; para conectarte aquí: vibeterm attach \(target)"))
                    return 0
                }
                stdout(l.pick("已创建 \(n) \(action)，正在连接…", "Session \(n) \(action) created; attaching…", "Sesión \(n) \(action) creada; conectando…"))
                return attach(id, local: true)
            case "list":
                let result = try execute("list", params: [:], requestId: nil)
                let sessions = result["sessions"] as? [[String: Any]] ?? []
                if sessions.isEmpty {
                    let server = result["server"] as? [String: Any]
                    stdout(server?["running"] as? Bool == true
                           ? l.pick("（没有受管会话。用 vibeterm claude 或 vibeterm codex 新建）",
                                    "(No managed sessions. Create one with vibeterm claude or vibeterm codex)",
                                    "(No hay sesiones gestionadas. Crea una con vibeterm claude o vibeterm codex)")
                           : l.pick("（没有受管会话；会话服务未运行，请先运行 vibeterm start）",
                                    "(No managed sessions; the session service is not running. Run vibeterm start first)",
                                    "(No hay sesiones gestionadas; el servicio de sesiones no está en marcha. Ejecuta primero vibeterm start)"))
                }
                for s in sessions {
                    stdout("\(s["display_number"] ?? "?")  \(s["agent"] ?? "?")  \(s["title"] ?? "?")  \(s["state"] ?? "?")  \(s["cwd"] ?? "?")")
                }
                return 0
            case "attach":
                guard args.count == 2 else { throw HostError("bad_request", "用法：vibeterm attach <编号|UUID>") }
                return attach(try resolve(args[1]).id, local: true)
            case "pair":
                guard args.count == 1 || args == ["pair", "--copy"] else { throw HostError("bad_request", "用法：vibeterm pair [--copy]") }
                return try pair(copy: args.count == 2)
            case "show":
                // Opens a Mac Terminal window attached to a managed session. Without an argument it
                // shows the session it is run from (VIBETERM_SESSION_ID), e.g. from the phone.
                guard args.count <= 2 else { throw HostError("bad_request", "用法：vibeterm show [编号|UUID]") }
                let token = args.count == 2 ? args[1] : (ProcessInfo.processInfo.environment["VIBETERM_SESSION_ID"] ?? "")
                guard !token.isEmpty else { throw HostError("bad_request", "不在 VibeTerm 会话里；用法：vibeterm show <编号>") }
                let s = try resolve(token)
                guard tmux.livePane(s, try tmux.panes()) != nil else { throw HostError("session_gone", "会话 \(display(s.number)) 已消失") }
                return try showInTerminal(s)
            case "rename":
                guard args.count == 3 else { throw HostError("bad_request", "用法：vibeterm rename <编号> <标题>") }
                let s = try resolve(args[1]); _ = try execute("rename", params: ["id": s.id, "title": args[2]], requestId: nil)
                let n = display(s.number)
                stdout(l.pick("已重命名 \(n)", "Session \(n) renamed", "Sesión \(n) renombrada")); return 0
            case "close":
                guard args.count == 2 else { throw HostError("bad_request", "用法：vibeterm close <编号>") }
                let s = try resolve(args[1])
                let n = display(s.number)
                stdout(l.pick("结束 \(n) \(s.agent) · \(s.title)？输入编号确认:", "End \(n) \(s.agent) · \(s.title)? Type its number to confirm:",
                              "¿Terminar \(n) \(s.agent) · \(s.title)? Escribe su número para confirmar:"))
                guard readLine().flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } == s.number else {
                    stderr(l.pick("已取消", "Canceled", "Cancelado")); return 2
                }
                _ = try execute("close", params: ["id": s.id, "confirm_number": s.number], requestId: nil)
                stdout(l.pick("已结束 \(n)", "Session \(n) ended", "Sesión \(n) terminada")); return 0
            case "doctor":
                // --json (0.12.0, for an installing agent): one object, and exit 1 when any check
                // fails; the text form keeps exiting 0 (scripts read its lines).
                var rest = Array(args.dropFirst()), json = false
                if let at = rest.firstIndex(of: "--json") { json = true; rest.remove(at: at) }
                let port: Int
                if rest.isEmpty { port = 22 }
                else if rest.count == 2, rest[0] == "--port", let requested = Int(rest[1]), (1...65535).contains(requested) { port = requested }
                else { throw HostError("bad_request", "用法：vibeterm doctor [--port 1–65535] [--json]") }
                // --json: English for the agent that reads it, unless VIBETERM_LANG asks for the
                // customer's language (0.14.0, agent-install.md); ids and statuses never change.
                let checks = doctor(port: port, hostKeys: true, language: json ? HostLanguage.requested ?? .en : .current)
                if json {
                    let failed = checks.filter { $0["status"] as? String == "fail" }.count
                    let warned = checks.filter { $0["status"] as? String == "warn" }.count
                    emitJSON(["v": 1, "ok": failed == 0, "helper_version": helperVersion, "protocol": protocolVersion,
                              "failed": failed, "warned": warned, "checks": checks])
                    return failed == 0 ? 0 : 1
                }
                for check in checks { stdout("[\(check["status"] ?? "info")] \(check["id"] ?? "?"): \(check["message"] ?? "")") }
                return 0
            case "authorize":
                guard args.count >= 2 else { throw HostError("bad_request", "用法：vibeterm authorize '<公钥行>' [--label L]") }
                var label = "iphone"
                if args.count > 2 {
                    guard args.count == 4, args[2] == "--label" else { throw HostError("bad_request", "authorize 参数错误") }
                    label = args[3]
                }
                try authorize(args[1], label: label)
                stdout(l.pick("公钥已授权", "Public key authorized", "Clave pública autorizada")); return 0
            case "deauthorize":
                let label: String?
                if args.count == 2, args[1] == "--all" { label = nil }
                else if args.count == 3, args[1] == "--label" { label = args[2] }
                else if args.count == 3, args[1] == "--key" {
                    try deauthorize(fingerprint: args[2])
                    stdout(l.pick("已撤销该设备", "The device’s access was revoked", "Se revocó el acceso del dispositivo")); return 0
                }
                else { throw HostError("bad_request", "用法：vibeterm deauthorize --label L|--all|--key SHA256:…") }
                try deauthorize(label: label)
                stdout(l.pick("专用公钥已移除", "The phone keys were removed", "Se eliminaron las claves de los teléfonos")); return 0
            case "fingerprint":
                for name in ["ssh_host_ed25519_key.pub", "ssh_host_ecdsa_key.pub", "ssh_host_rsa_key.pub"] {
                    let path = "/etc/ssh/" + name
                    if FileManager.default.fileExists(atPath: path), let r = try? command("/usr/bin/ssh-keygen", ["-lf", path]), r.code == 0 {
                        stdout(r.out.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                }
                return 0
            case "devices":
                guard args.count == 1 || args == ["devices", "--json"] else { throw HostError("bad_request", "用法：vibeterm devices [--json]") }
                let devices = pairedDevices()
                if args.count == 2 {
                    emitJSON(["v": 1, "devices": devices.map { d -> [String: Any] in
                        ["name": d.name.map { $0 as Any } ?? NSNull(), "label": d.label, "fingerprint": d.fingerprint,
                         "tailnet_only": d.tailnetOnly, "paired_at": d.pairedAt.map { $0.timeIntervalSince1970 as Any } ?? NSNull()]
                    }])
                    return 0
                }
                if devices.isEmpty {
                    stdout(l.pick("（没有已配对的设备。用 vibeterm pair 配对 iPhone）", "(No paired devices. Pair an iPhone with vibeterm pair)",
                                  "(No hay dispositivos vinculados. Vincula un iPhone con vibeterm pair)"))
                }
                // Chinese as it always read; English and Spanish in their own date order (0.14.0).
                let f = DateFormatter()
                if l == .zh { f.dateFormat = "yyyy-MM-dd HH:mm" }
                else { f.locale = Locale(identifier: l == .es ? "es" : "en_US"); f.setLocalizedDateFormatFromTemplate("yMMMdjmm") }
                for d in devices {
                    let when = d.pairedAt.map { f.string(from: $0) } ?? l.pick("配对时间未知", "pairing time unknown", "fecha de vinculación desconocida")
                    let reach = d.tailnetOnly ? l.pick("限 Tailscale", "Tailscale only", "solo Tailscale") : l.pick("不限来源", "any source", "cualquier origen")
                    stdout("\(d.name ?? d.label)  \(when)  \(reach)  \(d.fingerprint)")
                }
                return 0
            case "machines":
                guard args.count == 1 || args == ["machines", "--json"] else { throw HostError("bad_request", "用法：vibeterm machines [--json]") }
                let all = try Machines.labelled(Paths()), own = Machines.ownID(Paths())
                if args.count == 2 {
                    emitJSON(["v": 1, "machines": all.map { ["id": $0.id, "label": $0.label, "name": $0.name, "this_mac": $0.id == own] as [String: Any] }])
                    return 0
                }
                if all.isEmpty { stdout(l.pick("（还没有标签。在 iPhone 的「项目」页给每台 Mac 起一个）", "(No labels yet. Give each Mac one on the iPhone's Projects page)", "(Aún no hay etiquetas. Ponlas en la página Proyectos del iPhone)")) }
                for m in all { stdout("\(m.label)  \(m.name)" + (m.id == own ? l.pick("  ← 这台", "  ← this Mac", "  ← este Mac") : "")) }
                return 0
            case "disk":   // for the owner's own scripts and assistants: the phone's calls, as JSON
                if args.count == 2, args[1] == "room" {   // may a build or a test start? 0 yes, 75 (try later) no
                    let level = Disk.level(paths); stdout(level >= 2 ? "short" : "ok"); return level >= 2 ? 75 : 0
                }
                var p: [String: Any] = ["action": args.count > 1 ? args[1] : "status"]
                if args.count == 3, args[1] == "auto" { p["on"] = args[2] == "on" }
                if args.count == 3, args[1] == "keep" { p["gb"] = args[2] == "off" ? 0 : Int(args[2]) ?? -1 }
                if args.count > 3, args[1] == "clean" { p["plan"] = args[2]; p["ids"] = Array(args.dropFirst(3)) }
                emitJSON(try Disk.call(p, paths: paths, helper: helperExecutable)); return 0
            case "files": return try filesCommand(args)
            case "dictation": return try dictationCommand(args)
            case "feedback": return try feedbackCommand(args)
            case "push": return try pushCommand(args)
            case "brief": return try briefCommand(args)
            case "usage": return try usageCommand(args)
            case "repair":
                try state.repair()
                stdout(l.pick("状态修复步骤已完成", "The state repair steps are done", "Los pasos de reparación del estado han terminado")); return 0
            case "tools":
                if args.count == 3 && args[1] == "restore-tools" {
                    emitJSON(try ToolBoard(home: paths.home).run(args[1], id: args[2])); return 0
                }
                guard args.count == 1, let report = ToolBoard(home: paths.home).report(paths: paths) else {
                    throw HostError("bad_request", "Tool board disabled or invalid arguments")
                }
                emitJSON(report); return 0
            case "version": stdout(helperVersion); return 0
            case "inbox":
                let root = Inbox.root(paths)
                try makeDir(root)
                stdout(root)
                if ProcessInfo.processInfo.environment["VIBETERM_GATE_DRYRUN"] != "1" {
                    let open = Process()
                    open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                    open.arguments = [root]
                    try? open.run()
                }
                return 0
            case "uninstall-check":
                let store = try state.locked { $0 }
                let panes = try tmux.panes()
                // Pending creation records have no pane identity yet. A live same-name pane
                // still blocks uninstall/stop so a failed create cannot orphan its agent.
                let running = store.sessions.filter { panes[$0.tmuxName]?.hasLivePanes == true }
                for s in running { stdout("\(display(s.number)) \(s.agent) \(s.title)") }
                return running.isEmpty ? 0 : 3
            default:
                unknownCommand = true
                throw HostError("bad_request", "未知命令：\(action)")
            }
        } catch {
            // In the terminal's language (VIBETERM_LANG / LANG): Chinese keeps the full message.
            stderr(cliErrorText(error, fallback: l.pick("操作失败：\(error)", "The command failed: \(error)", "El comando falló: \(error)")))
            // An unknown command: a blank line, then the help (the same output as when both were one message).
            if unknownCommand { stderr("\n" + Self.usage) }
            return 2
        }
    }
}

public enum HostEntry {
    public static func run(_ args: [String]) -> Int32 {
        if args.first == "notify" { return HookNotify.run(args) }
        if args.first == "push-send" { return PushSender.run(args) }   // started detached by a hook
        if args.first == "brief-make" { return BriefMaker.run(args) }   // started detached by the Stop hook
        if args.first == "shell-check" { return ShellCheck.run(Array(args.dropFirst())) }   // every Enter: no state, no locks
        // Before HostService: --prefix-home has to reach Paths first.
        if ["install", "uninstall", "status"].contains(args.first ?? "") { return Installer.cli(args) }
        let host = HostService()
        if args.first == "rpc" { return host.rpc() }
        if args.first == "auth-spawn" {
            guard args.count == 2, validUUID(args[1]) else { return 2 }
            do {
                _ = try AuthProcess(host.paths.home + "/.local/share/vibeterm/bin/vibe-host", ["auth-runner", args[1]], detached: true)
                return 0
            } catch { return 2 } // Deliberately silent, including launch failure.
        }
        if args.first == "disk-runner" { return args.count == 3 ? Disk.run(host.paths, args[1], args[2]) : 2 }   // Disk.start
        if args.first == "assist-runner" {
            guard args.count == 2 else { return 2 }
            return host.runAssist(args[1])
        }
        if args.first == "brief-runner" {   // brief_handoff: started by tmux run-shell
            guard args.count == 2, validUUID(args[1]) else { return 2 }
            BriefModel.run(Brief.directory(host.paths) + "/work/" + args[1].lowercased())
            return 0
        }
        if args == ["usage-monitor"] { return HostService().runUsageMonitor() }   // launchd (UsageGuardHost.swift)
        if args.first == "usage-action" { return HostService().runUsageAction(args) }
        if args.first == "usage-runner" {   // account_usage: started by tmux run-shell (or detached)
            guard args.count == 2 else { return 2 }
            return host.runAccountUsage(args[1])
        }
        if args.first == "continue-runner" {   // continue_at: started by tmux run-shell (or detached)
            guard args.count == 3, validUUID(args[1]), validUUID(args[2]) else { return 2 }
            return host.runContinue(args[1].lowercased(), token: args[2])
        }
        if args.first == "auth-runner" {
            guard args.count == 2 else { return 2 }
            return AuthRunner(host: host, id: args[1]).run()
        }
        if args.first == "server-start" {
            let l = HostLanguage.current
            guard args.count == 1 else { stderr(l.pick("server-start 不接受参数", "server-start takes no arguments", "server-start no admite argumentos")); return 2 }
            do { try host.serverStart(); return 0 }
            catch {
                stderr(cliErrorText(error, fallback: l.pick("启动 tmux server 失败：\(error)", "Could not start the tmux server: \(error)",
                                                            "No se pudo iniciar el servidor tmux: \(error)")))
                return 2
            }
        }
        if args.first == "attach-id" {
            if args.count == 2 { return host.attach(args[1]) }
            guard args.count == 3, let language = HostLanguage.exact(args[2]) else { return 2 }
            return host.attach(args[1], language: language)
        }
        // Hooks stay silent; installation needs a checked result and old-client advice.
        if args.first == "size-sync" {
            guard args == ["size-sync"] || args == ["size-sync", "--install"] else { return 2 }
            let installing = args.count == 2
            if installing {
                let probe = host.probeServer()
                if probe.error != nil { return 2 }
                if !probe.running { return 0 }
            }
            let synced = WindowSizing(paths: host.paths, tmux: host.tmux).hookSync(reportUnregistered: installing)
            return installing && !synced ? 2 : 0
        }
        if args.first == "size-reset" {
            guard args.count == 1 else { return 2 }
            guard WindowSizing(paths: host.paths, tmux: host.tmux).reset() else {
                stderr(HostLanguage.current.pick("尺寸管理清理失败（锁占用或 tmux 命令失败）；助手与会话需要保留，请稍后重试卸载。",
                                                 "The window size cleanup failed (the lock is busy or a tmux command failed); the helper and the sessions have to stay, so try the uninstall again later.",
                                                 "La limpieza del tamaño de ventana falló (el bloqueo está ocupado o falló un comando de tmux); el asistente y las sesiones deben conservarse, así que vuelve a intentar la desinstalación más tarde."))
                return 2
            }
            return 0
        }
        if args.first == "ssh-gate" { return host.gate() }
        if args.first == "pair-redeem" { return host.pairRedeem() }
        if args.first == "put" { return args.count == 1 ? host.put() : 2 }
        if args.first == "file-get" { return args.count == 1 ? host.fileGet() : 2 }
        if args.first == "file-put" { return args.count == 1 ? host.filePut() : 2 }
        return host.local(args)
    }
}
