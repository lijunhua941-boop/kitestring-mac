import Foundation

/// Layer 1 of the terminal assistant: copy-and-paste damage repaired by fixed rules, on the phone,
/// with no model and no subscription. The rules follow shell quoting: only text outside quotes,
/// comments and heredoc bodies is touched, so string contents stay exactly as copied. Each rule
/// only removes what a shell would never want (prompt markers, typographic quote delimiters and
/// option dashes, invisible spaces, line-end spaces, the final newline that would run the command).
public enum ShellCommandCleanup {
    public enum Change: String, Sendable, CaseIterable {
        case promptMarker      // "$ ls" / "% ls" / "❯ ls" on every line
        case typographicQuotes // “x” ‘x’ used as quotes → "x" 'x'
        case typographicDashes // " —foo" / " –x" → " --foo" / " -x"
        case invisibleSpaces   // NBSP, narrow NBSP, zero-width, BOM (outside quotes)
        case lineEndings       // CRLF → LF
        case continuation      // "\ " at a line end → "\"
        case trailingSpaces    // spaces at line ends (outside quotes)
        case edgeBlankLines    // blank lines before/after, and the final newline that would press Return
        case fullwidth         // Chinese input: ｜；－～ → |;-~, "——x" → "--x", a line-final "。" removed
    }
    public struct Result: Equatable, Sendable {
        public let text: String
        public let changes: [Change]
        public var changed: Bool { !changes.isEmpty }
    }

    public static func clean(_ input: String) -> Result {
        var changes: [Change] = []
        func note(_ change: Change) { if !changes.contains(change) { changes.append(change) } }
        var text = input
        let lines = text.components(separatedBy: "\n")
        let content = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        // Only when every command line carries the marker (a pasted transcript of commands);
        // "$HOME" or "%" inside a command are never at the start followed by a space.
        if !content.isEmpty, content.allSatisfy({ promptPrefix($0) != nil }) {
            text = lines.map { line in promptPrefix(line).map { String(line.dropFirst($0)) } ?? line }.joined(separator: "\n")
            note(.promptMarker)
        }
        text = scan(text, note: note)
        var edge = text.components(separatedBy: "\n")
        let before = edge.count
        while let first = edge.first, first.trimmingCharacters(in: .whitespaces).isEmpty, edge.count > 1 { edge.removeFirst() }
        while let last = edge.last, last.trimmingCharacters(in: .whitespaces).isEmpty, edge.count > 1 { edge.removeLast() }
        if edge.count != before { text = edge.joined(separator: "\n"); note(.edgeBlankLines) }
        return Result(text: text, changes: changes)
    }

    private enum Quote: Equatable {
        case none, single, double
        /// A typographic quote turned into `ascii`; the string ends exactly at its partner.
        case converted(closer: Int, ascii: Unicode.Scalar)
    }

    /// One pass over the text with the shell's quoting state. Every rule applies only outside
    /// quotes, comments and heredoc bodies; escaped characters are never touched.
    private static func scan(_ text: String, note: (Change) -> Void) -> String {
        let input = Array(text.unicodeScalars)
        var out: [Unicode.Scalar] = [], escaped: [Bool] = []
        func emit(_ c: Unicode.Scalar, escapedChar: Bool = false) { out.append(c); escaped.append(escapedChar) }
        var state = Quote.none, heredocPending = false, commentOnLine = false, i = 0
        func isLetter(_ k: Int) -> Bool { k < input.count && input[k].properties.isAlphabetic }
        func isASCIILetter(_ k: Int) -> Bool { k < input.count && input[k].isASCII && input[k].properties.isAlphabetic }
        func isBlank(_ c: Unicode.Scalar) -> Bool { c == " " || c == "\t" }
        /// The partner of a typographic opening quote, or nil: unpaired quotes stay as they are.
        /// The pair is used only if the converted string is valid: no ASCII quote of the same kind
        /// inside (it would end the string early) and, for double quotes, the closer not escaped.
        func closer(after k: Int, single: Bool) -> Int? {
            var j = k + 1, backslashes = 0
            while j < input.count {
                let c = input[j], v = c.value
                if single ? (v == 0x2019 && !isLetter(j + 1)) : (v == 0x201D || v == 0x201C) {
                    return !single && backslashes % 2 == 1 ? nil : j
                }
                if c == (single ? "'" : "\"") { return nil }
                backslashes = c == "\\" ? backslashes + 1 : 0
                j += 1
            }
            return nil
        }
        /// Line-end spaces outside quotes. An escaped space is an argument and stays, except right
        /// before a newline, where "\ " was meant as a line continuation.
        func trimLineEnd(beforeNewline: Bool) {
            var count = 0
            while count < out.count, isBlank(out[out.count - 1 - count]), !escaped[out.count - 1 - count] { count += 1 }
            if count > 0 { out.removeLast(count); escaped.removeLast(count); note(.trailingSpaces) }
            // A Chinese full stop typed after the command (not inside a comment, not escaped).
            if !commentOnLine, let last = out.last, last.value == 0x3002, !escaped[out.count - 1] {
                out.removeLast(); escaped.removeLast(); note(.fullwidth)
                var more = 0
                while more < out.count, isBlank(out[out.count - 1 - more]), !escaped[out.count - 1 - more] { more += 1 }
                if more > 0 { out.removeLast(more); escaped.removeLast(more) }
            }
            if beforeNewline, out.count >= 2, escaped[out.count - 1], isBlank(out[out.count - 1]), out[out.count - 2] == "\\" {
                out.removeLast(); escaped.removeLast(); note(.continuation)
            }
        }
        while i < input.count {
            let c = input[i]
            switch state {
            case .none:
                switch c.value {
                case 0x5C: // backslash: the next character is literal
                    emit(c)
                    if i + 1 < input.count { emit(input[i + 1], escapedChar: true); i += 1 }
                case 0x27: emit(c); state = .single
                case 0x22: emit(c); state = .double
                case 0x201C, 0x201D, 0x201E:
                    if let j = closer(after: i, single: false) { emit("\""); state = .converted(closer: j, ascii: "\""); note(.typographicQuotes) }
                    else { emit(c) }
                case 0x2018:
                    if let j = closer(after: i, single: true) { emit("'"); state = .converted(closer: j, ascii: "'"); note(.typographicQuotes) }
                    else { emit(c) }
                case 0x2014 where i + 1 < input.count && input[i + 1].value == 0x2014:
                    // "——force": the Chinese IME's dash pair typed for "--", before a letter.
                    let start = out.last.map { isBlank($0) || $0 == "\n" } ?? true
                    if start, isASCIILetter(i + 2) {
                        emit("-"); emit("-"); note(.fullwidth); i += 2; continue
                    }
                    emit(c); emit(input[i + 1]); i += 2; continue
                case 0x2014, 0x2013:
                    // A dash typed as an option: after a space and before a letter, so prose
                    // ("a — b") and arguments that contain dashes stay as they are.
                    let start = out.last.map { isBlank($0) || $0 == "\n" } ?? true
                    if start, isASCIILetter(i + 1) {
                        for d in (c.value == 0x2014 ? "--" : "-").unicodeScalars { emit(d) }
                        note(.typographicDashes)
                    } else { emit(c) }
                case 0x00A0, 0x202F, 0x2007, 0x3000: emit(" "); note(.invisibleSpaces)
                case 0x200B, 0x200C, 0x200D, 0x2060, 0xFEFF: note(.invisibleSpaces)
                case 0xFF01...0xFF5E where c.value != 0xFF02 && c.value != 0xFF07:
                    // Full-width forms typed with a Chinese input method: ｜ ； － ～ （ ） … are the
                    // ASCII characters a shell needs. ＂ and ＇ stay: an ASCII quote would change
                    // where strings start and end.
                    emit(Unicode.Scalar(c.value - 0xFEE0)!); note(.fullwidth)
                case 0x23 where out.last.map({ isBlank($0) || $0 == "\n" || $0 == ";" }) ?? true:
                    // A comment runs to the end of the line, quotes and all.
                    while i < input.count, input[i] != "\n", input[i] != "\r" { emit(input[i]); i += 1 }
                    commentOnLine = true
                    continue
                case 0x3C where i + 1 < input.count && input[i + 1] == "<" && (i + 2 >= input.count || input[i + 2] != "<") && out.last != "<":
                    emit(c); emit(input[i + 1]); i += 2
                    if i < input.count, input[i] == "-" { emit(input[i]); i += 1 }
                    var k = i
                    while k < input.count, isBlank(input[k]) { k += 1 }
                    // Any word: EOF, 'EOF', "EOF", \EOF, 0, _x…
                    if k < input.count, !"\n\r;&|()<>".unicodeScalars.contains(input[k]), !isBlank(input[k]) { heredocPending = true }
                    continue
                case 0x0D where i + 1 < input.count && input[i + 1] == "\n":
                    note(.lineEndings) // CRLF outside quotes; the LF is handled next
                case 0x0A:
                    trimLineEnd(beforeNewline: true); emit(c); commentOnLine = false
                    // The heredoc body starts here: data, and its terminator must match exactly.
                    if heredocPending { out.append(contentsOf: input[(i + 1)...]); return String(String.UnicodeScalarView(out)) }
                default: emit(c)
                }
            case .single:
                emit(c); if c == "'" { state = .none }
            case .double:
                if c == "\\" { emit(c); if i + 1 < input.count { emit(input[i + 1], escapedChar: true); i += 1 } }
                else { emit(c); if c == "\"" { state = .none } }
            case .converted(let j, let ascii):
                if i == j { emit(ascii); state = .none } else { emit(c) }
            }
            i += 1
        }
        if state == .none { trimLineEnd(beforeNewline: false) }
        return String(String.UnicodeScalarView(out))
    }

    /// Length of a shell prompt marker at the start of a line ("$ ", "% ", "❯ ", "➜ " after
    /// leading spaces), or nil.
    static func promptPrefix(_ line: String) -> Int? {
        let indent = line.prefix { $0 == " " || $0 == "\t" }.count
        let rest = line.dropFirst(indent)
        for marker in ["$ ", "% ", "\u{276F} ", "\u{279C} "] where rest.hasPrefix(marker) {
            return indent + marker.count
        }
        return nil
    }
}

/// Definite shell syntax errors in a command about to be sent to a terminal session: unclosed
/// quotes and expansions, unbalanced brackets, an operator with no command on one side, a heredoc
/// without its terminator, an if/case/loop without its closing word. A scan with the shell's
/// quoting state, not a full parser: when a construct is ambiguous (zsh short forms, case patterns,
/// arithmetic) it reports nothing, because a false report keeps a valid command from being sent.
public enum ShellSyntax {
    public struct Problem: Equatable, Sendable {
        public enum Kind: String, Sendable {
            case unclosedQuote          // token: ' " ` or $'
            case unclosedSubstitution   // $(
            case unclosedParameter      // ${
            case unbalancedParentheses  // ( or )
            case unbalancedBraces       // { or }
            case trailingOperator       // | && || \ at the end
            case leadingOperator        // | && || with no command before it
            case missingCommand         // token: the operator with no command after it
            case unterminatedHeredoc    // token: the terminator word
            case unmatchedKeyword       // token: if/case/for/while/until without its closer, or fi/esac/done without its opener
        }
        public let kind: Kind
        public let token: String
        public init(_ kind: Kind, _ token: String) { self.kind = kind; self.token = token }
    }

    private enum Frame {
        /// Commands: the whole text, a ( ) group or subshell, a $( ) substitution.
        case commands(Level)
        case doubleQuote
        /// ${ … } with nested plain braces counted.
        case parameter(depth: Int)
    }
    private struct Level {
        enum Kind { case top, group, substitution }
        var kind: Kind
        /// (( )) and $(( )): `<<` is a shift there, not a heredoc.
        var arithmetic = false
        var started = false          // a word or group has appeared in this level
        var expectCommand = true     // the next word is in command position
        var needsCommand = false     // after | || &&: something must follow (newlines allowed)
        /// A word, assignment or group since the last separator: `E=0 || E=1` is two commands.
        var hasContent = false
        var lastOperator = ""
    }

    public static func problems(_ text: String) -> [Problem] {
        let c = Array(text.unicodeScalars)
        var found: [Problem] = []
        func report(_ kind: Problem.Kind, _ token: String) {
            let p = Problem(kind, token)
            if !found.contains(p) { found.append(p) }
        }
        var frames: [Frame] = [.commands(Level(kind: .top))]
        var keywords: [(opener: String, closer: String)] = []   // innermost last
        var caseSeen = false, braceDepth = 0, braceGroupSeen = false
        /// After `function name` or `name()`: the next `{` opens the body wherever it stands.
        var functionBody = false
        var heredocs: [(word: String, strip: Bool)] = []
        var word = "", inWord = false, wordQuoted = false
        /// The word being read when a nested command level opened (`x="$(cmd)"`): each level has its own.
        var outerWords: [(word: String, inWord: Bool, quoted: Bool)] = []
        var i = 0
        func openLevel(_ l: Level) {
            outerWords.append((word, inWord, wordQuoted)); word = ""; inWord = false; wordQuoted = false
            frames.append(.commands(l))
        }
        func closeLevel() {
            frames.removeLast()
            if let saved = outerWords.popLast() { word = saved.word; inWord = saved.inWord; wordQuoted = saved.quoted }
        }

        func level() -> Level? { if case .commands(let l) = frames.last { return l }; return nil }
        func setLevel(_ l: Level) { if case .commands = frames.last { frames[frames.count - 1] = .commands(l) } }
        var inArithmetic: Bool {
            frames.contains { if case .commands(let l) = $0 { return l.arithmetic }; return false }
        }
        /// Index after the closing quote of a single-quoted string that starts at `start` (the
        /// opening quote), or nil. `ansi`: $'…', where a backslash escapes the next character.
        func singleQuoteEnd(from start: Int, ansi: Bool) -> Int? {
            var k = start + 1
            while k < c.count {
                if ansi, c[k] == "\\" { k += 2; continue }
                if c[k] == "'" { return k + 1 }
                k += 1
            }
            return nil
        }
        func backtickEnd(from start: Int) -> Int? {
            var k = start + 1
            while k < c.count {
                if c[k] == "\\" { k += 2; continue }
                if c[k] == "`" { return k + 1 }
                k += 1
            }
            return nil
        }
        func endWord() {
            defer { word = ""; inWord = false; wordQuoted = false }
            guard inWord, var l = level() else { return }
            let commandPosition = l.expectCommand
            l.started = true; l.hasContent = true; l.needsCommand = false; l.expectCommand = false
            if !wordQuoted {
                if commandPosition {
                    switch word {
                    case "if": keywords.append(("if", "fi")); l.expectCommand = true
                    case "then", "else", "elif", "do", "!", "time": l.expectCommand = true
                    case "while", "until": keywords.append((word, "done")); l.expectCommand = true
                    case "for", "select", "repeat": keywords.append((word, "done"))
                    case "case": keywords.append(("case", "esac")); caseSeen = true
                    case "function": functionBody = true
                    case "fi", "esac", "done":
                        if keywords.last?.closer == word { keywords.removeLast() } else { report(.unmatchedKeyword, word) }
                    case "{": braceDepth += 1; braceGroupSeen = true; functionBody = false; l.expectCommand = true
                    case "}":
                        if braceDepth > 0 { braceDepth -= 1 } else { report(.unbalancedBraces, "}") }
                    default:
                        // Assignments before a command keep the command position.
                        if word.range(of: #"^[A-Za-z_][A-Za-z0-9_]*(\[[^\]]*\])?\+?="#, options: .regularExpression) != nil {
                            l.expectCommand = true
                        }
                    }
                } else if word == "{", functionBody || !keywords.isEmpty {
                    // A function body, or zsh's short form body (`repeat 2 { … }`, `while x { … }`).
                    braceDepth += 1; braceGroupSeen = true; functionBody = false; l.expectCommand = true
                } else if word == "}", braceDepth > 0 {
                    braceDepth -= 1  // zsh: `{ echo hi }` closes without a separator
                }
            }
            setLevel(l)
        }
        func applyOperator(_ op: String) {
            endWord()
            guard var l = level() else { return }
            switch op {
            case "|", "||", "&&":
                if l.needsCommand { report(.missingCommand, l.lastOperator) }
                else if !l.hasContent { report(.leadingOperator, op) }
                l.needsCommand = true; l.lastOperator = op; l.expectCommand = true
            case ";":
                // A leading ";" is fine in zsh (interactive zsh runs "; ls"); only a gap after | && || is not.
                if l.needsCommand { report(.missingCommand, l.lastOperator) }
                l.needsCommand = false; l.expectCommand = true
            case "&":
                if l.needsCommand { report(.missingCommand, l.lastOperator) }
                l.needsCommand = false; l.expectCommand = true
            default: // ;; ;& ;| (case), newline handled by the caller
                l.needsCommand = false; l.expectCommand = true
            }
            l.hasContent = false
            setLevel(l)
        }
        /// Reads the heredoc terminator after `<<` / `<<-` at i; quotes and backslashes removed.
        func readHeredocWord() {
            var strip = false
            if i < c.count, c[i] == "-" { strip = true; i += 1 }
            while i < c.count, c[i] == " " || c[i] == "\t" { i += 1 }
            var delimiter = ""
            while i < c.count, !" \t\n;&|<>()".unicodeScalars.contains(c[i]) {
                if c[i] == "'" || c[i] == "\"" {
                    let q = c[i]; var k = i + 1
                    while k < c.count, c[k] != q { delimiter.unicodeScalars.append(c[k]); k += 1 }
                    i = min(k + 1, c.count); continue
                }
                if c[i] == "\\", i + 1 < c.count { delimiter.unicodeScalars.append(c[i + 1]); i += 2; continue }
                delimiter.unicodeScalars.append(c[i]); i += 1
            }
            if !delimiter.isEmpty { heredocs.append((delimiter, strip)) }
        }
        /// After a newline: skip the bodies of the heredocs started on the line that just ended.
        func skipHeredocBodies() {
            for doc in heredocs {
                var terminated = false
                while i < c.count {
                    let end = c[i...].firstIndex(of: "\n") ?? c.count
                    var line = String(String.UnicodeScalarView(c[i..<end]))
                    if doc.strip { line = String(line.drop { $0 == "\t" }) }
                    i = min(end + 1, c.count)
                    if line == doc.word { terminated = true; break }
                }
                if !terminated { report(.unterminatedHeredoc, doc.word) }
            }
            heredocs = []
        }

        scan: while i < c.count {
            let x = c[i]
            switch frames.last! {
            case .doubleQuote:
                switch x {
                case "\\": i += 2
                case "\"": frames.removeLast(); i += 1
                case "$" where i + 1 < c.count && c[i + 1] == "(":
                    openLevel(Level(kind: .substitution, arithmetic: i + 2 < c.count && c[i + 2] == "(")); i += 2
                case "$" where i + 1 < c.count && c[i + 1] == "{":
                    frames.append(.parameter(depth: 0)); i += 2
                case "`":
                    guard let end = backtickEnd(from: i) else { report(.unclosedQuote, "`"); break scan }
                    i = end
                default: i += 1
                }
            case .parameter(let depth):
                switch x {
                case "\\": i += 2
                case "'":
                    guard let end = singleQuoteEnd(from: i, ansi: false) else { report(.unclosedQuote, "'"); break scan }
                    i = end
                case "\"": frames.append(.doubleQuote); i += 1
                case "`":
                    guard let end = backtickEnd(from: i) else { report(.unclosedQuote, "`"); break scan }
                    i = end
                case "$" where i + 1 < c.count && c[i + 1] == "(":
                    openLevel(Level(kind: .substitution, arithmetic: i + 2 < c.count && c[i + 2] == "(")); i += 2
                case "$" where i + 1 < c.count && c[i + 1] == "{":
                    frames.append(.parameter(depth: 0)); i += 2
                case "{": frames[frames.count - 1] = .parameter(depth: depth + 1); i += 1
                case "}":
                    if depth == 0 { frames.removeLast() } else { frames[frames.count - 1] = .parameter(depth: depth - 1) }
                    i += 1
                default: i += 1
                }
            case .commands:
                switch x {
                case " ", "\t", "\r":
                    endWord(); i += 1
                case "\n":
                    endWord(); i += 1
                    if var l = level(), !l.needsCommand { l.expectCommand = true; l.hasContent = false; setLevel(l) }
                    skipHeredocBodies()
                case "\\":
                    if i + 1 >= c.count { endWord(); report(.trailingOperator, "\\"); i += 1; break }
                    if c[i + 1] == "\n" { i += 2; break }  // line continuation
                    word.unicodeScalars.append(c[i + 1]); inWord = true; wordQuoted = true; i += 2
                case "'":
                    guard let end = singleQuoteEnd(from: i, ansi: false) else { report(.unclosedQuote, "'"); break scan }
                    inWord = true; wordQuoted = true; i = end
                case "\"":
                    inWord = true; wordQuoted = true; frames.append(.doubleQuote); i += 1
                case "`":
                    guard let end = backtickEnd(from: i) else { report(.unclosedQuote, "`"); break scan }
                    inWord = true; wordQuoted = true; i = end
                case "$" where i + 1 < c.count && c[i + 1] == "'":
                    guard let end = singleQuoteEnd(from: i + 1, ansi: true) else { report(.unclosedQuote, "$'"); break scan }
                    inWord = true; wordQuoted = true; i = end
                case "$" where i + 1 < c.count && c[i + 1] == "(":
                    inWord = true; wordQuoted = true
                    openLevel(Level(kind: .substitution, arithmetic: i + 2 < c.count && c[i + 2] == "(")); i += 2
                case "$" where i + 1 < c.count && c[i + 1] == "{":
                    inWord = true; wordQuoted = true; frames.append(.parameter(depth: 0)); i += 2
                case "#" where !inWord:
                    while i < c.count, c[i] != "\n" { i += 1 }
                case "(":
                    // A subshell, (( )), an array value, a function's (), a zsh glob qualifier.
                    endWord()
                    if var l = level() { l.started = true; l.hasContent = true; l.needsCommand = false; setLevel(l) }
                    let arithmetic = i + 1 < c.count && c[i + 1] == "("
                    openLevel(Level(kind: .group, arithmetic: arithmetic || (level()?.arithmetic ?? false))); i += 1
                case ")":
                    endWord()
                    if let l = level(), l.kind != .top {
                        if l.needsCommand { report(.trailingOperator, l.lastOperator) }
                        let wasSubstitution = l.kind == .substitution
                        closeLevel()
                        if !wasSubstitution, var outer = level() {
                            outer.expectCommand = false
                            if !l.started { functionBody = true }  // name(): a function body follows
                            setLevel(outer)
                        }
                    } else if caseSeen {
                        // A case pattern's ")": the command follows.
                        if var l = level() { l.expectCommand = true; setLevel(l) }
                    } else {
                        report(.unbalancedParentheses, ")")
                    }
                    i += 1
                case "|":
                    if i + 1 < c.count, c[i + 1] == "|" { applyOperator("||"); i += 2 }
                    else if i + 1 < c.count, c[i + 1] == "&" { applyOperator("|"); i += 2 }  // |& pipes stderr too
                    else { applyOperator("|"); i += 1 }
                case "&":
                    if i + 1 < c.count, c[i + 1] == "&" { applyOperator("&&"); i += 2 }
                    else if i + 1 < c.count, c[i + 1] == ">" {
                        endWord(); i += 2   // &> / &>> redirection
                        if i < c.count, c[i] == ">" { i += 1 }
                    } else if i + 1 < c.count, c[i + 1] == "|" || c[i + 1] == "!" { applyOperator("&"); i += 2 } // zsh disown
                    else { applyOperator("&"); i += 1 }
                case ";":
                    if i + 1 < c.count, c[i + 1] == ";" {
                        applyOperator(";;"); i += 2
                        if i < c.count, c[i] == "&" { i += 1 }
                    } else if i + 1 < c.count, c[i + 1] == "&" || c[i + 1] == "|" { applyOperator(";;"); i += 2 }
                    else { applyOperator(";"); i += 1 }
                case "<":
                    if i + 1 < c.count, c[i + 1] == "(" { endWord(); openLevel(Level(kind: .group)); i += 2; break }
                    if i + 1 < c.count, c[i + 1] == "<" {
                        if i + 2 < c.count, c[i + 2] == "<" { endWord(); i += 3; break }  // here-string
                        if inArithmetic { i += 2; break }                                 // shift
                        endWord(); i += 2; readHeredocWord(); break
                    }
                    // A file descriptor written right before (2<, 0<&3) belongs to the operator.
                    if inWord, word.unicodeScalars.allSatisfy({ $0.properties.numericType != nil }) { word = ""; inWord = false; wordQuoted = false }
                    else { endWord() }
                    i += 1
                    if i < c.count, c[i] == "&" || c[i] == ">" { i += 1 }
                case ">":
                    if i + 1 < c.count, c[i + 1] == "(" { endWord(); openLevel(Level(kind: .group)); i += 2; break }
                    if inWord, word.unicodeScalars.allSatisfy({ $0.properties.numericType != nil }) { word = ""; inWord = false; wordQuoted = false }
                    else { endWord() }
                    i += 1
                    while i < c.count, c[i] == ">" { i += 1 }
                    if i < c.count, c[i] == "|" || c[i] == "&" || c[i] == "!" { i += 1 }  // >| >& >!
                default:
                    word.unicodeScalars.append(x); inWord = true; i += 1
                }
            }
        }
        endWord()
        // Whatever is still open at the end, innermost first.
        let unclosedQuote = found.contains { $0.kind == .unclosedQuote }
        if !unclosedQuote {
            for frame in frames.reversed() {
                switch frame {
                case .doubleQuote: report(.unclosedQuote, "\"")
                case .parameter: report(.unclosedParameter, "${")
                case .commands(let l):
                    switch l.kind {
                    case .substitution: report(.unclosedSubstitution, "$(")
                    case .group: if !caseSeen { report(.unbalancedParentheses, "(") }
                    case .top: if l.needsCommand { report(.trailingOperator, l.lastOperator) }
                    }
                }
            }
            if !heredocs.isEmpty { for doc in heredocs { report(.unterminatedHeredoc, doc.word) } }
            if braceDepth > 0 { report(.unbalancedBraces, "{") }
            // zsh's short forms (`if [[ … ]] { … }`, `for x in a b; { … }`) need no closing word.
            if !braceGroupSeen {
                for open in keywords.reversed() { report(.unmatchedKeyword, open.opener) }
            }
        }
        return found
    }
}

/// Commands that delete, overwrite, escalate, stop things or run downloaded code. Shown with a
/// warning and a second confirmation; never a reason to refuse. The model's own risk flag is
/// advisory only. The command is split as a shell would (quotes, escapes, operators, assignments,
/// redirections, command substitution, heredocs); what cannot be parsed asks for confirmation.
public enum ShellCommandRisk {
    public static func isDangerous(_ command: String) -> Bool { check(command, depth: 0) }

    struct Simple { var words: [String] = []; var redirections: [(op: String, target: String)] = [] }
    struct Heredoc { var word: String; var strip: Bool; var quoted: Bool; var owner: [String]? = nil }
    struct Parsed { var pipelines: [[Simple]] = []; var nested: [String] = []; var broken = false }

    static func check(_ command: String, depth: Int) -> Bool {
        guard depth < 4 else { return true }
        if command.range(of: #":\(\)\s*\{\s*:\|:&\s*\};:"#, options: .regularExpression) != nil { return true }
        let parsed = parse(command)
        if parsed.broken { return true }
        if parsed.nested.contains(where: { check($0, depth: depth + 1) }) { return true }
        for pipeline in parsed.pipelines {
            var fetched = false
            for simple in pipeline {
                if dangerous(simple, depth: depth) { return true }
                guard let (name, args) = resolve(simple.words) else { continue }
                if ["curl", "wget"].contains(name) || (name == "base64" && args.contains { ["-d", "--decode", "-D"].contains($0) }) { fetched = true }
                else if fetched, readsScriptFromInput(name, args) { return true }
            }
        }
        return false
    }

    /// A shell or interpreter that runs its standard input: no script operand, `-s` (sh -s args),
    /// or `-` as the script.
    static func readsScriptFromInput(_ name: String, _ args: [String]) -> Bool {
        let shells: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "fish"]
        guard shells.contains(name) || ["python", "python3", "perl", "ruby", "node"].contains(name) else { return false }
        var k = 0
        while k < args.count, args[k].hasPrefix("-"), args[k] != "-", args[k] != "--" {
            if shells.contains(name), !args[k].hasPrefix("--"), args[k].contains("s") { return true }
            if shells.contains(name), !args[k].hasPrefix("--"), args[k].contains("c") { return false } // -c: script in the argument
            k += 1
        }
        if k < args.count, args[k] == "--" { k += 1 }
        return k >= args.count || args[k] == "-"
    }

    /// The command actually run: assignments and wrappers (env, nohup, xargs, time…) skipped.
    static func resolve(_ words: [String]) -> (String, [String])? {
        var k = 0
        let wrappers: Set<String> = ["env", "nohup", "time", "nice", "command", "builtin", "exec", "xargs", "caffeinate", "!", "then", "else", "do", "{", "if", "while", "until", "elif"]
        while k < words.count {
            let w = words[k]
            if w.range(of: #"^[A-Za-z_][A-Za-z0-9_]*\+?="#, options: .regularExpression) != nil { k += 1; continue }
            let base = (w as NSString).lastPathComponent.lowercased()
            if wrappers.contains(base) {
                k += 1
                // Wrapper options (and their values for the common ones that take one).
                while k < words.count, words[k].hasPrefix("-") {
                    if ["-n", "-u", "-I", "-L", "-P", "-s", "-E", "-d", "-S"].contains(words[k]) { k += 1 }
                    k += 1
                }
                continue
            }
            return (base, Array(words[(k + 1)...]))
        }
        return nil
    }

    static func dangerous(_ simple: Simple, depth: Int) -> Bool {
        for r in simple.redirections {
            let target = r.target
            if ["/dev/null", "/dev/stdout", "/dev/stderr", "/dev/tty"].contains(target) || target.hasPrefix("&") { continue }
            if r.op == ">" || r.op == ">|" || r.op == "&>" { return true }
            if r.op == ">>", target.range(of: #"^/(etc|usr|System|Library|bin|sbin|private|var|dev/disk)"#, options: [.regularExpression, .caseInsensitive]) != nil { return true }
        }
        guard let (name, args) = resolve(simple.words) else { return false }
        let flags = args.filter { $0.hasPrefix("-") && $0 != "-" && $0 != "--" }
        func flag(_ letters: String) -> Bool {
            flags.contains { f in !f.hasPrefix("--") && f.dropFirst().contains { letters.contains($0) } }
        }
        func long(_ names: String...) -> Bool { flags.contains { f in names.contains { f == $0 || f.hasPrefix($0 + "=") } } }
        switch name {
        case "sudo", "doas", "su", "dd", "fdisk", "asr", "shred", "srm", "truncate", "wipefs", "shutdown", "reboot", "halt",
             "killall", "pkill", "csrutil", "spctl", "nvram", "systemsetup", "eval":
            return true
        case _ where name.hasPrefix("mkfs") || name.hasPrefix("newfs"): return true
        case "rm":
            // Through xargs, rm deletes whatever arrives on its input.
            let viaXargs = simple.words.contains { ($0 as NSString).lastPathComponent == "xargs" }
            return viaXargs || flag("rRf") || long("--recursive", "--force") || args.contains { ["/", "~", "~/", "*", "/*"].contains($0) }
        case "diskutil":
            let verb = args.first?.lowercased() ?? ""
            return !(["list", "info", "activity", ""].contains(verb) || (["apfs", "cs"].contains(verb) && args.dropFirst().first?.lowercased() == "list"))
        case "chmod": return flag("R") || args.contains { $0.hasSuffix("777") }
        case "chown": return flag("R")
        case "kill": return args.contains { ["-9", "-kill", "-sigkill", "-s9"].contains($0.lowercased()) }
        case "launchctl": return ["unload", "bootout", "remove", "disable"].contains(args.first ?? "")
        case "defaults": return args.first == "delete"
        case "crontab": return flag("r")
        case "rsync": return flags.contains { $0.hasPrefix("--delete") }
        case "find": return args.contains("-delete") || zip(args, args.dropFirst()).contains { $0.0 == "-exec" || $0.0 == "-execdir" ? ["rm", "/bin/rm"].contains($0.1) : false }
        case "docker", "podman":
            let rest = args.filter { !$0.hasPrefix("-") }
            if let first = rest.first, ["system", "volume", "image", "container", "builder", "network"].contains(first), rest.dropFirst().first == "prune" { return true }
            return rest.first == "rmi" || (rest.first == "rm" && flag("f"))
        case "tmux": return args.contains { $0 == "kill-server" || $0 == "kill-session" }
        case "git":
            var k = 0
            while k < args.count, args[k].hasPrefix("-") {
                if ["-C", "-c", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--config-env"].contains(args[k]) { k += 1 }
                k += 1
            }
            guard k < args.count else { return false }
            let sub = args[k], rest = Array(args[(k + 1)...])
            let subFlags = rest.filter { $0.hasPrefix("-") }
            switch sub {
            case "push": return subFlags.contains { ["--force", "-f", "--force-with-lease", "--mirror", "--delete", "-d"].contains($0) || $0.hasPrefix("--force-with-lease=") }
                || rest.contains { $0.hasPrefix("+") || $0.hasPrefix(":") }
            case "reset": return rest.contains("--hard")
            case "clean": return subFlags.contains { !$0.hasPrefix("--") && $0.contains("f") } || rest.contains("--force")
            case "branch": return rest.contains("-D") || (rest.contains { $0 == "-d" || $0 == "--delete" } && rest.contains { $0 == "-f" || $0 == "--force" })
            case "checkout": return rest.contains("-f") || rest.contains("--force") || (rest.firstIndex(of: "--").map { rest.count > $0 + 1 } ?? false)
            case "restore", "filter-branch": return true
            case "stash": return ["drop", "clear"].contains(rest.first ?? "")
            case "reflog": return rest.first == "expire"
            case "update-ref": return rest.contains("-d")
            default: return false
            }
        case "sh", "bash", "zsh", "dash", "ksh", "fish":
            // The script given with -c (also -lc, -ec…) is a command too.
            if let index = args.firstIndex(where: { $0.hasPrefix("-") && !$0.hasPrefix("--") && $0.contains("c") }), index + 1 < args.count {
                return check(args[index + 1], depth: depth + 1)
            }
            return false
        default: return false
        }
    }

    /// The $( ) and backtick substitutions of an unquoted heredoc body (double-quote rules: only
    /// backslash, $( and ` are special); nil if one is not closed. Quotes inside a substitution keep
    /// their meaning, so a quoted ")" does not end it.
    static func substitutions(in text: String) -> [String]? {
        let c = Array(text.unicodeScalars)
        var found: [String] = [], i = 0
        while i < c.count {
            if c[i] == "\\" { i += 2; continue }
            if c[i] == "$", i + 1 < c.count, c[i + 1] == "(" {
                var depth = 1, k = i + 2, quote: Unicode.Scalar? = nil
                while k < c.count {
                    let x = c[k]
                    if let q = quote { if x == "\\", q == "\"" { k += 2; continue }; if x == q { quote = nil } }
                    else if x == "\\" { k += 2; continue }
                    else if x == "'" || x == "\"" { quote = x }
                    else if x == "(" { depth += 1 }
                    else if x == ")" { depth -= 1; if depth == 0 { break } }
                    k += 1
                }
                guard k < c.count else { return nil }
                found.append(String(String.UnicodeScalarView(c[(i + 2)..<k]))); i = k + 1; continue
            }
            if c[i] == "`" {
                guard let end = c[(i + 1)...].firstIndex(of: "`") else { return nil }
                found.append(String(String.UnicodeScalarView(c[(i + 1)..<end]))); i = end + 1; continue
            }
            i += 1
        }
        return found
    }

    /// A small shell lexer: words with quotes and escapes resolved, split into simple commands
    /// at ; & && || | newlines and parentheses; redirections set aside; $( ), backticks and
    /// process substitutions returned for a recursive check; heredoc bodies skipped.
    static func parse(_ text: String) -> Parsed {
        let c = Array(text.unicodeScalars)
        var result = Parsed(), pipeline: [Simple] = [], simple = Simple(), word = "", inWord = false
        var pendingRedirect: String?, heredocs: [Heredoc] = [], pendingHeredoc: Bool? = nil, wordQuoted = false
        var i = 0
        func endWord() {
            guard inWord else { return }
            if let op = pendingRedirect { simple.redirections.append((op, word)); pendingRedirect = nil }
            else if let strip = pendingHeredoc { heredocs.append(Heredoc(word: word, strip: strip, quoted: wordQuoted)); pendingHeredoc = nil }
            else { simple.words.append(word) }
            word = ""; inWord = false; wordQuoted = false
        }
        func endSimple() {
            endWord()
            for k in heredocs.indices where heredocs[k].owner == nil { heredocs[k].owner = simple.words }
            if !simple.words.isEmpty || !simple.redirections.isEmpty { pipeline.append(simple) }; simple = Simple()
        }
        func endPipeline() { endSimple(); if !pipeline.isEmpty { result.pipelines.append(pipeline) }; pipeline = [] }
        /// Index of the `)` closing a `$(` or `(` that opened just before `start`, or nil.
        func matching(from start: Int) -> Int? {
            var depth = 1, k = start, quote: Unicode.Scalar? = nil
            while k < c.count {
                let x = c[k]
                if let q = quote { if x == "\\" && q == "\"" { k += 2; continue }; if x == q { quote = nil } }
                else if x == "\\" { k += 2; continue }
                else if x == "'" || x == "\"" { quote = x }
                else if x == "(" { depth += 1 }
                else if x == ")" { depth -= 1; if depth == 0 { return k } }
                k += 1
            }
            return nil
        }
        while i < c.count {
            let x = c[i]
            switch x {
            case "\\":
                if i + 1 < c.count, c[i + 1] == "\n" { i += 2; continue } // line continuation
                if i + 1 < c.count { word.unicodeScalars.append(c[i + 1]); inWord = true; wordQuoted = true }
                i += 2; continue
            case "'":
                guard let end = c[(i + 1)...].firstIndex(of: "'") else { result.broken = true; return result }
                word.unicodeScalars.append(contentsOf: c[(i + 1)..<end]); inWord = true; wordQuoted = true; i = end + 1; continue
            case "\"":
                var k = i + 1
                while k < c.count, c[k] != "\"" {
                    if c[k] == "\\", k + 1 < c.count { word.unicodeScalars.append(c[k + 1]); k += 2; continue }
                    if c[k] == "$", k + 1 < c.count, c[k + 1] == "(" {
                        guard let end = matching(from: k + 2) else { result.broken = true; return result }
                        result.nested.append(String(String.UnicodeScalarView(c[(k + 2)..<end]))); k = end + 1; continue
                    }
                    if c[k] == "`" {
                        guard let end = c[(k + 1)...].firstIndex(of: "`") else { result.broken = true; return result }
                        result.nested.append(String(String.UnicodeScalarView(c[(k + 1)..<end]))); k = end + 1; continue
                    }
                    word.unicodeScalars.append(c[k]); k += 1
                }
                guard k < c.count else { result.broken = true; return result }
                inWord = true; wordQuoted = true; i = k + 1; continue
            case "$" where i + 1 < c.count && c[i + 1] == "(":
                guard let end = matching(from: i + 2) else { result.broken = true; return result }
                result.nested.append(String(String.UnicodeScalarView(c[(i + 2)..<end])))
                word += "$"; inWord = true; i = end + 1; continue
            case "`":
                guard let end = c[(i + 1)...].firstIndex(of: "`") else { result.broken = true; return result }
                result.nested.append(String(String.UnicodeScalarView(c[(i + 1)..<end]))); word += "$"; inWord = true; i = end + 1; continue
            case "<" where i + 1 < c.count && c[i + 1] == "(", ">" where i + 1 < c.count && c[i + 1] == "(":
                guard let end = matching(from: i + 2) else { result.broken = true; return result }
                result.nested.append(String(String.UnicodeScalarView(c[(i + 2)..<end]))); word += "/dev/fd/0"; inWord = true; i = end + 1; continue
            case "#" where !inWord:
                while i < c.count, c[i] != "\n" { i += 1 }
                continue
            case " ", "\t": endWord(); i += 1; continue
            case "\n":
                endPipeline(); i += 1
                // Heredoc bodies, up to each terminator line. A body a shell or interpreter reads
                // as its script is checked as a command; an unquoted body still runs its $( ).
                for doc in heredocs {
                    var body: [String] = [], terminated = false
                    while i < c.count {
                        let lineEnd = c[i...].firstIndex(of: "\n") ?? c.count
                        var line = String(String.UnicodeScalarView(c[i..<lineEnd]))
                        if doc.strip { line = String(line.drop { $0 == "\t" }) }
                        i = min(lineEnd + 1, c.count)
                        if line == doc.word { terminated = true; break }
                        body.append(line)
                    }
                    if !terminated { result.broken = true }
                    let text = body.joined(separator: "\n")
                    if let owner = doc.owner, let (name, args) = resolve(owner), readsScriptFromInput(name, args) {
                        if ["sh", "bash", "zsh", "dash", "ksh", "fish"].contains(name) { result.nested.append(text) } else { result.broken = true }
                    } else if !doc.quoted {
                        guard let inner = substitutions(in: text) else { result.broken = true; return result }
                        result.nested += inner
                    }
                }
                heredocs = []; continue
            case "&" where i + 1 < c.count && c[i + 1] == ">":
                endWord(); pendingRedirect = "&>"; i += 2
                if i < c.count, c[i] == ">" { i += 1 }
                continue
            case "|":
                // a | b stays one pipeline; a || b starts a new one.
                if i + 1 < c.count, c[i + 1] == "|" { endPipeline(); i += 2 } else { endSimple(); i += 1 }
                continue
            case ";", "&", "(", ")":
                endPipeline(); i += 1; continue
            case "{" where !inWord, "}" where !inWord:
                endSimple(); i += 1; continue
            case ">", "<":
                // An fd number written just before (2>, 1>) belongs to the operator, not a word.
                if inWord, word.allSatisfy(\.isNumber) { word = ""; inWord = false } else { endWord() }
                var op = String(x); i += 1
                if x == "<", i < c.count, c[i] == "<" {
                    i += 1
                    if i < c.count, c[i] == "<" { i += 1; pendingRedirect = "<<<"; continue }
                    var strip = false
                    if i < c.count, c[i] == "-" { strip = true; i += 1 }
                    pendingHeredoc = strip; continue
                }
                while i < c.count, c[i] == ">" || c[i] == "|" || c[i] == "&" { op.unicodeScalars.append(c[i]); i += 1 }
                if op.hasSuffix("&") {
                    // >&2, 2>&1, >&-: duplicating or closing a descriptor; >&file writes a file.
                    var k = i
                    while k < c.count, c[k].properties.numericType != nil || c[k] == "-" { k += 1 }
                    if k > i, k == c.count || !(c[k].isASCII && (c[k].properties.isAlphabetic || c[k] == "." || c[k] == "/" || c[k] == "_")) {
                        i = k; continue
                    }
                    pendingRedirect = ">"; continue
                }
                pendingRedirect = op == ">>" || op == ">" || op == ">|" ? op : "<"; continue
            default:
                word.unicodeScalars.append(x); inWord = true; i += 1; continue
            }
        }
        endPipeline()
        if pendingRedirect != nil { result.broken = true }
        return result
    }
}
