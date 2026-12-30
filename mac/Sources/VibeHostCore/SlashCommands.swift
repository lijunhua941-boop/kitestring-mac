import Darwin
import Foundation

/// The slash commands a phone can offer while typing "/": the skills and custom commands on this
/// Mac (user-level and the session's project) plus the agent's own built-ins that make sense from
/// a phone. Read-only; names and descriptions only, bounded (the files are the user's own, but a
/// frontmatter line is all that is read).
enum SlashCommands {
    struct Command {
        let name: String        // without the slash
        let description: String
        let source: String      // skill | command | builtin
        var json: [String: Any] { ["name": name, "description": description, "source": source] }
    }
    static let maxCommands = 300
    static let maxDescription = 160

    /// Claude Code's built-ins that are useful on a phone (2.1.292).
    static let claudeBuiltins: [(String, String)] = [
        ("compact", "压缩对话，腾出上下文"), ("clear", "开始新会话（当前会话可用 /resume 找回）"),
        ("context", "查看上下文占用"), ("model", "设置本会话的模型"), ("effort", "设置模型的用力程度"),
        ("plan", "进入计划模式或查看当前计划"), ("status", "版本、模型、账号与连接状态"),
        ("btw", "插一个小问题，不打断主对话"), ("fork", "派生一个继承完整对话的后台 agent"),
        ("branch", "从这里分出一条对话分支"), ("memory", "编辑 CLAUDE.md 与记忆设置"),
        ("skills", "列出可用技能"), ("export", "导出本次对话"), ("copy", "复制 Claude 上一条回复"),
        ("help", "帮助与可用命令"), ("resume", "恢复以前的会话"), ("add-dir", "添加一个工作目录"),
        ("mcp", "管理 MCP 服务器"), ("hooks", "查看 hooks 配置"), ("version", "显示版本"),
    ]
    /// Codex's built-ins that are useful on a phone (0.166, its "/" popup measured 2026-11-03:
    /// `/approvals` is gone, `/permissions` took its place; `/mcp` and `/quit` still run though
    /// the popup no longer lists them). Left out: what needs the Mac's screen or keyboard (/ide,
    /// /app, /keymap, /vim, /tui, /raw, /voice, /presets, /statusline, /title) or destroys the
    /// session (/delete, /archive).
    static let codexBuiltins: [(String, String)] = [
        ("model", "选择模型与推理强度"), ("permissions", "选择 Codex 的权限"), ("plan", "切换到计划模式"),
        ("new", "开始新对话"), ("fork", "从当前对话分出一条"), ("compact", "压缩对话，腾出上下文"),
        ("recap", "总结当前对话"), ("status", "会话状态与用量"), ("usage", "账户用量与额度重置"),
        ("diff", "查看 git 改动（含未跟踪文件）"), ("review", "评审当前改动"), ("init", "生成 AGENTS.md"),
        ("skills", "用技能完成特定任务"), ("goal", "设置或查看长任务的目标"), ("rename", "重命名当前对话"),
        ("cd", "切换工作目录"), ("pwd", "显示当前工作目录"), ("fast", "快速模式（更快，用量更多）"),
        ("hooks", "查看与管理 hooks"), ("mcp", "MCP 服务器"), ("export", "把对话导出为 Markdown"),
        ("copy", "复制上一条回复"), ("warnings", "查看保留的警告与诊断"), ("quit", "退出 Codex"),
    ]

    /// Antigravity CLI's documented commands (antigravity.google/docs/cli/reference, agy 1.5) that
    /// make sense from a phone (0.18.0).
    static let agyBuiltins: [(String, String)] = [
        ("resume", "继续以前的对话"), ("fork", "从当前对话分出一条"), ("hooks", "查看已加载的 hooks"),
        ("help", "命令与快捷键"), ("changelog", "更新说明"), ("logout", "退出 Google 账号"),
    ]

    /// Kimi Code's documented commands (reference/slash-commands, 2.11) for a phone (0.33.0).
    static let kimiBuiltins: [(String, String)] = [
        ("new", "开始新对话"), ("sessions", "继续以前的对话"), ("compact", "压缩对话，腾出上下文"),
        ("model", "选择模型"), ("permission", "选择权限模式"), ("goal", "设置或查看长任务的目标"),
        ("btw", "旁问一句，不打断正在做的事"), ("undo", "撤回最近的对话"), ("fork", "从当前对话分出一条"),
        ("usage", "用量与额度"), ("status", "会话状态"), ("init", "生成 AGENTS.md"), ("mcp", "MCP 服务器"),
        ("settings", "设置"), ("login", "登录"), ("logout", "退出登录"), ("help", "命令与快捷键"), ("exit", "退出 Kimi Code"),
    ]
    /// MiniMax Code's own commands (0.9.2) for a phone (0.33.0).
    static let minimaxBuiltins: [(String, String)] = [
        ("new", "开始新对话"), ("sessions", "继续以前的对话"), ("compact", "压缩对话，腾出上下文"), ("context", "查看上下文用量"), ("usage", "用量与额度"),
        ("model", "选择模型"), ("permission", "选择权限模式"), ("plan", "切换到计划模式"),
        ("goal", "设置或查看长任务的目标"), ("btw", "旁问一句，不打断正在做的事"), ("review", "评审当前改动"),
        ("fork", "从当前对话分出一条"), ("copy", "复制上一条回复"), ("login", "登录"), ("logout", "退出登录"),
        ("help", "命令与快捷键"), ("quit", "退出 MiniMax Code"),
    ]
    private static let sharedText: [String: (en: String, es: String)] = [
        "new": ("Start a new conversation", "Empieza una conversación nueva"),
        "sessions": ("Continue an earlier conversation", "Continúa una conversación anterior"),
        "compact": ("Compact the conversation to free up context", "Compacta la conversación para liberar contexto"),
        "context": ("Show how much context is used", "Muestra cuánto contexto se usa"),
        "model": ("Choose the model", "Elige el modelo"),
        "permission": ("Choose the permission mode", "Elige el modo de permisos"),
        "plan": ("Switch to plan mode", "Cambia al modo de planificación"),
        "goal": ("Set or view the goal of a long task", "Define o consulta el objetivo de una tarea larga"),
        "btw": ("Ask a side question without interrupting the work", "Haz una pregunta aparte sin interrumpir el trabajo"),
        "undo": ("Take back the latest exchange", "Deshaz el último intercambio"),
        "fork": ("Branch off the current conversation", "Bifurca la conversación actual"),
        "usage": ("Usage and limits", "Uso y límites"),
        "status": ("Session status", "Estado de la sesión"),
        "init": ("Create AGENTS.md", "Crea AGENTS.md"),
        "mcp": ("MCP servers", "Servidores MCP"),
        "settings": ("Settings", "Ajustes"),
        "review": ("Review the current changes", "Revisa los cambios actuales"),
        "copy": ("Copy the last reply", "Copia la última respuesta"),
        "login": ("Sign in", "Inicia sesión"),
        "logout": ("Sign out", "Cierra la sesión"),
        "help": ("Commands and shortcuts", "Comandos y atajos"),
        "exit": ("Quit Kimi Code", "Sal de Kimi Code"),
        "quit": ("Quit MiniMax Code", "Sal de MiniMax Code"),
    ]

    /// English and Spanish descriptions of the built-ins (0.13.0, the request's `lang`), by agent
    /// and name. User-authored skills and commands keep their own text.
    static let builtinText: [String: [String: (en: String, es: String)]] = [
        "claude": [
            "compact": ("Compact the conversation to free up context", "Compacta la conversación para liberar contexto"),
            "clear": ("Start a new session (find this one again with /resume)", "Empieza una sesión nueva (recupera esta con /resume)"),
            "context": ("Show how much context is used", "Muestra cuánto contexto se usa"),
            "model": ("Set the model for this session", "Elige el modelo de esta sesión"),
            "effort": ("Set how much effort the model puts in", "Ajusta cuánto esfuerzo dedica el modelo"),
            "plan": ("Enter plan mode or show the current plan", "Entra en el modo de planificación o muestra el plan actual"),
            "status": ("Version, model, account and connection status", "Versión, modelo, cuenta y estado de la conexión"),
            "btw": ("Ask a quick side question without interrupting the main conversation", "Haz una pregunta rápida sin interrumpir la conversación principal"),
            "fork": ("Start a background agent that inherits the whole conversation", "Inicia un agente en segundo plano que hereda toda la conversación"),
            "branch": ("Branch the conversation from here", "Crea una rama de la conversación desde aquí"),
            "memory": ("Edit CLAUDE.md and memory settings", "Edita CLAUDE.md y los ajustes de memoria"),
            "skills": ("List the available skills", "Muestra las habilidades disponibles"),
            "export": ("Export this conversation", "Exporta esta conversación"),
            "copy": ("Copy Claude’s last reply", "Copia la última respuesta de Claude"),
            "help": ("Help and available commands", "Ayuda y comandos disponibles"),
            "resume": ("Resume an earlier session", "Reanuda una sesión anterior"),
            "add-dir": ("Add a working folder", "Añade una carpeta de trabajo"),
            "mcp": ("Manage MCP servers", "Gestiona los servidores MCP"),
            "hooks": ("Show the hooks configuration", "Muestra la configuración de hooks"),
            "version": ("Show the version", "Muestra la versión"),
        ],
        "codex": [
            "model": ("Choose the model and reasoning effort", "Elige el modelo y el esfuerzo de razonamiento"),
            "permissions": ("Choose what Codex is allowed to do", "Elige qué puede hacer Codex"),
            "plan": ("Switch to Plan mode", "Cambia al modo de planificación"),
            "new": ("Start a new conversation", "Empieza una conversación nueva"),
            "fork": ("Fork the current conversation", "Bifurca la conversación actual"),
            "compact": ("Compact the conversation to free up context", "Compacta la conversación para liberar contexto"),
            "recap": ("Summarize the current conversation", "Resume la conversación actual"),
            "status": ("Session status and usage", "Estado y uso de la sesión"),
            "usage": ("Account usage and limit resets", "Uso de la cuenta y reinicio de límites"),
            "diff": ("Show the git changes (including untracked files)", "Muestra los cambios de git (incluidos los archivos sin seguimiento)"),
            "review": ("Review the current changes", "Revisa los cambios actuales"),
            "init": ("Create AGENTS.md", "Crea AGENTS.md"),
            "skills": ("Use skills for specific tasks", "Usa habilidades para tareas concretas"),
            "goal": ("Set or view the goal of a long task", "Define o consulta el objetivo de una tarea larga"),
            "rename": ("Rename this conversation", "Cambia el nombre de esta conversación"),
            "cd": ("Change the working folder", "Cambia la carpeta de trabajo"),
            "pwd": ("Show the working folder", "Muestra la carpeta de trabajo"),
            "fast": ("Fast mode (faster, more usage)", "Modo rápido (más veloz, más uso)"),
            "hooks": ("View and manage hooks", "Consulta y gestiona los hooks"),
            "mcp": ("MCP servers", "Servidores MCP"),
            "export": ("Export the conversation as Markdown", "Exporta la conversación como Markdown"),
            "copy": ("Copy the last reply", "Copia la última respuesta"),
            "warnings": ("View retained warnings and diagnostics", "Consulta los avisos y diagnósticos guardados"),
            "quit": ("Quit Codex", "Sal de Codex"),
        ],
        "agy": [
            "resume": ("Continue an earlier conversation", "Continúa una conversación anterior"),
            "fork": ("Branch off the current conversation", "Bifurca la conversación actual"),
            "hooks": ("Show the loaded hooks", "Muestra los hooks cargados"),
            "help": ("Commands and shortcuts", "Comandos y atajos"),
            "changelog": ("Release notes", "Notas de la versión"),
            "logout": ("Sign out of the Google account", "Cierra la sesión de la cuenta de Google"),
        ],
    ]
    /// A built-in's description in `language` (Chinese: the table's own).
    static func builtinDescription(agent: String, name: String, chinese: String, language: HostLanguage) -> String {
        guard language != .zh, let text = builtinText[agent]?[name] ?? (["kimi", "minimax"].contains(agent) ? sharedText[name] : nil) else { return chinese }
        return language == .es ? text.es : text.en
    }

    /// The scan stops once this many directory entries have been looked at or files read: a
    /// pathological tree costs a bounded amount of I/O, never the whole disk.
    static let maxEntries = 600
    static let maxFiles = 300
    /// Two budgets: enumeration (no further directory reads once spent; what was already read
    /// is still processed) and file reads.
    final class Budget {
        var entries = 0; var files = 0
        var canEnumerate: Bool { entries < maxEntries }
        var canRead: Bool { files < maxFiles }
        var exhausted: Bool { !canEnumerate && !canRead }
    }
    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 64 && name.range(of: #"\A[A-Za-z0-9][A-Za-z0-9_:.-]*\z"#, options: .regularExpression) != nil
    }

    static func list(agent: String, cwd: String, home: String, language: HostLanguage = .zh) -> [[String: Any]] {
        var out: [Command] = []
        var seen: Set<String> = []
        let budget = Budget()
        let builtins = agent == "claude" ? claudeBuiltins : agent == "codex" ? codexBuiltins : agent == "agy" ? agyBuiltins : agent == "kimi" ? kimiBuiltins : agent == "minimax" ? minimaxBuiltins : []
        // The built-ins keep their places: custom entries fill what is left of the list (a
        // custom name shadows a built-in of the same name, as in Claude Code).
        let customLimit = maxCommands - builtins.count
        let builtinNames = Set(builtins.map { $0.0.lowercased() })
        func add(_ c: Command, limit: Int) {
            guard validName(c.name) else { return }
            // A custom command named like a built-in takes the built-in's reserved place.
            let cap = c.source != "builtin" && builtinNames.contains(c.name.lowercased()) ? maxCommands : limit
            guard out.count < cap, seen.insert(c.name.lowercased()).inserted else { return }
            out.append(c)
        }
        let project = cwd.hasPrefix("/") ? cwd : nil
        // The roots themselves must be real directories too (a linked `.claude` would lead out).
        // Codex (0.163, measured) also loads skills from `.agents/skills`, in the session's folder
        // and in home, and lists same-named skills from every root in this order: the project's
        // `.agents`, its `.codex`, the user's `.agents`, the user's `.codex`. `.agents` has skills
        // only (no prompts folder). Codex 0.163 runs no custom prompt at all (`/prompts:x` and `/x`
        // are both "Unrecognized command", measured): `.codex/prompts` is not listed (0.11.4).
        let roots: [(root: String?, prompts: Bool)]
        switch agent {
        case "claude": roots = [(project.map { $0 + "/.claude" }, true), (home + "/.claude", true)]
        case "codex": roots = [(project.map { $0 + "/.agents" }, false), (project.map { $0 + "/.codex" }, false),
                               (home + "/.agents", false), (home + "/.codex", false)]
        // agy 1.1+: workspace skills in `.agents/skills`, global ones in `~/.gemini/config/skills`.
        case "agy": roots = [(project.map { $0 + "/.agents" }, false), (home + "/.gemini/config", false)]
        case "kimi": roots = [(project.map { $0 + "/.kimi-code" }, false), (project.map { $0 + "/.agents" }, false),
                              (home + "/.kimi-code", false), (home + "/.agents", false)]
        default: roots = []
        }
        // A linked skill folder must resolve inside home: compared with home's own resolved path
        // (realpath resolves the link's target the same way; a home under /tmp is /private/tmp).
        var realHome = home
        if let resolved = realpath(home, nil) { realHome = String(cString: resolved); free(resolved) }
        for case let (root?, prompts) in roots where budget.canEnumerate && kind(root) == .typeDirectory {
            for c in skills(root + "/skills", budget, home: realHome) { add(c, limit: customLimit) }
            guard prompts else { continue }
            for c in commands(root + (agent == "claude" ? "/commands" : "/prompts"), prefix: "", budget) { add(c, limit: customLimit) }
        }
        for (name, description) in builtins {
            add(Command(name: name, description: builtinDescription(agent: agent, name: name, chinese: description, language: language),
                        source: "builtin"), limit: maxCommands)
        }
        return out.map(\.json)
    }

    /// Streams a directory's entries, at most `limit` of them (a huge directory is not read or
    /// sorted whole); every entry seen is charged to the budget.
    static func entries(_ dir: String, _ budget: Budget) -> [String] {
        guard budget.canEnumerate, let handle = opendir(dir) else { return [] }
        defer { closedir(handle) }
        var names: [String] = []
        while budget.canEnumerate, let entry = readdir(handle) {
            budget.entries += 1
            let name = withUnsafePointer(to: &entry.pointee.d_name) { $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) } }
            if name == "." || name == ".." || name.hasPrefix(".") { continue }
            names.append(name)
        }
        return names.sorted()
    }

    /// Only real directories and regular files, never through a symbolic link (a link could
    /// lead the scan out of the expected tree, or to a FIFO that blocks).
    static func kind(_ path: String) -> FileAttributeType? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType   // lstat: does not follow links
    }
    /// `<dir>/<name>/SKILL.md`: the name is the folder's (or the frontmatter's), the description
    /// the frontmatter's.
    /// A skill folder may be a symbolic link (Claude Code follows them; users keep skills in
    /// their own folders): followed only when it resolves to a real directory inside `home`.
    static func skillFolder(_ path: String, home: String) -> String? {
        switch kind(path) {
        case .typeDirectory?: return path
        case .typeSymbolicLink?:
            guard let resolved = realpath(path, nil) else { return nil }
            defer { free(resolved) }
            let target = String(cString: resolved)
            guard target.hasPrefix(home + "/"), kind(target) == .typeDirectory else { return nil }
            return target
        default: return nil
        }
    }
    static func skills(_ dir: String, _ budget: Budget, home: String, depth: Int = 0) -> [Command] {
        guard budget.canEnumerate, depth < 3, kind(dir) == .typeDirectory else { return [] }
        var out: [Command] = []
        for name in entries(dir, budget) {
            guard validName(name), let folder = skillFolder(dir + "/" + name, home: home) else { continue }
            let file = folder + "/SKILL.md"
            guard kind(file) == .typeRegular else {
                // A folder of folders (synced skills: `synced/<id>/<name>/SKILL.md`): two levels down at most.
                if depth < 2 { out += skills(folder, budget, home: home, depth: depth + 1) }
                continue
            }
            guard let front = frontmatter(file, budget) else { continue }
            if front["user-invocable"]?.lowercased() == "false" { continue }
            let skillName = front["name"].flatMap { validName($0) ? $0 : nil } ?? name
            out.append(Command(name: skillName, description: oneLine(front["description"] ?? ""), source: "skill"))
        }
        return out
    }
    /// `<dir>/**/<name>.md`: a custom command (a subfolder becomes a `folder:name` prefix).
    static func commands(_ dir: String, prefix: String, _ budget: Budget, depth: Int = 0) -> [Command] {
        guard depth < 3, budget.canEnumerate, kind(dir) == .typeDirectory else { return [] }
        var out: [Command] = []
        for name in entries(dir, budget) {
            let path = dir + "/" + name
            switch kind(path) {
            case .typeDirectory?:
                guard validName(name) else { continue }
                out += commands(path, prefix: prefix + name + ":", budget, depth: depth + 1)
            case .typeRegular?:
                guard name.hasSuffix(".md"), validName(prefix + String(name.dropLast(3))) else { continue }
                guard let front = frontmatter(path, budget) else { continue }
                out.append(Command(name: prefix + String(name.dropLast(3)), description: oneLine(front["description"] ?? ""), source: "command"))
            default: continue   // links, FIFOs, sockets, devices
            }
        }
        return out
    }
    /// The YAML frontmatter's simple `key: value` lines (the first 8 KiB of the file). nil when
    /// the file cannot be read (or is not a regular file reached without a link); empty when it
    /// has no frontmatter.
    static func frontmatter(_ path: String, _ budget: Budget) -> [String: String]? {
        guard budget.canRead else { return nil }
        budget.files += 1
        // Non-blocking, no symlink: a FIFO or a device would otherwise hang the RPC.
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        var bytes = [UInt8](repeating: 0, count: 8192)
        let count = read(fd, &bytes, bytes.count)
        guard count >= 0 else { return nil }
        let text = String(decoding: bytes[..<count], as: UTF8.self)
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return [:] }
        lines.removeFirst()
        var out: [String: String] = [:]
        for line in lines {
            if line.trimmingCharacters(in: .whitespaces) == "---" { break }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let f = value.first, let l = value.last, (f == "\"" && l == "\"") || (f == "'" && l == "'") { value = String(value.dropFirst().dropLast()) }
            if !key.isEmpty, out[key] == nil { out[key] = value }
        }
        return out
    }
    static func oneLine(_ text: String) -> String {
        let flat = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return flat.count > maxDescription ? String(flat.prefix(maxDescription)) + "…" : flat
    }
}
