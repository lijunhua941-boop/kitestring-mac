import Foundation

/// `vibe-host shell-check`: the Enter key of a shell session (the zsh widget installed with the
/// helper) runs the phone's rules on a line typed straight into the terminal, so a command is
/// tidied and checked however it was entered. The line comes on stdin, never in argv (ps).
///   exit 0: run the line as it is.
///   exit 3: stdout is "<what changed>\0<tidied line>": run the tidied line.
///   exit 4: stdout is why the line is held: it stays on the command line to be edited.
///   exit 5: stdout is "<what changed>\0<tidied line>": the tidied line replaces the typed one but
///           is not run yet, because tidying added shell operators (S-4: "ls；rm x" from a Chinese
///           input method would otherwise run `rm`). Enter again runs it.
/// Only what can never be meant is held: an unclosed quote, substitution or ${, a stray closer,
/// an operator with no command. A line that legitimately goes on (`for x in a b; do`, `ls |`,
/// `cat <<EOF`) is left to zsh's own continuation prompt.
public enum ShellCheck {
    public static let tidied: Int32 = 3, held: Int32 = 4, confirm: Int32 = 5
    /// Characters that make a shell do more than run one command with arguments.
    public static let operators: Set<Character> = [";", "|", "&", ">", "<", "`", "$", "(", ")", "{", "}", "*", "?", "[", "]", "!"]

    /// `--full` (the widget of helper 0.14.0): the whole notice, "Kitestring: …" included, in the
    /// session's language (HostLanguage.current: the session's VIBETERM_LANG is the App's). Without
    /// it, a shell started before the update gets the bare Chinese text its widget words around.
    public static func run(_ args: [String] = []) -> Int32 {
        let line = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
        let full = args.contains("--full")
        let (code, output) = full ? notice(line, HostLanguage.current) : check(line)
        if !output.isEmpty { FileHandle.standardOutput.write(Data(output.utf8)) }
        return code
    }

    /// check(), with the widget's own words around it: code 3 and 5 "<notice>\0<line>", 4 the notice.
    public static func notice(_ line: String, _ l: HostLanguage) -> (Int32, String) {
        let (code, output) = check(line, l)
        let head = output.split(separator: "\0", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? output
        let rest = output.dropFirst(head.count)
        let prefix = l.pick("Kitestring：", "Kitestring: ", "Kitestring: ")
        switch code {
        case tidied: return (code, prefix + head + rest)
        case confirm:
            return (code, prefix + head + l.pick("，命令没有执行。确认无误再按一次回车；也可以先修改。",
                                                 ". The command didn’t run. Check it and press Return again to run it, or edit it first.",
                                                 ". El comando no se ejecutó. Revísalo y pulsa Intro otra vez para ejecutarlo, o edítalo antes.") + rest)
        case held:
            return (code, prefix + head + l.pick("，命令没有执行。改好后回车；要照原样执行，再按一次回车。",
                                                 ". The command didn’t run. Fix it and press Return, or press Return again to run it as is.",
                                                 ". El comando no se ejecutó. Corrígelo y pulsa Intro, o pulsa Intro otra vez para ejecutarlo tal cual."))
        default: return (code, output)
        }
    }

    public static func check(_ line: String, _ l: HostLanguage = .zh) -> (Int32, String) {
        let result = ShellCommandCleanup.clean(line)
        let silent: Set<ShellCommandCleanup.Change> = [.edgeBlankLines, .trailingSpaces, .lineEndings]
        let visible = result.changes.filter { !silent.contains($0) }
        let text = visible.isEmpty ? line : result.text
        if let problem = ShellSyntax.problems(text).first(where: holds) {
            return (held, describe(problem, l))
        }
        if visible.isEmpty { return (0, "") }
        let summary = l.pick("已整理命令格式：", "Command cleaned up: ", "Comando limpiado: ")
            + visible.map { describe($0, l) }.joined(separator: l.pick("；", "; ", "; "))
        let added = addedOperators(from: line, to: text)
        if !added.isEmpty {
            return (confirm, summary + l.pick("；整理后多了 shell 符号 ", "; the cleanup added the shell symbols ", "; la limpieza añadió los símbolos de shell ")
                + added.map(String.init).joined(separator: " ") + "\0" + text)
        }
        return (tidied, summary + "\0" + text)
    }
    /// The operators `tidied` has more of than `original`, in a fixed order.
    public static func addedOperators(from original: String, to tidied: String) -> [Character] {
        func counts(_ text: String) -> [Character: Int] { text.reduce(into: [:]) { if operators.contains($1) { $0[$1, default: 0] += 1 } } }
        let before = counts(original), after = counts(tidied)
        return operators.sorted().filter { after[$0, default: 0] > before[$0, default: 0] }
    }

    static func holds(_ p: ShellSyntax.Problem) -> Bool {
        switch p.kind {
        case .unclosedQuote, .unclosedSubstitution, .unclosedParameter, .leadingOperator, .missingCommand: return true
        case .unbalancedParentheses: return p.token == ")"
        case .unbalancedBraces: return p.token == "}"
        case .unmatchedKeyword: return ["fi", "esac", "done"].contains(p.token)
        case .trailingOperator, .unterminatedHeredoc: return false
        }
    }

    // The phone's wording (ShellCleanupText / ShellSyntaxText in the App, and its catalog's English
    // and Spanish).
    static func describe(_ c: ShellCommandCleanup.Change, _ l: HostLanguage = .zh) -> String {
        switch c {
        case .promptMarker: return l.pick("去掉了行首的提示符（$ 或 %）", "Removed the prompt at the start of the line ($ or %)", "Se quitó el indicador al inicio de la línea ($ o %)")
        case .typographicQuotes: return l.pick("弯引号改成了直引号", "Curly quotes changed to straight quotes", "Comillas tipográficas cambiadas a rectas")
        case .typographicDashes: return l.pick("长破折号改成了选项用的 - 或 --", "Replaced long dashes with - or -- for command options",
                                               "Se sustituyeron los guiones largos por - o -- en las opciones del comando")
        case .invisibleSpaces: return l.pick("去掉了不可见空格", "Removed invisible spaces", "Se quitaron espacios invisibles")
        case .lineEndings: return l.pick("统一了换行符", "Normalized line endings", "Se unificaron los saltos de línea")
        case .continuation: return l.pick("修正了续行反斜杠后的空格", "Removed spaces after a line-continuation backslash", "Se quitaron espacios tras una barra invertida de continuación")
        case .trailingSpaces: return l.pick("去掉了行尾空格", "Removed trailing spaces", "Se quitaron espacios al final de línea")
        case .edgeBlankLines: return l.pick("去掉了首尾空行和会直接执行的末尾回车", "Removed leading and trailing blank lines and the final newline that would run the command",
                                            "Se quitaron las líneas vacías del principio y del final y el salto de línea final que ejecutaría el comando")
        case .fullwidth: return l.pick("全角符号改成了半角，去掉了行末句号", "Full-width symbols changed to standard ones; a final full stop removed",
                                       "Símbolos de ancho completo cambiados por los normales; punto final eliminado")
        }
    }
    static func describe(_ p: ShellSyntax.Problem, _ l: HostLanguage = .zh) -> String {
        let t = p.token
        switch p.kind {
        case .unclosedQuote: return t == "`" ? l.pick("反引号 ` 没有闭合", "A backquote ` is not closed", "Falta cerrar una comilla invertida `")
                                             : l.pick("引号 \(t) 没有闭合", "A quote \(t) is not closed", "Falta cerrar una comilla \(t)")
        case .unclosedSubstitution: return l.pick("命令替换 $( 没有闭合", "A command substitution $( is not closed", "Falta cerrar una sustitución de comando $(")
        case .unclosedParameter: return l.pick("变量 ${ 没有闭合", "A variable ${ is not closed", "Falta cerrar una variable ${")
        case .unbalancedParentheses: return t == ")" ? l.pick("多了一个 )，前面没有对应的 (", "An extra ) with no ( before it", "Sobra un ) sin su ( de apertura")
                                                     : l.pick("括号 ( 没有闭合", "Unclosed parenthesis: (", "Falta cerrar un paréntesis (")
        case .unbalancedBraces: return t == "}" ? l.pick("多了一个 }，前面没有对应的 {", "An extra } with no { before it", "Sobra un } sin su { de apertura")
                                                : l.pick("花括号 { 没有闭合", "A brace { is not closed", "Falta cerrar una llave {")
        case .trailingOperator: return t == "\\" ? l.pick("结尾多了续行符（反斜杠）", "An extra line continuation (backslash) at the end", "Sobra una continuación de línea (barra invertida) al final")
                                                  : l.pick("结尾多了 \(t)，后面缺少命令", "An extra \(t) at the end, with no command after it", "Sobra \(t) al final, sin comando después")
        case .leadingOperator: return l.pick("\(t) 前面缺少命令", "No command before \(t)", "Falta un comando antes de \(t)")
        case .missingCommand: return l.pick("\(t) 后面缺少命令", "No command after \(t)", "Falta un comando después de \(t)")
        case .unterminatedHeredoc: return l.pick("heredoc 缺少结束标记 \(t)", "The heredoc has no closing \(t) line", "Al heredoc le falta la línea de cierre \(t)")
        case .unmatchedKeyword: return l.pick("多了 \(t)，前面没有对应的开头", "An extra \(t) with nothing to close", "Sobra un \(t) que no cierra nada")
        }
    }
}
