import Foundation
import Darwin

struct AgentAvailability {
    let via: String?
    var found: Bool { via != nil }
}

func agentResult(_ availability: AgentAvailability) -> [String: Any] {
    ["found": availability.found, "via": availability.via.map { $0 as Any } ?? NSNull()]
}

/// Both names are constants. One shell initialization per mode avoids paying for the user's
/// startup files twice on every hello; fall back to interactive only for missing agents.
///
/// 0.12.0: the answer is kept in state/agents.json for `AgentCache.seconds`, so a reconnect
/// (every hello is a new helper process) does not run the user's shell startup files again
/// (oh-my-zsh, nvm: typically 100–500 ms, up to two shells of 5 s each). 0.16.1 (E-3): a missing
/// agent is cached too, for `AgentCache.missingSeconds` only (`missing_until`), so a Mac with one
/// agent does not pay for two shells on every hello; installing one shows within a minute. Keyed on
/// the shell, so a changed login shell probes again. `VIBETERM_AGENT_CACHE=0` turns it off (tests).
/// `fresh`: probe now (doctor and the shell assistant's provider choice: a stale "found" would
/// misreport or pick an agent that is gone); hello takes the cache.
func agentAvailabilityAll(fresh: Bool = false) -> [String: AgentAvailability] {
    let agents = Agents.ids
    let shell = businessShellPath()
    if !fresh, let cached = AgentCache.read(shell: shell, agents: agents) { return cached }
    let results = agentAvailabilityProbe(agents: agents, shell: shell)
    AgentCache.write(shell: shell, results: results)
    return results
}

enum AgentCache {
    static let seconds: TimeInterval = 600
    /// How long "not found" is believed (E-3): short, so a newly installed agent shows soon.
    static let missingSeconds: TimeInterval = 60
    static var enabled: Bool { ProcessInfo.processInfo.environment["VIBETERM_AGENT_CACHE"] != "0" }
    static func file(_ paths: Paths = Paths()) -> String { paths.state + "/agents.json" }
    static func read(shell: String, agents: [String]) -> [String: AgentAvailability]? {
        guard enabled, let data = FileManager.default.contents(atPath: file()),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["v"] as? Int == 1, object["shell"] as? String == shell,
              let at = object["at"] as? Double, abs(Date().timeIntervalSince1970 - at) < seconds,
              let found = object["agents"] as? [String: String] else { return nil }
        // A missing agent counts only until `missing_until` (absent in a 0.12.0 file: probe again).
        let now = Date().timeIntervalSince1970
        let missingKnown = (object["missing_until"] as? Double).map { now < $0 && $0 - now <= missingSeconds } ?? false
        var results: [String: AgentAvailability] = [:]
        for agent in agents {
            guard let via = found[agent] else {
                // agy (0.18.1): a missing agy never shortens the cache (most Macs have none; it made
                // every hello after a minute probe the shells again). Its installers' locations are
                // a file check, done on every read instead, so an install still shows at once.
                // The same for every optional agent (0.33.0: Kimi Code, MiniMax Code).
                if let spec = Agents.spec(agent), spec.optional { results[agent] = AgentAvailability(via: spec.installedPath() != nil ? "path" : nil); continue }
                guard missingKnown else { return nil }
                results[agent] = AgentAvailability(via: nil); continue
            }
            results[agent] = AgentAvailability(via: via)
        }
        return results
    }
    static func write(shell: String, results: [String: AgentAvailability]) {
        guard enabled else { return }
        let paths = Paths()
        let now = Date().timeIntervalSince1970
        var object: [String: Any] = ["v": 1, "shell": shell, "at": now, "agents": results.compactMapValues(\.via)]
        if results.contains(where: { !Agents.isOptional($0.key) && !$0.value.found }) { object["missing_until"] = now + missingSeconds }
        // Only into a state directory that exists: a read-only command (doctor) creates nothing.
        var info = stat()
        guard stat(paths.state, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        try? atomicWrite(data, to: file(paths))
    }
}

func agentAvailabilityProbe(agents: [String], shell: String) -> [String: AgentAvailability] {
    var results = Dictionary(uniqueKeysWithValues: agents.map { ($0, AgentAvailability(via: nil)) })
    // A non-POSIX login shell (fish, tcsh…) gets the same /bin/zsh launch as its sessions (K5).
    let modes = isPOSIXShell(shell) ? [("login", ["-l", "-c"]), ("interactive", ["-l", "-i", "-c"])] : [("login", [])]
    for (mode, flags) in modes {
        // agy (0.18.0) rides along in the login shell only: most Macs have no Antigravity CLI, and
        // an interactive shell for it would cost every hello 100–500 ms. Its installers' own
        // locations are looked at directly instead (`agyInstalled`).
        let missing = agents.filter { results[$0]?.found != true && (mode == "login" || !Agents.isOptional($0)) }
        if missing.isEmpty { break }
        let script = missing.map { "command -v \(Agents.spec($0)?.binary ?? $0) >/dev/null 2>&1 && printf 'vibeterm-agent:\($0)\\n'" }.joined(separator: "; ")
        let launch = isPOSIXShell(shell) ? (executable: shell, arguments: flags + [script]) : businessShellLaunch(script, shell: shell)
        guard let response = try? command(launch.executable, launch.arguments, timeout: 5), response.code != commandTimeoutExitCode else { continue }
        let lines = Set(response.out.split(separator: "\n").map(String.init))
        for agent in missing where lines.contains("vibeterm-agent:" + agent) { results[agent] = AgentAvailability(via: mode) }
    }
    for agent in agents where results[agent]?.found != true {
        if Agents.spec(agent)?.installedPath() != nil { results[agent] = AgentAvailability(via: "path") }
    }
    return results
}

func tailscaleExecutable() -> String? {
    let candidates = [findExecutable("tailscale"), "/usr/local/bin/tailscale",
                      "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]
    return candidates.compactMap { $0 }.first(where: { access($0, X_OK) == 0 })
}

func tailscaleBundleID() -> String? {
    let url = URL(fileURLWithPath: "/Applications/Tailscale.app/Contents/Info.plist")
    guard let data = try? Data(contentsOf: url),
          let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    else { return nil }
    return info["CFBundleIdentifier"] as? String
}

public func sshListeners(_ output: String, port: Int) -> [String] {
    let suffix = ".\(port)"
    return output.split(separator: "\n").compactMap { line in
        let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
        guard fields.first?.hasPrefix("tcp") == true,
              fields.contains("LISTEN"), fields.count > 3,
              fields[3].hasSuffix(suffix) else { return nil }
        return fields[3]
    }
}

/// One `authorized_keys` line, parsed the way sshd reads it (M5): an option list (commas and
/// spaces inside "…" belong to the value, \" escapes a quote), then the key type, the key and the
/// comment. Our lines are recognised by what they do — `restrict`, the forced vibe-host gate and
/// the `vibeterm:<label>` comment — wherever the options stand, so a line with `from="…"` (S-1)
/// or options added by the user still counts as ours.
public struct AuthorizedKeyLine {
    public var options: [(name: String, value: String?)] = []
    public var keyType = "", key = "", comment = ""
    static let keyTypes: Set<String> = ["ssh-ed25519", "ssh-rsa", "ssh-dss", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384",
                                        "ecdsa-sha2-nistp521", "sk-ssh-ed25519@openssh.com", "sk-ecdsa-sha2-nistp256@openssh.com"]
    public static func parse(_ raw: String) -> AuthorizedKeyLine? {
        // A file saved with CRLF line ends: the \r is not part of the comment (D1 可选 11).
        let text = raw.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\r")))
        guard !text.isEmpty, !text.hasPrefix("#") else { return nil }
        var line = AuthorizedKeyLine()
        var rest = Substring(text)
        if let first = rest.split(whereSeparator: \.isWhitespace).first, !keyTypes.contains(String(first)) {
            // The option list ends at the first space outside quotes.
            var name = "", value: String? = nil, inQuotes = false, i = rest.startIndex
            func finish() { if !name.isEmpty { line.options.append((name.lowercased(), value)) }; name = ""; value = nil }
            while i < rest.endIndex {
                let c = rest[i]
                if inQuotes {
                    if c == "\\", rest.index(after: i) < rest.endIndex, rest[rest.index(after: i)] == "\"" {
                        value! += "\""; i = rest.index(i, offsetBy: 2); continue
                    }
                    if c == "\"" { inQuotes = false } else { value! += String(c) }
                } else if c == "\"" {
                    guard value != nil else { return nil }
                    inQuotes = true
                } else if c == "=" && value == nil {
                    value = ""
                } else if c == "," {
                    finish()
                } else if c == " " || c == "\t" {
                    break
                } else if value != nil { value! += String(c) } else { name += String(c) }
                i = rest.index(after: i)
            }
            guard !inQuotes else { return nil }
            finish()
            rest = rest[i...]
        }
        let words = rest.split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.count >= 2 else { return nil }
        line.keyType = words[0]; line.key = words[1]; line.comment = words.dropFirst(2).joined(separator: " ")
        return line
    }
    public func has(_ name: String) -> Bool { options.contains { $0.name == name } }
    /// The option's value ("" for a bare option), nil when it is absent.
    public func value(_ name: String) -> String? { options.first { $0.name == name }.map { $0.value ?? "" } }
    /// The forced command's vibe-host subcommand ("ssh-gate", "pair-redeem"), quoted (0.10.12+)
    /// or not (earlier helpers).
    public var forcedGate: String? {
        guard let command = value("command") else { return nil }
        for gate in ["ssh-gate", "pair-redeem"] {
            if command.hasSuffix("/vibe-host \(gate)") || command.hasSuffix("/vibe-host' \(gate)") { return gate }
        }
        return nil
    }
    /// The `vibeterm:<label>` marker of one of our lines, else nil.
    public var vibetermLabel: String? {
        guard has("restrict"), forcedGate != nil, comment.hasPrefix("vibeterm:") else { return nil }
        return String(comment.dropFirst("vibeterm:".count)).trimmingCharacters(in: .whitespaces)
    }
    public var hasFrom: Bool { has("from") }
}

/// Phone keys may only log in from the tailnet (S-1): Tailscale's IPv4 range and IPv6 prefix.
public let tailnetFromOption = "from=\"100.64.0.0/10,fd7a:115c:a1e0::/48\""

/// A path as one single-quoted word for the shell sshd runs a forced command with.
/// Left as it is when it has no character a shell treats specially (the lines earlier helpers
/// wrote stay byte for byte the same), else single-quoted (M5).
public func shellQuoted(_ path: String) -> String {
    if path.range(of: #"\A[A-Za-z0-9_/.@%+=:,-]+\z"#, options: .regularExpression) != nil { return path }
    return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

/// The Mac's SSH host key fingerprints as `ssh-keygen -lf /etc/ssh/ssh_host_*_key.pub` prints
/// them (SHA256 of the key blob, base64 without padding), which is also what the iPhone shows when
/// it first connects. Reads only the public key files; the private keys are never opened.
/// `VIBETERM_SSH_HOST_KEY_DIR` replaces /etc/ssh (tests).
func hostKeyFingerprints() -> [(type: String, fingerprint: String)] {
    let dir = ProcessInfo.processInfo.environment["VIBETERM_SSH_HOST_KEY_DIR"] ?? "/etc/ssh"
    return [("ed25519", "ED25519"), ("ecdsa", "ECDSA"), ("rsa", "RSA")].compactMap { name, type in
        guard let text = try? String(contentsOfFile: "\(dir)/ssh_host_\(name)_key.pub", encoding: .utf8),
              let line = text.split(separator: "\n").first else { return nil }
        let fields = line.split(separator: " ")
        guard fields.count >= 2, let fingerprint = sshFingerprint(keyBase64: String(fields[1])) else { return nil }
        return (type, fingerprint)
    }
}

extension HostService {
    /// `hostKeys`: also list the SSH host key fingerprints (the Mac's own diagnostics: `vibeterm
    /// doctor` and Kitestring for Mac's 诊断, where the iPhone's host key page sends the user). The
    /// doctor RPC leaves them out: the phone already holds the pinned key.
    /// `language` words the messages (DX): `vibeterm doctor` passes `HostLanguage.current`, Kitestring
    /// for Mac its own language, the doctor RPC its optional `lang` (Chinese when absent). Check ids,
    /// statuses and values (paths, versions, PIDs, true/false) are never translated.
    /// Build 109 (M5e): 远程查看与操作 as the gate sees it — the App's switch (its marker), whether
    /// its socket answers, the App the gate would open, a listener that failed. The grants belong
    /// to the App and cannot be read from here (the App's own window shows them).
    func desktopCheck(add: (String, String, String, String, String?, [String: String]) -> Void,
                      t: (String, String, String) -> String) {
        let state = paths.state
        let marker = DesktopWake.isMarker(DesktopGate.markerPath(state: state))
        let failed = DesktopWake.isMarker(DesktopGate.listenFailedPath(state: state))
        let answers = DesktopRelay.connect(DesktopGate.socketPath(state: state)).map { close($0); return true } ?? false
        let app = DesktopWake.locatedApp(Installer(home: paths.home))
        let appText = app ?? t("找不到", "not found", "no encontrada")
        if answers {
            add("desktop", "host", "ok", t("远程查看与操作：已开启，Kitestring for Mac 正在服务（屏幕录制与辅助功能的授权见 App 的「远程查看与操作…」窗口）",
                                           "Remote viewing and control: on, Kitestring for Mac is serving it (the Screen Recording and Accessibility grants are shown in the App's “Remote viewing and control…” window)",
                                           "Visualización y control remotos: activados, Kitestring for Mac los sirve (los permisos de Grabación de pantalla y Accesibilidad se ven en la ventana «Visualización y control remotos…» de la app)"),
                "desktop_on", [:])
        } else if failed {
            add("desktop", "host", "warn", t("远程查看与操作：已开启，但 Kitestring for Mac 没能开始监听；在 App 的「远程查看与操作…」窗口点「退出并重新打开」",
                                             "Remote viewing and control: on, but Kitestring for Mac could not start listening; click “Quit and Reopen” in the App's “Remote viewing and control…” window",
                                             "Visualización y control remotos: activados, pero Kitestring for Mac no pudo empezar a escuchar; pulsa «Salir y volver a abrir» en la ventana «Visualización y control remotos…» de la app"),
                "desktop_listener_failed", [:])
        } else if marker {
            add("desktop", "host", app == nil ? "warn" : "info",
                t("远程查看与操作：已开启，Kitestring for Mac 现在没有运行；手机连接时会在后台打开它（\(appText)）",
                  "Remote viewing and control: on, Kitestring for Mac is not running now; a phone's connection opens it in the background (\(appText))",
                  "Visualización y control remotos: activados, Kitestring for Mac no se está ejecutando; la conexión de un teléfono la abre en segundo plano (\(appText))")
                + (app == nil ? t("。找不到可以打开的 App：把 Kitestring 放进「应用程序」再打开一次", ". No App to open: put Kitestring in Applications and open it once", ". No hay app que abrir: pon Kitestring en Aplicaciones y ábrela una vez") : ""),
                app == nil ? "desktop_no_app" : "desktop_not_running", ["app": appText])
        } else {
            add("desktop", "host", "info", t("远程查看与操作：没有开启（在 Kitestring for Mac 的「远程查看与操作…」里打开）",
                                             "Remote viewing and control: off (turn it on in Kitestring for Mac's “Remote viewing and control…”)",
                                             "Visualización y control remotos: desactivados (actívalos en «Visualización y control remotos…» de Kitestring for Mac)"),
                "desktop_off", [:])
        }
    }

    func doctor(port: Int = 22, hostKeys: Bool = false, language: HostLanguage = .zh) -> [[String: Any]] {
        var checks: [[String: Any]] = []
        let t = language.pick
        let sep = t("；", "; ", "; "), comma = t("，", ", ", ", ")
        func add(_ id: String, _ layer: String, _ status: String, _ message: String,
                 code: String? = nil, params: [String: String] = [:]) {
            var check: [String: Any] = ["id": id, "layer": layer, "status": status, "message": message]
            if let code { check["message_code"] = code; check["message_params"] = params }
            checks.append(check)
        }
        func errorText(_ error: HostError) -> String { HostText.error(error, language) }
        add("helper", "host", "ok", "vibe-host \(helperVersion)\(t("，协议 ", ", protocol ", ", protocolo "))\(protocolVersion)")
        let loginRecorded = LoginHealth.terminalRecorded(home: paths.home)
        let job = LoginHealth.inspect(paths.home)
        let loginItems = t("系统设置 › 通用 › 登录项", "System Settings › General › Login Items", "Ajustes del Sistema › General › Ítems de inicio")
        if let path = LoginHealth.nativeRecord(paths.home), job == .absent {
            add("login_item", "host", "info", t("App 上次记录为登录时启动（\(path)）。可在 \(loginItems) 核实。",
                                                "The App last reported Open at Login on (\(path)). Check in \(loginItems).",
                                                "La app indicó que se abría al iniciar sesión (\(path)). Compruébalo en \(loginItems)."),
                code: "login_item_app")
        } else if job != .absent {
            let message: String
            switch job {
            case .active:
                message = t("系统已加载登录脚本，上次退出码为 0。下次登录后的恢复仍需验证。",
                    "The login script is loaded. It last exited with code 0. Recovery at the next login still needs verification.",
                    "El script de inicio está cargado. Su último código de salida fue 0. Falta comprobar la recuperación en el próximo inicio.")
            case .unloaded:
                message = t("登录脚本在本次开机前已安装，目前未加载。请在 \(loginItems) 核实。",
                    "The login script predates this boot but is not loaded. Check \(loginItems).",
                    "El script se instaló antes de este arranque, pero no está cargado. Comprueba \(loginItems).")
            case .disabled:
                message = t("系统已停用登录脚本。请在 \(loginItems) 核实。", "The login script is disabled. Check \(loginItems).",
                    "El sistema ha desactivado el script de inicio. Comprueba \(loginItems).")
            case .noAppRecord:
                message = t("登录脚本已让 App 接管，但没有 App 登录项启用记录。请在 App 菜单和 \(loginItems) 核实。",
                    "The login script defers to the app. No record confirms Open at Login is enabled. Check the app menu and \(loginItems).",
                    "El script cede el control a la app. No consta que se abra al iniciar sesión. Comprueba el menú de la app y \(loginItems).")
            case .delegated:
                message = t("登录脚本会遵循 App 的登录项设置。请在 App 菜单和 \(loginItems) 核实是否启用。",
                    "The login script defers to the app. Verify Open at Login in the app menu and \(loginItems).",
                    "El script respeta el ajuste de la app. Comprueba el inicio en el menú de la app y en \(loginItems).")
            case .pending:
                message = t("已安装登录脚本，系统尚未加载。下次登录后再核实。",
                    "The login script is installed but not loaded. Check after the next login.",
                    "El script de inicio está instalado, pero no cargado. Compruébalo tras el próximo inicio.")
            case .checking:
                message = t("登录脚本正在检查服务，结果尚未确认。", "The login check is still running.", "La comprobación de inicio sigue en curso.")
            case .failed:
                message = t("上次登录检查没有正常结束，请核对服务状态与 kitestring-login.log。",
                    "The last login check failed. Check the service and kitestring-login.log.",
                    "Falló la última comprobación de inicio. Revisa el servicio y kitestring-login.log.")
            default:
                message = t("找到登录脚本，但未确认配置和系统状态。请在 \(loginItems) 核实。",
                    "A login script was found but its configuration or status could not be verified. Check \(loginItems).",
                    "Se encontró un script de inicio, pero no se pudo confirmar su configuración o estado. Comprueba \(loginItems).")
            }
            add("login_item", "host", job.severity, message,
                code: "login_script_" + job.rawValue)
        } else if !loginRecorded, let record = Installer(home: paths.home).appRecord {
            let app = (record.path as NSString).lastPathComponent
            add("login_item", "host", "warn", t("未确认 \(app) 会在登录后启动。请核对 App 菜单里的「登录时启动」和 \(loginItems)。",
                                                "Could not verify that \(app) opens after login. Check Open at Login in its menu and \(loginItems).",
                                                "No se pudo verificar que \(app) se abra al iniciar sesión. Comprueba su menú y \(loginItems)."),
                code: "login_item_app_off")
        } else {
        add("login_item", "host", loginRecorded ? "info" : "warn", loginRecorded
            ? t("安装时已登记登录项；仅检查安装标记，未查询系统当前状态（避免自动化授权弹窗）。可在 \(loginItems) 确认。",
                "A login item was registered at install; only the install marker is checked, not the system's current state (to avoid an automation prompt). Check in \(loginItems).",
                "Se registró un ítem de inicio al instalar; solo se comprueba la marca de instalación, no el estado actual del sistema (para evitar un aviso de automatización). Compruébalo en \(loginItems).")
            : t("没有可用的登录项安装记录；可在 Mac 终端手动运行 vibeterm start。若需要自动启动，请重新安装并在 \(loginItems) 确认。",
                "No usable login item record; run vibeterm start in a Mac terminal. To start automatically, reinstall and check in \(loginItems).",
                "No hay un registro de ítem de inicio utilizable; ejecuta vibeterm start en un terminal del Mac. Para que arranque solo, reinstala y compruébalo en \(loginItems)."),
            code: loginRecorded ? "login_item_recorded" : "login_item_missing",
            params: loginRecorded ? [:] : ["command": "vibeterm start"])
        }
        desktopCheck(add: { add($0, $1, $2, $3, code: $4, params: $5) }, t: t)
        var st = stat()
        if stat(paths.state, &st) == 0 {
            let mode = st.st_mode & 0o777
            add("state_dir", "host", mode == 0o700 ? "ok" : "warn", t("状态目录权限：", "State folder permissions: ", "Permisos de la carpeta de estado: ") + String(mode, radix: 8))
        } else { add("state_dir", "host", "info", t("状态目录尚不存在", "The state folder does not exist yet", "La carpeta de estado aún no existe")) }
        if let bin = paths.tmux, let r = try? command(bin, ["-V"], timeout: 5), r.code == 0 {
            var text = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
            let server = tmux.serverVersionText()
            // The running server decides behaviour; it can differ from the binary after an upgrade.
            if let server, "tmux " + server != text { text += sep + t("会话服务运行的是 tmux ", "the session service runs tmux ", "el servicio de sesiones usa tmux ") + server }
            let tooOld = (server.flatMap(parseTmuxVersion) ?? parseTmuxVersion(text)).map { $0.0 < minimumTmuxVersion.0 || ($0.0 == minimumTmuxVersion.0 && $0.1 < minimumTmuxVersion.1) } ?? false
            let need = "\(minimumTmuxVersion.0).\(minimumTmuxVersion.1)+"
            add("tmux", "host", tooOld ? "fail" : "ok", "\(bin)\(t("：", ": ", ": "))\(text)\(tooOld ? sep + t("版本过旧，需要 \(need)（更新 tmux 后重启会话服务）", "too old, \(need) is needed (restart the session service after updating tmux)", "versión demasiado antigua, se necesita \(need) (reinicia el servicio de sesiones tras actualizar tmux)") : "")")
        } else { add("tmux", "host", "fail", t("找不到可执行的 tmux；请打开 Kitestring for Mac 完成安装或更新（命令行安装：用 Homebrew 装 tmux）",
                                               "No usable tmux found; open Kitestring for Mac to finish installing or updating (command line install: install tmux with Homebrew)",
                                               "No se encontró un tmux utilizable; abre Kitestring for Mac para terminar la instalación o actualización (instalación por línea de comandos: instala tmux con Homebrew)")) }
        do {
            if let store = try state.inspect() {
                let orphans = Reaper.orphans(known: Set(store.sessions.map(\.id)))
                let pids = orphans.prefix(8).map { String($0.pid) }.joined(separator: " ")
                add("orphans", "host", orphans.isEmpty ? "ok" : "warn", orphans.isEmpty
                    ? t("没有已结束会话遗留的进程", "No processes left over from ended sessions", "No quedan procesos de sesiones terminadas")
                    : orphans.count == 1
                    ? t("有 1 个进程来自已结束的会话（PID \(pids)）；可在 Mac 上用 kill 结束",
                        "1 process comes from an ended session (PID \(pids)); end it on the Mac with kill",
                        "1 proceso viene de una sesión terminada (PID \(pids)); termínalo en el Mac con kill")
                    : t("有 \(orphans.count) 个进程来自已结束的会话（PID \(pids)）；可在 Mac 上用 kill 结束",
                        "\(orphans.count) processes come from ended sessions (PID \(pids)); end them on the Mac with kill",
                        "\(orphans.count) procesos vienen de sesiones terminadas (PID \(pids)); termínalos en el Mac con kill"))
            }
        } catch {
            add("state", "host", "fail", (error as? HostError).map(errorText) ?? t("无法读取会话状态文件", "The session state file could not be read", "No se pudo leer el archivo de estado de las sesiones"))
        }
        if let error = Inbox.inspectionError(root: Inbox.root(paths)) {
            add("inbox", "host", "fail", errorText(error))
        }
        let probe = probeServer()
        let scroll = probe.error == nil ? nativeScrollStatus() : (ready: false, marker: false)
        add("tmux_conf", "host", FileManager.default.fileExists(atPath: paths.config) ? (scroll.marker ? "ok" : "info") : "fail",
            t("tmux 配置：", "tmux settings: ", "Configuración de tmux: ") + paths.config + (scroll.marker ? "" : sep + t(
                "没有版本标记（@vibeterm-config），按旧方式逐条核对快捷键；更新 Kitestring for Mac 后重启会话服务即可",
                "no version marker (@vibeterm-config), key bindings checked one by one the old way; update Kitestring for Mac and restart the session service",
                "sin marca de versión (@vibeterm-config), se comprueban los atajos uno a uno como antes; actualiza Kitestring for Mac y reinicia el servicio de sesiones")))
        let diagnosis = state.diagnose()
        if diagnosis.readOnly || diagnosis.backups > 0 {
            add("state_backups", "host", diagnosis.readOnly ? "warn" : "ok", diagnosis.readOnly
                ? (diagnosis.error.map(errorText) ?? t("会话状态只读", "The session state is read-only", "El estado de las sesiones es de solo lectura"))
                : t("会话状态备份 \(diagnosis.backups) 份（\(state.backupDir)）；损坏时 vibeterm repair 从最新的好备份恢复",
                    diagnosis.backups == 1
                        ? "1 session state backup (\(state.backupDir)); if the state is damaged, vibeterm repair restores it from this backup"
                        : "\(diagnosis.backups) session state backups (\(state.backupDir)); if it is damaged, vibeterm repair restores the newest good one",
                    diagnosis.backups == 1
                        ? "1 copia del estado de las sesiones (\(state.backupDir)); si el estado se daña, vibeterm repair lo restaura desde esta copia"
                        : "\(diagnosis.backups) copias del estado de las sesiones (\(state.backupDir)); si se daña, vibeterm repair restaura la copia buena más reciente"))
        }
        let hooks = HookConfiguration(paths: paths)
        let slow = SlowLog.summary(paths)
        if slow.entries > 0 {
            let worst = slow.slowest.map { "\($0.op) \($0.ms) ms" } ?? "—"
            add("slow_rpc", "host", "info", t("慢请求记录 \(slow.entries) 条（\(SlowLog.file(paths))）；最近 24 小时最慢：\(worst)",
                slow.entries == 1 ? "1 slow-request entry (\(SlowLog.file(paths))); slowest in the last 24 h: \(worst)"
                                  : "\(slow.entries) slow-request entries (\(SlowLog.file(paths))); slowest in the last 24 h: \(worst)",
                slow.entries == 1 ? "1 solicitud lenta registrada (\(SlowLog.file(paths))); la más lenta en 24 h: \(worst)"
                                  : "\(slow.entries) solicitudes lentas registradas (\(SlowLog.file(paths))); la más lenta en 24 h: \(worst)"))
        }
        if let reason = hooks.claudeBlocked {
            add("claude_hooks", "cli", "warn", reason == "disabled_by_policy"
                ? t("Claude Code 的组织托管设置关闭了 hooks（disableAllHooks 或 allowManagedHooksOnly）：手机上看不到 Claude 会话的“等待中/已完成”状态",
                    "Claude Code's managed settings turn hooks off (disableAllHooks or allowManagedHooksOnly): the phone cannot show Claude sessions as waiting or done",
                    "La configuración gestionada de Claude Code desactiva los hooks (disableAllHooks o allowManagedHooksOnly): el teléfono no puede mostrar las sesiones de Claude como en espera o terminadas")
                : t("Claude Code 的设置里有 disableAllHooks：手机上看不到 Claude 会话的“等待中/已完成”状态；去掉该设置后新建会话即可",
                    "Claude Code's settings contain disableAllHooks: the phone cannot show Claude sessions as waiting or done; remove it and start a new session",
                    "La configuración de Claude Code contiene disableAllHooks: el teléfono no puede mostrar las sesiones de Claude como en espera o terminadas; quítalo y abre una sesión nueva"),
                code: "claude_hooks_" + reason)
        }
        let server = serverInfo(probe: probe)
        let origin = server["origin"] as? String ?? "unknown"
        let running = server["running"] as? Bool == true
        let originStatus = probe.error != nil ? "warn" : (!running ? "info" : (origin == "local-terminal" ? "ok" : "warn"))
        let originAdvice = t("Claude Code 可能读不到登录钥匙串中的凭证；请在 Mac 上关闭全部受管会话后运行 vibeterm stop-server && vibeterm start",
                             "Claude Code may not read its credentials from the login keychain; on the Mac, close every managed session, then run vibeterm stop-server && vibeterm start",
                             "Puede que Claude Code no lea sus credenciales del llavero de inicio de sesión; en el Mac, cierra todas las sesiones gestionadas y ejecuta vibeterm stop-server && vibeterm start")
        if probe.status == "stopped" && ServiceStart.stoppedByOwner(state: paths.state) {
            if ServiceStart.stoppedForRemoval(state: paths.state) {
                add("server_origin", "host", "warn",
                    t("卸载还未完成，已暂停自动启动。请重试卸载或重新安装助手。",
                      "Uninstall is incomplete. Automatic startup is paused. Retry the uninstall or reinstall the helper.",
                      "Desinstalación incompleta. Se ha pausado el inicio automático. Repite la desinstalación o reinstala el asistente."))
            } else if ServiceStart.stopDate(state: paths.state) == nil {
                add("server_origin", "host", "warn",
                    t("会话服务未运行，停止记录异常。自动启动已暂停，请在 Mac 上核实。",
                      "The service is stopped. Automatic startup is paused because the stop record could not be verified. Check on the Mac.",
                      "El servicio está detenido. El inicio automático se ha pausado porque no se pudo verificar el registro de parada. Compruébalo en el Mac."))
            } else {
                add("server_origin", "host", "info",
                t("会话服务已按你的要求停止，登录后也会保持停止。要恢复，请点「启动服务」或在 Mac 终端运行 vibeterm start。",
                  "You stopped the session service. It stays stopped after login. Use Start Service or run vibeterm start in a Mac terminal to resume.",
                  "Detuviste el servicio de sesiones. Seguirá detenido al iniciar sesión. Pulsa Iniciar servicio o ejecuta vibeterm start en un terminal del Mac para reanudarlo."))
            }
        } else {
            add("server_origin", "host", originStatus,
                running ? "server origin=\(origin)\(t("。", ". ", ". "))\(["ssh-direct", "unknown"].contains(origin) ? originAdvice : "")"
                        : (probe.error.map(errorText) ?? t("受管 tmux server 未运行；请在 Mac 终端运行 vibeterm start",
                                                           "The managed tmux server is not running; run vibeterm start in a Mac terminal",
                                                           "El servidor tmux gestionado no está en marcha; ejecuta vibeterm start en un terminal del Mac")))
        }
        let recheck = t("锁屏后结果需实机复核", "recheck on the Mac itself with the screen locked", "vuelve a comprobarlo en el propio Mac con la pantalla bloqueada")
        let unknown = t("未知", "unknown", "desconocido")
        if running {
            let claude = probeAgentAuth("claude"), codex = probeAgentAuth("codex")
            func label(_ value: Bool?) -> String { value.map { $0 ? "true" : "false" } ?? unknown }
            let gui = ToolBoard(home: paths.home).agentSample()
            var conflicts: [String] = []
            func checked(_ agent: String, _ value: Bool?) -> Bool? {
                guard let value, let desktop = gui.confirmed(agent), value != desktop else { return value }
                conflicts.append("\(agent) \(label(value)) / \(label(desktop))")
                return nil
            }
            let cl = checked("claude", claude), cx = checked("codex", codex)
            let status = !conflicts.isEmpty || cl == false || cx == false ? "warn" :
                (cl == true && cx == true ? "ok" : "info")
            let mismatch = conflicts.isEmpty ? "" : t("受管会话与近期桌面检查结果不同（会话 / 桌面）",
                "Session and recent desktop checks differ (session / desktop)",
                "La sesión y el escritorio difieren (sesión / escritorio)") + " " + conflicts.joined(separator: comma) + sep
            add("agent_auth", "cli", status,
                t("Claude Code 已登录=\(label(cl))，Codex 已登录=\(label(cx))。在受管会话环境中检查。",
                  "Claude Code logged in=\(label(cl)), Codex logged in=\(label(cx)). Checked in the managed session environment. ",
                  "Claude Code con sesión=\(label(cl)), Codex con sesión=\(label(cx)). Comprobado en el entorno de la sesión gestionada. ") + mismatch + recheck)
            let tcc = tccProbe()
            let labels = ["Documents", "Desktop", "Downloads"]
            let values = labels.map { "\($0)=\(tcc[$0]?.rawValue ?? "timeout")" }.joined(separator: comma)
            let timedOut = tcc.values.contains(.timeout)
            let accessible = labels.allSatisfy { tcc[$0] == .accessible }
            add("tcc_probe", "host", accessible ? "ok" : "warn",
                t("受管 server 中目录可列状态：", "Folders listable in the managed server: ", "Carpetas que se pueden listar en el servidor gestionado: ") + values
                + t("。", ". ", ". ") + (timedOut ? t("超时可能在等待 Mac 屏幕上的隐私授权弹窗", "The check may have timed out while waiting for you to respond to a privacy permission dialog on the Mac.",
                                       "La comprobación puede haber agotado el tiempo de espera mientras esperaba tu respuesta a un permiso de privacidad en el Mac.") : ""))
        } else {
            add("agent_auth", "cli", "info", t("未确认会话服务可用，未检查工具登录状态；", "The session service is not confirmed, so the tools' login was not checked; ", "No se confirmó el servicio de sesiones, así que no se comprobó la sesión de las herramientas; ") + recheck)
        }
        let availabilityAll = agentAvailabilityAll(fresh: true)
        for agent in ["claude", "codex"] {
            let availability = availabilityAll[agent] ?? AgentAvailability(via: nil)
            add(agent, "cli", availability.found ? "ok" : "warn", "\(agent)\(t("：", ": ", ": "))\(availability.via.map { t("通过 \($0) shell 可见", "visible through the \($0) shell", "visible a través del shell \($0)") } ?? t("登录及交互 shell 均不可见或检查超时", "not visible in the login or interactive shell, or the check timed out", "no visible en el shell de inicio de sesión ni en el interactivo, o la comprobación agotó el tiempo"))")
            if ProcessInfo.processInfo.environment["VIBETERM_AGENT_OVERRIDE_" + agent] != nil {
                add("agent_override_\(agent)", "host", "warn", t("测试用 agent 覆盖已设置", "A test agent override is set", "Hay una sustitución de agente de prueba"))
            }
        }
        add("ssh_session", "host", "info", ProcessInfo.processInfo.environment["SSH_CONNECTION"] == nil
            ? t("当前不是 SSH 会话", "This is not an SSH session", "Esta no es una sesión SSH")
            : t("当前是 SSH 会话", "This is an SSH session", "Esta es una sesión SSH"))
        let keychain = paths.home + "/Library/Keychains/login.keychain-db"
        let kr = try? command("/usr/bin/security", ["show-keychain-info", keychain], timeout: 5)
        let krOK = kr?.code == 0
        add("keychain", "cli", krOK ? "ok" : "warn",
            t("仅检查 show-keychain-info 返回码（\(krOK ? "成功" : "失败")）；锁屏或 SSH 安全会话下 Claude Code 能否读取其凭证须实机验证",
              "Only the show-keychain-info exit code is checked (\(krOK ? "succeeded" : "failed")); whether Claude Code can read its credentials with the screen locked or in an SSH security session must be checked on the Mac itself",
              "Solo se comprueba el código de salida de show-keychain-info (\(krOK ? "correcto" : "fallido")); si Claude Code puede leer sus credenciales con la pantalla bloqueada o en una sesión de seguridad SSH debe comprobarse en el propio Mac"))
        if let power = try? command("/usr/bin/pmset", ["-g"], timeout: 5), power.code == 0 {
            let p = PowerObservation(power.out)
            func flag(_ value: Int?) -> String { value == 1 ? t("开", "on", "sí") : value == 0 ? t("关", "off", "no") : unknown }
            let sleep = p.sleep.map { $0 == 0 ? t("从不", "never", "nunca") : "\($0) min" } ?? unknown
            add("power", "host", p.risk ? "warn" : "info",
                t("系统睡眠 \(sleep)，断电恢复后自动开机 \(flag(p.restart))，网络唤醒 \(flag(p.wake))。开机后仍需完成系统登录。",
                  "System sleep \(sleep), automatic restart after power failure \(flag(p.restart)), network wake \(flag(p.wake)). Login is still required after startup.",
                  "Reposo del sistema \(sleep), reinicio tras corte eléctrico \(flag(p.restart)), activación por red \(flag(p.wake)). Tras arrancar hay que iniciar sesión."))
        } else { add("power", "host", "info", t("无法读取电源设置", "The power settings could not be read", "No se pudo leer la configuración de energía")) }
        if port == 22 {
            let ssh = remoteLoginStatus()
            add("remote_login", "host", ssh == .on ? "ok" : "warn", ssh == .on
                ? t("系统已加载远程登录，并允许当前用户。仍需从另一台设备验证连接。",
                    "Remote Login is loaded and allows this user. A connection from another device still needs verification.",
                    "La sesión remota está cargada y permite este usuario. Falta probar la conexión desde otro dispositivo.")
                : CLIText.Pair.remoteLoginReason(ssh, language))
        } else {
            let nc = try? command("/usr/bin/nc", ["-G", "2", "-z", "127.0.0.1", String(port)], timeout: 5)
            add("remote_login", "host", nc?.code == 0 ? "info" : "warn", nc?.code == 0
                ? t("本机端口 \(port) 有应答，尚未验证 SSH 登录。", "Local port \(port) responds. SSH login is unverified.",
                    "El puerto local \(port) responde. No se verificó el acceso SSH.")
                : t("未确认本机端口可连接", "Couldn’t confirm that the local port accepts connections.", "No se pudo confirmar que el puerto local acepte conexiones."))
        }
        if hostKeys {
            let keys = hostKeyFingerprints()
            add("host_key", "host", keys.isEmpty ? "warn" : "info", keys.isEmpty
                ? t("读不到 SSH 主机公钥（/etc/ssh/ssh_host_*_key.pub）；打开「远程登录」后再检查",
                    "The SSH host public keys cannot be read (/etc/ssh/ssh_host_*_key.pub); turn on Remote Login and check again",
                    "No se pueden leer las claves públicas SSH del host (/etc/ssh/ssh_host_*_key.pub); activa Sesión remota y vuelve a comprobarlo")
                : t("SSH 主机密钥指纹（与 iPhone 首次连接时显示的比对）：", "SSH host key fingerprints (compare with what the iPhone shows on its first connection): ",
                    "Huellas de la clave SSH del host (compáralas con las que muestra el iPhone en su primera conexión): ")
                  + keys.map { "\($0.type) \($0.fingerprint)" }.joined(separator: sep))
        }
        let netstat = try? command("/usr/sbin/netstat", ["-anv", "-p", "tcp"], timeout: 5)
        let selfCheck = t("请自行核查公网暴露", "check yourself whether it is reachable from the internet", "comprueba tú mismo si es accesible desde internet")
        if let netstat, netstat.code == 0 {
            let listeners = sshListeners(netstat.out, port: port)
            let wildcard = listeners.contains { $0 == "*.\(port)" || $0 == "0.0.0.0.\(port)" || $0 == "::.\(port)" || $0 == "[::].\(port)" }
            let status = wildcard || listeners.isEmpty ? "warn" : "info"
            let yes = t("是", "yes", "sí"), no = t("否", "no", "no")
            add("sshd_exposure", "host", status,
                t("SSH 监听地址：", "SSH listening addresses: ", "Direcciones de escucha SSH: ") + (listeners.isEmpty ? t("未发现", "none found", "ninguna") : listeners.joined(separator: ", "))
                + sep + t("通配地址=", "wildcard=", "comodín=") + (wildcard ? yes : no) + t("。", ". ", ". ")
                + (wildcard ? t("通配地址监听所有接口，可能包含公网 IPv6；", "a wildcard address listens on every interface, possibly a public IPv6 one; ", "una dirección comodín escucha en todas las interfaces, quizá una IPv6 pública; ") : "")
                + selfCheck)
        } else { add("sshd_exposure", "host", "warn", t("无法读取端口 \(port) 的监听地址；", "The listening addresses of port \(port) could not be read; ", "No se pudieron leer las direcciones de escucha del puerto \(port); ") + selfCheck) }
        let bundle = tailscaleBundleID() ?? unknown
        let guiHint = t("请在官方 Tailscale 图形界面检查同一 Tailnet、设备已连接、允许入站连接且未开启 shields up",
                        "in the official Tailscale app, check the same tailnet, that the device is connected, incoming connections are allowed and Shields Up is off",
                        "en la app oficial de Tailscale, comprueba que es la misma tailnet, que el dispositivo está conectado, que se permiten conexiones entrantes y que Shields Up está desactivado")
        if let ts = tailscaleExecutable(), let result = try? command(ts, ["status", "--json"], timeout: 5), result.code == 0,
           let data = result.out.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let backend = obj["BackendState"] as? String ?? unknown
            let selfInfo = obj["Self"] as? [String: Any] ?? [:]
            var shields = unknown, exitNode = unknown
            if let prefs = try? command(ts, ["debug", "prefs"], timeout: 5), prefs.code == 0,
               let data = prefs.out.data(using: .utf8),
               let p = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let value = p["ShieldsUp"] as? Bool { shields = String(value) }
                if let value = p["ExitNodeID"] as? String { exitNode = String(!value.isEmpty) }
            }
            add("tailscale", "host", "info", ["CLI=\(ts)", "CFBundleIdentifier=\(bundle)", "BackendState=\(backend)", "Self.Online=\(selfInfo["Online"] as? Bool == true)",
                                              "ShieldsUp=\(shields)", t("使用 Exit Node=", "Exit Node in use=", "Exit Node en uso=") + exitNode].joined(separator: comma))
            // 0.12.0: a structured verdict for an installing agent (the status stays info: the
            // line is a report, not a judgement): logged in, running and online.
            checks[checks.count - 1]["ready"] = backend == "Running" && selfInfo["Online"] as? Bool == true
        } else if let ts = tailscaleExecutable() {
            add("tailscale", "host", "warn", "CLI=\(ts)\(comma)CFBundleIdentifier=\(bundle)\(comma)" + t("5 秒内无法读取状态", "the status could not be read within 5 seconds", "no se pudo leer el estado en 5 segundos") + sep + guiHint)
        } else { add("tailscale", "host", "info", t("未找到可用的 Tailscale CLI", "No usable Tailscale CLI found", "No se encontró una CLI de Tailscale utilizable") + "\(comma)CFBundleIdentifier=\(bundle)" + sep + guiHint) }
        let lines = ((try? String(contentsOfFile: paths.authorizedKeys, encoding: .utf8))?.split(separator: "\n") ?? [])
            .compactMap { AuthorizedKeyLine.parse(String($0)) }.filter { $0.vibetermLabel != nil && $0.vibetermLabel != "pairing" }
        // Labels and whether each key is limited to the tailnet; never the key itself.
        let limited = t("限 Tailscale 地址", "Tailscale addresses only", "solo direcciones de Tailscale")
        let unlimited = t("未限来源地址", "any source address", "cualquier dirección de origen")
        let detail = lines.map { "\($0.vibetermLabel ?? "?")\(t("（", " (", " ("))\($0.hasFrom ? limited : unlimited)\(t("）", ")", ")"))" }.joined(separator: comma)
        add("authorized_keys", "host", lines.isEmpty || lines.contains { !$0.hasFrom } ? "info" : "ok",
            t("VibeTerm 专用公钥行数：", "VibeTerm key lines: ", "Líneas de claves de VibeTerm: ") + "\(lines.count)" + (detail.isEmpty ? "" : t("：", ": ", ": ") + detail)
            + (lines.contains { !$0.hasFrom } ? t("。未限来源的密钥可从任何网络登录；重新配对（vibeterm pair）的密钥只接受 Tailscale 地址",
                                                  ". A key without a source limit can log in from any network; a key from pairing again (vibeterm pair) accepts Tailscale addresses only",
                                                  ". Una clave sin límite de origen puede iniciar sesión desde cualquier red; una clave de una nueva vinculación (vibeterm pair) solo acepta direcciones de Tailscale") : ""))
        return checks
    }

    /// authorized_keys edits are read–modify–write; one lock serializes them across processes
    /// (phone pairing redeem, `vibeterm pair` cleanup, local authorize/deauthorize).
    func withKeysLock<T>(_ body: () throws -> T) throws -> T {
        try makeDir(paths.state)
        let fd = open(paths.state + "/keys.lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw HostError("internal", "无法打开授权文件锁") }
        defer { _ = flock(fd, LOCK_UN); _ = close(fd) }
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if (errno != EWOULDBLOCK && errno != EINTR) || ProcessInfo.processInfo.systemUptime >= deadline {
                throw HostError("lock_timeout", "等待授权文件锁超时")
            }
            usleep(20_000)
        }
        return try body()
    }
    /// A symlinked authorized_keys (dotfile managers) is edited in place, not replaced by a file.
    private var keysFile: String { URL(fileURLWithPath: paths.authorizedKeys).resolvingSymlinksInPath().path }

    /// Only ENOENT means an empty authorized_keys. Treating permission/I/O failures as empty
    /// could replace unrelated keys, or make uninstall falsely report successful revocation.
    private func readAuthorized() throws -> Data? {
        do { return try Data(contentsOf: URL(fileURLWithPath: keysFile)) }
        catch {
            let failure = error as NSError
            if failure.domain == NSCocoaErrorDomain && failure.code == NSFileReadNoSuchFileError { return nil }
            throw HostError("internal", "无法读取授权文件，请在 Mac 上检查文件权限", "host")
        }
    }

    func authorize(_ key: String, label: String) throws {
        try withKeysLock { try authorizeUnlocked(key, label: label) }
    }
    func deauthorize(label: String?) throws {
        try withKeysLock { try deauthorizeUnlocked(label: label) }
    }
    /// A single-use pairing key: may only run `pair-redeem`, and sshd itself refuses it after `expiry`.
    func authorizePairingKey(_ keyBase64: String, expiry: Date) throws {
        try withKeysLock {
            try deauthorizeUnlocked(label: "pairing")
            // Seconds and UTC ("Z"): minute truncation expired the key up to 59 s early, and a
            // local-time string depends on this process's TZ rather than sshd's.
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC"); f.dateFormat = "yyyyMMddHHmmss"
            let old = (try readAuthorized()) ?? Data()
            try makeDir((paths.authorizedKeys as NSString).deletingLastPathComponent)
            try appendAuthorized(options: "restrict,expiry-time=\"\(f.string(from: expiry))Z\"", command: "pair-redeem", after: "," + tailnetFromOption,
                                 keyBase64: keyBase64, label: "pairing", old: old)
        }
    }
    /// `tailnetOnly`: the line also carries `from=` (S-1): phone keys from pairing. A key added on
    /// the Mac itself (`vibeterm authorize`, the second-Mac setup) keeps working from anywhere.
    func authorizeUnlocked(_ key: String, label: String, tailnetOnly: Bool = false) throws {
        guard label.range(of: #"^[A-Za-z0-9_-]{1,64}$"#, options: .regularExpression) != nil else { throw HostError("bad_request", "标签格式错误") }
        guard !key.contains("\n"), !key.contains("\r") else { throw HostError("bad_request", "公钥不能含换行") }
        let words = key.split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.count >= 2, words[0] == "ssh-ed25519",
              let decoded = Data(base64Encoded: words[1]), decoded.count == 51 else { throw HostError("bad_request", "仅支持有效的 ssh-ed25519 公钥") }
        let prefix = Data([0,0,0,11]) + Data("ssh-ed25519".utf8) + Data([0,0,0,32])
        guard decoded.starts(with: prefix) else { throw HostError("bad_request", "公钥编码格式错误") }
        let dir = (paths.authorizedKeys as NSString).deletingLastPathComponent
        try makeDir(dir)
        let old = (try readAuthorized()) ?? Data()
        let oldText = String(decoding: old, as: UTF8.self)
        for existing in oldText.split(separator: "\n") {
            let raw = String(existing)
            let parsed = AuthorizedKeyLine.parse(raw)
            // A line sshd would not parse is still checked for the key, as before.
            let sameKey = parsed.map { $0.keyType == "ssh-ed25519" && $0.key == words[1] }
                ?? raw.split(whereSeparator: \.isWhitespace).map(String.init).contains(words[1])
            guard sameKey else { continue }
            // Already ours only if it carries our restrictions and forced gate — a comment that merely
            // mentions "vibeterm:" on an unrestricted line must not count as authorized.
            if let parsed, parsed.has("pty"), parsed.forcedGate == "ssh-gate", parsed.vibetermLabel != nil { return }
            throw HostError("bad_request", "此公钥已有非受限授权；请另生成专用密钥")
        }
        try appendAuthorized(options: "restrict,pty", command: "ssh-gate", after: tailnetOnly ? "," + tailnetFromOption : "",
                             keyBase64: words[1], label: label, old: old)
    }
    /// `after`: options after the forced command (`,from="…"`), so the line still starts the way
    /// earlier helpers' lines do.
    private func appendAuthorized(options: String, command: String, after: String = "", keyBase64: String, label: String, old: Data) throws {
        guard !paths.home.contains("\""), !paths.home.contains("\\"), !paths.home.contains("\n") else { throw HostError("bad_request", "HOME 路径不适合 SSH forced command") }
        // sshd hands the command to the user's shell: one quoted word, so a HOME with spaces or
        // `$` stays one path (M5). Inside command="…" only \" would be special; HOME has none.
        let forced = shellQuoted(paths.home + "/.local/share/vibeterm/bin/vibe-host") + " " + command
        let line = "\(options),command=\"\(forced)\"\(after) ssh-ed25519 \(keyBase64) vibeterm:\(label)\n"
        var data = old
        if !data.isEmpty && data.last != 10 { data.append(10) }
        data.append(Data(line.utf8))
        try backupAuthorized(old)
        try atomicWrite(data, to: keysFile)
        _ = chmod(keysFile, 0o600)
    }
    func deauthorizeUnlocked(label: String?) throws {
        if let label, label.range(of: #"^[A-Za-z0-9_-]{1,64}$"#, options: .regularExpression) == nil { throw HostError("bad_request", "标签格式错误") }
        guard let old = try readAuthorized() else { return }
        let lines = old.split(separator: 10, omittingEmptySubsequences: false)
        let kept = lines.filter { bytes in
            guard let marker = AuthorizedKeyLine.parse(String(decoding: bytes, as: UTF8.self))?.vibetermLabel else { return true }
            return label.map { marker != $0 } ?? false
        }
        var new = Data()
        for (index, line) in kept.enumerated() {
            if index > 0 { new.append(10) }
            new.append(contentsOf: line)
        }
        guard new != old else { return }
        try backupAuthorized(old)
        try atomicWrite(new, to: keysFile)
        _ = chmod(keysFile, 0o600)
    }
    private func backupAuthorized(_ data: Data) throws {
        let dir = paths.home + "/.local/share/vibeterm/backup"
        try makeDir(dir)
        let filename = dir + "/authorized_keys-" + String(Int(Date().timeIntervalSince1970)) + "-" + uuid()
        try atomicWrite(data, to: filename)
    }
}
