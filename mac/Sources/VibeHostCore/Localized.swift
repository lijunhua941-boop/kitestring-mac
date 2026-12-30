import Foundation

/// The command line's language for errors and install notices (helper 0.11.1, D4 B1): Chinese,
/// English or Spanish, from `VIBETERM_LANG`, else `LC_ALL`, `LC_MESSAGES`, `LANG` (the first one
/// set); anything else, or nothing set, is English. `C` / `POSIX` count as set (0.14.0): `LC_ALL=C`
/// is English even with `LANG=zh_CN.UTF-8`, as POSIX has it. Kitestring for Mac does not use this for errors:
/// it words every error itself from its string catalog, by `hostErrorCode` and `hostErrorDetail`;
/// its diagnostics window passes `HostLanguage.app` to `KiteHelper.diagnostics`.
public enum HostLanguage: String, Sendable {
    case zh, en, es

    public static func from(_ value: String?) -> HostLanguage {
        let v = (value ?? "").lowercased()
        if v.hasPrefix("zh") { return .zh }
        if v.hasPrefix("es") { return .es }
        return .en
    }
    public static var current: HostLanguage {
        let env = ProcessInfo.processInfo.environment
        for key in ["VIBETERM_LANG", "LC_ALL", "LC_MESSAGES", "LANG"] {
            if let value = env[key], !value.isEmpty { return from(value) }
        }
        return .en
    }
    /// `VIBETERM_LANG` alone, when set: what an installing agent asks `doctor --json` for (0.14.0);
    /// the shell's own locale does not change JSON an agent reads.
    public static var requested: HostLanguage? {
        guard let value = ProcessInfo.processInfo.environment["VIBETERM_LANG"], !value.isEmpty else { return nil }
        return from(value)
    }
    /// One of three wordings by language (`vibeterm doctor`, DX).
    public func pick(_ zh: String, _ en: String, _ es: String) -> String {
        switch self {
        case .zh: return zh
        case .en: return en
        case .es: return es
        }
    }
    /// The doctor RPC's optional `lang` (DL, `doctor_lang`): `zh-Hans`, `en` or `es` (a region or
    /// script after `-`/`_` is ignored); missing or anything else keeps Chinese, as before `lang`.
    public static func rpc(_ value: String?) -> HostLanguage {
        let base = (value ?? "").lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
        switch base {
        case "en": return .en
        case "es": return .es
        default: return .zh
        }
    }
    /// As the App names it (`lang` of the RPC envelope, a session's VIBETERM_LANG).
    public var code: String { self == .zh ? "zh-Hans" : rawValue }
    /// The language word after `attach-id <uuid>` (0.14.0, `attach_lang`): exactly one of the App's
    /// three codes, nothing looser (it comes through the SSH gate).
    public static func exact(_ value: String) -> HostLanguage? {
        switch value {
        case "zh-Hans": return .zh
        case "en": return .en
        case "es": return .es
        default: return nil
        }
    }
    /// Kitestring for Mac's language: the first of the App's localizations the system prefers.
    public static var app: HostLanguage { from(Bundle.main.preferredLocalizations.first) }
}

/// English and Spanish wording of the errors a person meets on the command line and in the App's
/// install/uninstall/pairing paths. Chinese keeps each error's own message (it names more detail);
/// an error with no entry here keeps its message in every language.
enum HostText {
    /// code → (English, Spanish). `%@` is the error's detail, when it has one.
    static let errors: [String: (String, String)] = [
        "foreign_file": ("Not touched because it was not installed by Kitestring or VibeTerm: %@",
                         "No se modificó porque no lo instaló Kitestring ni VibeTerm: %@"),
        "install_failed": ("The helper could not be installed: %@", "No se pudo instalar el asistente: %@"),
        "install_source": ("The installer is incomplete: %@", "El instalador está incompleto: %@"),
        "install_busy": ("Another install or uninstall is running; try again when it has finished.",
                         "Hay otra instalación o desinstalación en curso; inténtalo cuando termine."),
        "uninstall_incomplete": ("Uninstall is incomplete. Retry it or repair the helper.",
                                 "La desinstalación está incompleta. Reinténtala o repara el asistente."),
        "uninstall_unconfirmed": ("Uninstall cancelled: the state of the sessions could not be confirmed.",
                                  "Desinstalación cancelada: no se pudo confirmar el estado de las sesiones."),
        "uninstall_failed": ("Uninstall cancelled: %@. The helper, its settings and the sessions were kept; try again later.",
                             "Desinstalación cancelada: %@. Se conservaron el asistente, su configuración y las sesiones; inténtalo más tarde."),
        "sessions_running": ("Sessions are still running: %@. Close them first.",
                             "Aún hay sesiones en marcha: %@. Ciérralas primero."),
        "tmux_failed": ("The session service did not respond.", "El servicio de sesiones no respondió."),
        "tmux_missing": ("tmux was not found.", "No se encontró tmux."),
        "tmux_too_old": ("This tmux is too old for the helper.", "Este tmux es demasiado antiguo para el asistente."),
        "lock_timeout": ("The helper is busy; try again in a moment.", "El asistente está ocupado; inténtalo de nuevo en un momento."),
        "server_not_running": ("The session service on the Mac is not running.", "El servicio de sesiones del Mac no está en marcha."),
        "tailscale": ("No Tailscale address on this Mac: open Tailscale and log in.",
                      "Este Mac no tiene dirección de Tailscale: abre Tailscale e inicia sesión."),
        "remote_login": ("Remote Login is not available: %@", "Sesión remota no disponible: %@"),
        "pairing_busy": ("Another pairing is in progress; finish or cancel it first.",
                         "Hay otra vinculación en curso; termínala o cancélala primero."),
        "pairing_expired": ("The pairing code has expired.", "El código de vinculación ha caducado."),
        "pairing_invalid": ("The pairing code is not valid.", "El código de vinculación no es válido."),
        "permission_denied": ("Permission denied: %@", "Permiso denegado: %@"),
        "state_corrupt": ("The helper's state file is damaged.", "El archivo de estado del asistente está dañado."),
        "state_newer": ("The helper's state was written by a newer version.", "El estado del asistente lo escribió una versión más nueva."),
        "session_not_found": ("No such session.", "No existe esa sesión."),
        "session_gone": ("The session has ended.", "La sesión ha terminado."),
    ]
    /// What `remote_login` carries as its detail.
    static let remoteLoginReasons: [String: (String, String, String)] = [
        "unconfirmed": ("无法确认系统远程登录或当前用户的访问权限", "could not verify the setting or access for this user",
                        "no se pudo comprobar el ajuste o el acceso de este usuario"),
        "off": ("“远程登录”未开启", "it is turned off", "está desactivado"),
        "not_allowed": ("“远程登录”只允许其他用户", "it is allowed for other users only", "solo está permitido para otros usuarios"),
        "port_in_use": ("端口 22 被其他程序占用，不是系统的远程登录", "port 22 is taken by another program, not the system's Remote Login",
                        "el puerto 22 lo usa otro programa, no la Sesión remota del sistema"),
    ]

    /// What `uninstall_failed` carries as its detail.
    static let uninstallReasons: [String: (String, String)] = [
        "pairing_active": ("finish pairing before retrying the uninstall", "termina la vinculación antes de volver a desinstalar"),
        "install_changed": ("the installation changed. Check the helper again", "la instalación cambió. Vuelve a comprobar el asistente"),
        "helper_directory": ("could not inspect the helper directory", "no se pudo comprobar la carpeta del asistente"),
        "helper_link": ("could not inspect the command-line link", "no se pudo comprobar el enlace de la línea de comandos"),
        "size_restore": ("window resizing could not be restored. Reinstall the helper",
                         "no se pudo restaurar el ajuste de tamaño. Vuelve a instalar el asistente"),
        "usage_busy": ("a usage reset is in progress", "hay un restablecimiento de uso en curso"),
        "usage_monitor": ("the usage monitor could not be verified or stopped. Sign in on the Mac and check its background tasks",
                          "no se pudo verificar o detener el monitor de uso. Inicia sesión en el Mac y comprueba sus tareas en segundo plano"),
        "size_reset": ("the window size cleanup did not finish", "la limpieza del tamaño de ventana no terminó"),
        "launch_agent": ("the old LaunchAgent could not be unloaded", "no se pudo detener el LaunchAgent anterior"),
    ]

    /// An error in `language`: Chinese is the error's own message, unchanged. English and Spanish
    /// (0.13.0, `rpc_lang`): the code's wording above (with its detail), else the message's own
    /// translation (ErrorCatalog, keyed by the Chinese message), else the code's sentence; never the
    /// Chinese message. A message with no Chinese in it (an agent's own words) is kept as it is.
    static func error(_ error: HostError, _ language: HostLanguage) -> String {
        guard language != .zh else { return error.message }
        guard let entry = errors[error.code] else { return translated(error, language) }
        let template = language == .es ? entry.1 : entry.0
        var detail = error.detail ?? ""
        if error.code == "remote_login", let reason = remoteLoginReasons[detail] { detail = language == .es ? reason.2 : reason.1 }
        if error.code == "install_busy", detail == "install_changed" {
            return language == .es ? "La instalación cambió. Vuelve a comprobar el asistente."
                                   : "The installation changed. Check the helper again."
        }
        if error.code == "uninstall_failed", let reason = uninstallReasons[detail] { detail = language == .es ? reason.1 : reason.0 }
        if template.contains("%@") { return detail.isEmpty ? withoutDetail(template) : template.replacingOccurrences(of: "%@", with: detail) }
        return template
    }
    /// A template whose `%@` has nothing to take: the sentence ends where it was ("Sessions are
    /// still running. Close them first.", not "running.. Close").
    static func withoutDetail(_ template: String) -> String {
        template.replacingOccurrences(of: ": %@.", with: ".").replacingOccurrences(of: ": %@", with: ".").replacingOccurrences(of: " %@", with: "")
    }

    static func notice(_ notice: InstallNotice, _ language: HostLanguage) -> String {
        switch (notice, language) {
        case (.reloadFailed, .zh): return "提示：会话服务未能重新读取配置；手机端的终端原样滚动要等会话服务重启后才启用（没有运行中的会话时，运行 vibeterm stop-server 后再 vibeterm start）。"
        case (.reloadFailed, .en): return "Note: the session service did not reload its settings; native scrolling on the phone starts after the service restarts (with no sessions running: vibeterm stop-server, then vibeterm start)."
        case (.reloadFailed, .es): return "Nota: el servicio de sesiones no recargó su configuración; el desplazamiento nativo en el teléfono empieza cuando se reinicie el servicio (sin sesiones en marcha: vibeterm stop-server y luego vibeterm start)."
        case (.sizeSyncFailed, .zh): return "提示：手机尺寸管理尚未恢复；请稍后运行 vibeterm size-sync --install 重试，或在手机重新进入会话。现有会话已保留。"
        case (.sizeSyncFailed, .en): return "Note: terminal sizing for the iPhone hasn’t been restored. Run vibeterm size-sync --install later, or reopen the session on your iPhone. Existing sessions were kept."
        case (.sizeSyncFailed, .es): return "Nota: aún no se ha restablecido el ajuste del tamaño del terminal para el iPhone. Ejecuta vibeterm size-sync --install más tarde o vuelve a abrir la sesión en el iPhone. Las sesiones se conservaron."
        case (.sizeClientsUnregistered, .zh): return "提示：部分现有客户端没有手机尺寸登记，无法识别是否为旧版手机连接；如果有旧版助手接入后一直未断开的手机，请让手机重新进入会话。已登记的手机与 Mac 窗口无需重连。"
        case (.sizeClientsUnregistered, .en): return "Note: some connected clients have no iPhone size registration, so an iPhone connected through an older helper can’t be recognized. If such an iPhone has stayed connected, reopen the session on it. Registered iPhones and Mac windows don’t need to reconnect."
        case (.sizeClientsUnregistered, .es): return "Nota: algunos clientes conectados no tienen registro de tamaño del iPhone, así que no se puede reconocer un iPhone conectado mediante un asistente anterior. Si ese iPhone sigue conectado, vuelve a abrir la sesión en él. Los iPhone y las ventanas del Mac ya registrados no necesitan reconectarse."
        case (.hookFailed(let name), .zh): return "提示：安装后钩子未成功：\(name)"
        case (.hookFailed(let name), .en): return "Note: a post-install hook did not succeed: \(name)"
        case (.hookFailed(let name), .es): return "Nota: un script posterior a la instalación no tuvo éxito: \(name)"
        case (.output(let line), _): return line
        case (.filesRemaining(let paths), .zh): return "警告：以下项目未能删除，请检查后重试：\(paths.joined(separator: "、"))"
        case (.filesRemaining(let paths), .en): return "Warning: check these remaining items and retry the uninstall: \(paths.joined(separator: ", "))"
        case (.filesRemaining(let paths), .es): return "Aviso: revisa estos elementos pendientes y vuelve a intentar la desinstalación: \(paths.joined(separator: ", "))"
        case (.keysNotRemoved, .zh): return "警告：未能移除 VibeTerm 专用公钥；请之后手动检查 ~/.ssh/authorized_keys 中带 vibeterm: 标记的行。"
        case (.keysNotRemoved, .en): return "Warning: the phone keys could not be removed; check the lines marked vibeterm: in ~/.ssh/authorized_keys."
        case (.keysNotRemoved, .es): return "Aviso: no se pudieron eliminar las claves de los teléfonos; revisa las líneas marcadas con vibeterm: en ~/.ssh/authorized_keys."
        }
    }
}

/// An error as the command line prints it, in `HostLanguage.current`.
func cliErrorText(_ error: Error, fallback: String) -> String {
    guard let error = error as? HostError else { return fallback }
    return HostText.error(error, .current)
}

/// The variable part of a HostError (a path, session names, a reason word): Kitestring for Mac
/// words the error itself and inserts this.
public func hostErrorDetail(_ error: Error) -> String? { (error as? HostError)?.detail }
/// A HostError in English or Spanish (`language`), as the command line words it; Chinese and
/// errors without an entry keep their own message.
public func hostErrorText(_ error: Error, language: HostLanguage) -> String {
    (error as? HostError).map { HostText.error($0, language) } ?? String(describing: error)
}

extension HostText {
    /// Chinese characters or full-width punctuation: text that must not reach an English or
    /// Spanish reader as Kitestring's own words.
    static func hasCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x3000...0x9FFF).contains($0.value) || (0xFF00...0xFFEF).contains($0.value) }
    }

    /// An error without a code-level wording, in English or Spanish (see `error`).
    static func translated(_ error: HostError, _ language: HostLanguage) -> String {
        if let text = catalogText(error.message, language) { return text }
        let chinese = hasCJK(error.message)
        if let entry = ErrorCatalog.codes[error.code] {
            let template = language == .es ? entry.1 : entry.0
            guard template.contains("%@") else { return template }
            return chinese ? withoutDetail(template) : template.replacingOccurrences(of: "%@", with: error.message)
        }
        if !chinese { return error.message }
        return language.pick("", "The Mac helper couldn’t complete this (\(error.code)).",
                             "El asistente del Mac no pudo completar esta operación (\(error.code)).")
    }

    /// A Chinese message's English or Spanish from ErrorCatalog.messages: the exact message, or
    /// the template (`%@` parts) whose literal text matches the most of it.
    static func catalogText(_ message: String, _ language: HostLanguage) -> String? {
        func pick(_ entry: (String, String)) -> String { language == .es ? entry.1 : entry.0 }
        if let entry = ErrorCatalog.messages[message] { return pick(entry) }
        var best: (template: Template, parts: [String])?
        for template in templates where best == nil || template.literal > best!.template.literal {
            if let parts = template.match(message) { best = (template, parts) }
        }
        guard let best, let entry = ErrorCatalog.messages[best.template.key] else { return nil }
        // A captured part that is itself one of the helper's words is translated too; a list joined
        // with the Chinese enumeration comma reads as a list.
        let parts = best.parts.map { part -> String in
            if let entry = ErrorCatalog.messages[part] { return pick(entry) }
            return part.replacingOccurrences(of: "、", with: ", ")
        }
        return fill(pick(entry), parts)
    }

    /// `%@` takes the parts in order, `%1$@`… by position.
    static func fill(_ template: String, _ parts: [String]) -> String {
        guard template.contains("%") else { return template }
        let regex = try? NSRegularExpression(pattern: #"%(?:([1-9])\$)?@"#)
        var out = "", next = 0, last = template.startIndex
        for match in regex?.matches(in: template, range: NSRange(template.startIndex..., in: template)) ?? [] {
            guard let whole = Range(match.range, in: template) else { continue }
            out += template[last..<whole.lowerBound]
            let index: Int
            if let digit = Range(match.range(at: 1), in: template) { index = (Int(template[digit]) ?? 1) - 1 }
            else { index = next; next += 1 }
            out += parts.indices.contains(index) ? parts[index] : ""
            last = whole.upperBound
        }
        return out + template[last...]
    }

    /// A message key with `%@` parts, as literal pieces to find in order.
    struct Template: Sendable {
        let key: String
        let pieces: [String]
        var literal: Int { pieces.reduce(0) { $0 + $1.count } }
        func match(_ message: String) -> [String]? {
            guard let first = pieces.first, let last = pieces.last, message.hasPrefix(first), message.hasSuffix(last),
                  message.count >= literal else { return nil }
            var parts: [String] = []
            var cursor = message.index(message.startIndex, offsetBy: first.count)
            let end = message.index(message.endIndex, offsetBy: -last.count)
            guard cursor <= end else { return nil }
            for piece in pieces.dropFirst().dropLast() {
                if piece.isEmpty { return nil }   // two parts in a row cannot be told apart
                guard let found = message.range(of: piece, range: cursor..<end) else { return nil }
                parts.append(String(message[cursor..<found.lowerBound]))
                cursor = found.upperBound
            }
            parts.append(String(message[cursor..<end]))
            return parts
        }
    }
    static let templates: [Template] = ErrorCatalog.messages.keys.filter { $0.contains("%@") }.sorted().map {
        Template(key: $0, pieces: $0.components(separatedBy: "%@"))
    }
}

/// Test access (the self-contained runner has no @testable): an error as an RPC client in
/// `language` reads it.
public enum HostTextProbe {
    public static func error(code: String, message: String, detail: String? = nil, language: HostLanguage) -> String {
        HostText.error(HostError(code, message, detail: detail), language)
    }
    public static func hasCJK(_ text: String) -> Bool { HostText.hasCJK(text) }
    /// The message has its own English and Spanish: a code-level wording, or a catalog entry.
    public static func covered(code: String, message: String) -> Bool {
        HostText.errors[code] != nil || HostText.catalogText(message, .en) != nil
    }
}

/// Test access to the installer's notices.
public enum InstallNoticeProbe {
    public static func fromLine(_ line: String) -> InstallNotice { InstallNotice(line: line) }
    public static func text(_ notice: InstallNotice, _ language: HostLanguage) -> String { HostText.notice(notice, language) }
}
