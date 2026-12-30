import Foundation
import VibeHostCore

/// The helper's errors and notices in the App's own words (Localizable.xcstrings, three
/// languages), chosen by HostError code — never the helper's Chinese message, never a command
/// line to type (D4 B1, D1 应修 9). The detail (a path, session names) is inserted as it is.
enum HelperText {
    static func error(_ error: Error) -> String {
        let detail = hostErrorDetail(error) ?? ""
        switch hostErrorCode(error) {
        case "foreign_file"?:
            return detail.isEmpty ? String(localized: "有一个文件不是本 App 或命令行版安装的，没有覆盖。")
                                  : String(localized: "这个文件不是本 App 或命令行版安装的，没有覆盖：\(home(detail))")
        case "install_failed"?:
            return detail.isEmpty ? String(localized: "助手没能装好。") : String(localized: "助手没能装好：无法写入 \(home(detail))")
        case "install_source"?: return String(localized: "本 App 的安装包不完整，请重新下载 App。")
        case "install_busy"? where detail == "install_changed":
            return String(localized: "安装状态已变化。请重新检查助手。")
        case "install_busy"?: return String(localized: "另一个安装或卸载正在进行，请稍后再试。")
        case "uninstall_incomplete"?: return String(localized: "卸载未完成。请重试卸载或在设置向导第 3 步修复助手。")
        case "uninstall_unconfirmed"?: return String(localized: "无法确认会话的状态，卸载已取消，所有文件都已保留。")
        case "uninstall_failed"? where detail == "pairing_active":
            return String(localized: "请先关闭配对窗口再重试卸载。")
        case "uninstall_failed"? where detail == "install_changed":
            return String(localized: "安装状态已变化。请重新检查助手。")
        case "uninstall_failed"? where detail == "helper_directory" || detail == "helper_link":
            return String(localized: "无法核实助手目录或命令行链接。请检查文件和访问权限后重试。")
        case "uninstall_failed"? where detail == "usage_busy":
            return String(localized: "卸载已取消。额度重置正在进行，请等它结束后重试。")
        case "uninstall_failed"? where detail == "usage_monitor":
            return String(localized: "卸载已取消。请登录 Mac，检查额度监控能否正常关闭。")
        case "uninstall_failed"? where detail == "size_restore":
            return String(localized: "卸载已取消。窗口尺寸同步未能恢复，请重新安装助手。")
        case "uninstall_failed"?: return String(localized: "卸载已取消，助手、设置和会话都已保留，请稍后再试。")
        case "sessions_running"?:
            return String(localized: "还有会话在运行：\(detail)。请先在手机上关闭它们。")
        case "tmux_failed"?, "tmux_missing"?, "lock_timeout"?:
            return String(localized: "会话服务没有响应。请稍后再试；仍不行时打开「诊断…」。")
        case "tmux_too_old"?: return String(localized: "正在运行的会话服务太旧，请在没有会话时停止服务再启动。")
        case "server_unreachable"?: return String(localized: "会话服务还在运行，但现在连不上它。点「启动服务」重新接上。")
        case "server_not_running"?: return String(localized: "会话服务没有运行。")
        case "tailscale"?: return String(localized: "没有读到这台 Mac 的 Tailscale 地址：打开 Tailscale 并登录后重试。")
        case "remote_login"?: return remoteLogin(RemoteLoginStatus(rawValue: detail) ?? .unconfirmed)
        case "pairing_busy"?: return String(localized: "另一个配对码已经打开（在终端或「预览」里，可能是 Claude Code 或 Codex 正在替你安装）：直接扫那个二维码，或在那边取消后再试。")
        case "not_found"?: return String(localized: "没有找到这台设备，它可能已经被撤销了。")
        case "permission_denied"?: return String(localized: "没有权限读取 \(home(detail))。")
        case "state_corrupt"?, "state_newer"?: return String(localized: "助手的状态文件无法读取。打开「诊断…」查看详情。")
        case "session_gone"?, "session_not_found"?: return String(localized: "这个会话已经结束。")
        case let code?: return String(localized: "操作没有完成（\(code)）。打开「诊断…」查看详情。")
        case nil: return String(localized: "操作没有完成：\(error.localizedDescription)")
        }
    }

    static func remoteLogin(_ status: RemoteLoginStatus) -> String {
        switch status {
        case .unconfirmed: return String(localized: "尚未确认远程登录及当前用户的访问权限，请在「系统设置 › 通用 › 共享」中核实。")
        case .on: return String(localized: "“远程登录”已打开。")
        case .off: return String(localized: "“远程登录”未开启：在「系统设置 › 通用 › 共享」里打开后重试。")
        case .notAllowed: return String(localized: "“远程登录”已打开，但“允许访问”里没有当前用户：在「系统设置 › 通用 › 共享」里把当前用户加进去。")
        case .portInUse: return String(localized: "端口 22 被别的程序占用，不是系统的“远程登录”：退出那个程序，再在「系统设置 › 通用 › 共享」里打开“远程登录”。")
        }
    }

    static func notice(_ notice: InstallNotice) -> String {
        switch notice {
        case .reloadFailed: return String(localized: "运行中的会话服务没有重新读取配置；下次停止并启动服务后生效。")
        case .sizeSyncFailed: return String(localized: "手机的窗口尺寸管理还没恢复；在手机上重新进入会话即可。")
        case .sizeClientsUnregistered:
            return String(localized: "有些已连接的客户端没有手机尺寸登记，认不出是不是通过旧版助手连接的 iPhone；如果有这样一直没断开的 iPhone，请在它上面重新打开会话。已登记的 iPhone 和 Mac 窗口不用重连。")
        case .hookFailed(let name): return String(localized: "安装后脚本没有成功：\((name as NSString).lastPathComponent)")
        case .output(let line): return line
        case .filesRemaining(let paths): return String(localized: "这些文件没能删除，可以稍后再卸载一次：\(list(paths.map(home)))")
        case .keysNotRemoved: return String(localized: "手机的密钥没能撤销；请在 ~/.ssh/authorized_keys 里删除带 vibeterm: 标记的行。")
        }
    }

    /// Why step 3 cannot go ahead or needs a repair.
    static func status(_ status: InstallStatus) -> String? {
        switch status.state {
        case .foreign:
            return status.problemPath.map { String(localized: "这个文件不是本 App 或命令行版安装的，没有覆盖：\(home($0))") }
                ?? String(localized: "有一个文件不是本 App 或命令行版安装的，没有覆盖。")
        case .incomplete where status.problemCode == "uninstall_incomplete":
            return String(localized: "卸载未完成。请重试卸载或在设置向导第 3 步修复助手。")
        case .incomplete: return String(localized: "上次安装没有完成。点「修复」重新安装（会话与配对不受影响）。")
        case .broken: return String(localized: "已安装的助手无法运行。点「修复」重新安装（会话与配对不受影响）。")
        case .managed where status.versionUnknown:
            return String(localized: "已安装的助手没有及时回答版本号（Mac 可能正忙）。可以稍后再看，或点「修复」重新安装。")
        default: return nil
        }
    }

    /// `/Users/<name>/…` as `~/…`: no account name in what the user copies (D1 可选 15).
    static func home(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
    static func scrubHome(_ text: String) -> String {
        let home = NSHomeDirectory()
        return home.count > 1 ? text.replacingOccurrences(of: home, with: "~") : text
    }

    /// "A, B and C" / "A、B 和 C" / "A, B y C" in the App's language (D4 可选 9).
    static func list(_ items: [String]) -> String {
        let formatter = ListFormatter()
        formatter.locale = Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")
        return formatter.string(from: items) ?? items.joined(separator: ", ")
    }
}

/// What the About window opens, in the App's language (build 52).
enum AboutLinks {
    /// The website and privacy policy with `#en` / `#es` / `#zh`: the site shows that language and
    /// keeps it on its own links (as the iPhone App does). Not http(s), or a fragment already
    /// there: left as it is. nil for an empty or unusable address.
    static func site(_ text: String, language: HostLanguage = .app) -> URL? {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, let url = URL(string: text) else { return nil }
        guard ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil, url.fragment == nil,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        parts.fragment = language.rawValue
        return parts.url ?? url
    }
    /// THIRD_PARTY_NOTICES.md carries its explanatory parts in `<!-- lang:en|es|zh -->` …
    /// `<!-- /lang -->` blocks: keep `language`'s, drop the others and every whole-line comment;
    /// the licence texts (outside the blocks) stay as they are.
    static func notices(_ text: String, language: HostLanguage = .app) -> String {
        var out: [String] = [], keep = true
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("<!-- lang:"), trimmed.hasSuffix(" -->") {
                keep = trimmed == "<!-- lang:\(language.rawValue) -->"
                continue
            }
            if trimmed == "<!-- /lang -->" { keep = true; continue }
            if trimmed.hasPrefix("<!--"), trimmed.hasSuffix("-->") { continue }
            if keep { out.append(line) }
        }
        return out.joined(separator: "\n")
    }
    /// The bundled notices in the App's language, written next to the App's temporary files for
    /// the default Markdown viewer; the bundled file itself when that fails.
    static func noticesFile(bundle: Bundle = .main, language: HostLanguage = .app) -> URL? {
        guard let path = bundle.path(forResource: "THIRD_PARTY_NOTICES", ofType: "md") else { return nil }
        let source = URL(fileURLWithPath: path)
        guard let text = try? String(contentsOf: source, encoding: .utf8) else { return source }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("THIRD_PARTY_NOTICES.md")
        do { try notices(text, language: language).write(to: out, atomically: true, encoding: .utf8); return out }
        catch { return source }
    }
}
