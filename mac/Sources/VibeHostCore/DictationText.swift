import Foundation

// Text rules of voice input, shared by the App (VibeTermKit) and the Mac helper (symlinked into
// mac/Sources/VibeHostCore), and kept equal to the web surfaces' voice/service/stream-core.mjs:
// the cases both sides test are in voice/shared/guard-cases.json.
public enum DictationText {
    /// Same joining rule as the dictation service: a space only between Latin words. Latin means
    /// the Latin script, accented letters included (café + mañana, el + árbol; build 51), and a
    /// Spanish sentence may open with ¿ or ¡. Punctuation that ends a phrase counts as the end of a
    /// word (Hello: world, (see above) then, «sí» y), an opening bracket or quote as a start (build 52).
    /// Straight quotes " ' have no direction (He said " + hello"), so they get no space either way.
    public static func join(_ a: String, _ b: String) -> String {
        let a = a.trimmingCharacters(in: .whitespacesAndNewlines), b = b.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        return a + (endsLatin(a) && startsLatin(b) ? " " : "") + b
    }
    private static let latinEnd = try! NSRegularExpression(pattern: "[\\p{Latin}\\p{M}0-9.,!?:;%)\\]}»”’]\\z")
    private static let latinStart = try! NSRegularExpression(pattern: "\\A[\\p{Latin}0-9¿¡(\\[«“]")
    private static func test(_ re: NSRegularExpression, _ s: String) -> Bool {
        re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }
    /// Ends in a Latin letter or digit, or punctuation closing a phrase (. , ! ? : ; % ) ] } » ” ’):
    /// a following Latin word needs a space.
    public static func endsLatin(_ s: String) -> Bool { test(latinEnd, s) }
    /// Starts with a Latin letter or digit, Spanish ¿ ¡, or an opening ( [ « “.
    public static func startsLatin(_ s: String) -> Bool { test(latinStart, s) }

    // Protected tokens: what a polish must never change. Backticked spans, URLs, paths, flags,
    // dotted/underscored identifiers, camelCase names, numbers (with % and separators). A space
    // before % (Spanish/French "50 %", ordinary or no-break) is typography: the token is "50%".
    private static let token = try! NSRegularExpression(pattern:
        "`[^`\\n]+`|https?://\\S+|(?:~|\\.{1,2})?/[A-Za-z0-9_.\\-~/]+|(?<![A-Za-z0-9_-])--?[A-Za-z][A-Za-z0-9_-]*|(?<![A-Za-z0-9_])[A-Za-z_][A-Za-z0-9_]*(?:[._][A-Za-z0-9_]+)+(?![A-Za-z0-9_])|(?<![A-Za-z0-9_])[a-z]+[A-Z][A-Za-z0-9_]*(?![A-Za-z0-9_])|[0-9]+(?:[.,:][0-9]+)*(?:[ \\u00A0\\u202F]?%)?")
    private static func spans(_ text: String) -> [(token: String, range: Range<String.Index>)] {
        token.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { m in
            guard let r = Range(m.range, in: text) else { return nil }
            let t = String(text[r])
            return (t.hasSuffix("%") ? t.filter { $0 != " " && $0 != "\u{00A0}" && $0 != "\u{202F}" } : t, r)
        }
    }
    private static func tokens(_ text: String) -> [String] { spans(text).map(\.token) }
    public static func protectedTokens(_ text: String) -> [String] {
        var seen = Set<String>(), out: [String] = []
        for t in tokens(text) where seen.insert(t).inserted { out.append(t) }
        return out
    }
    private static func tally(_ text: String) -> [String: Int] {
        var out: [String: Int] = [:]
        for t in tokens(text) { out[t, default: 0] += 1 }
        return out
    }
    /// The polished text keeps every protected token of the original as a whole token, as often as
    /// the original has it (10 → 100, /tmp/a → /tmp/abc, --force → --forceful are changes);
    /// otherwise the original wins. One exception: a spoken self-correction ("3点，呃，不对，是4点",
    /// "at 3, I mean 4", "a las 3, perdón, a las 4") may drop the corrected token; see `corrected`.
    /// (App/Murmur only: the web's stream-core guard and voice/shared/guard-cases.json predate it.)
    public static func guardPolish(original: String, polished: String?) -> (text: String, kept: Bool, lost: [String]) {
        guard let polished, !polished.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return (original, false, []) }
        let before = tally(original), after = tally(polished)
        let lost = protectedTokens(original).filter { (after[$0] ?? 0) < (before[$0] ?? 0) }
        if lost.isEmpty { return (polished, true, []) }
        let fixes = corrected(original: original, polished: polished, before: before, after: after)
        let explained = lost.allSatisfy { (fixes[$0] ?? 0) >= (before[$0] ?? 0) - (after[$0] ?? 0) }
        return explained ? (polished, true, []) : (original, false, lost)
    }

    // Self-corrections. A protected token X counts as corrected when, in the original, the next
    // protected token Y comes after a correction cue: the cue starts within 30 characters after X,
    // nothing ends the sentence in between, Y follows the cue within 12 characters, Y is of the
    // same kind (number for number, name-like for name-like) and differs from X. Y must be kept by
    // the polish (as often as the original has it) and stand where X stood: the two letters before
    // X (fillers skipped) end the text before Y in the polish, or, with none, the letter after X
    // follows Y. Weak cues (不是 / no / not), which are also plain negation ("3点，不是4点" says 3, not
    // 4), count only when punctuation follows them ("3点，不是，4点", "3, no, 4").
    private static let strongCue = try! NSRegularExpression(pattern:
        "不对|错了|改成|应该是|我是说|更正|(?<![\\p{Latin}])(?:i mean|sorry|correction|actually|make that|perd[oó]n|digo|mejor dicho|corrijo)(?![\\p{Latin}])", // l10n-ignore: spoken correction cues
        options: [.caseInsensitive])
    private static let weakCue = try! NSRegularExpression(pattern:
        "(?:不是|(?<![\\p{Latin}])(?:no|not)(?![\\p{Latin}]))(?=\\s*[，,、：:；;—])", options: [.caseInsensitive]) // l10n-ignore: spoken correction cues
    private static let sentenceEnd = try! NSRegularExpression(pattern: "[。！？!?\\n]|\\.(?=\\s|$)")
    private static func isNumber(_ t: String) -> Bool { t.first?.isNumber == true }
    private static func anchorLetters(_ s: Substring) -> [Character] {
        s.filter { ($0.isLetter || $0.isNumber) && !"嗯呃啊哦".contains($0) }.lowercased().map { $0 } // l10n-ignore: filler sounds, never shown
    }
    private static func corrected(original: String, polished: String, before: [String: Int], after: [String: Int]) -> [String: Int] {
        let src = spans(original), out = spans(polished)
        var fixes: [String: Int] = [:]
        for i in src.indices.dropLast() {
            let x = src[i], y = src[i + 1]
            guard x.token != y.token, isNumber(x.token) == isNumber(y.token), (after[y.token] ?? 0) >= (before[y.token] ?? 0) else { continue }
            let gap = String(original[x.range.upperBound..<y.range.lowerBound])
            let whole = NSRange(gap.startIndex..., in: gap)
            guard sentenceEnd.firstMatch(in: gap, range: whole) == nil else { continue }
            let cues = (strongCue.matches(in: gap, range: whole) + weakCue.matches(in: gap, range: whole)).compactMap { Range($0.range, in: gap) }
            guard cues.contains(where: { gap.distance(from: gap.startIndex, to: $0.lowerBound) <= 30 && gap.distance(from: $0.upperBound, to: gap.endIndex) <= 12 }) else { continue }
            let left = Array(anchorLetters(original[..<x.range.lowerBound]).suffix(2))
            let right = Array(anchorLetters(original[x.range.upperBound...]).prefix(1))
            let placed = out.contains { o in
                guard o.token == y.token else { return false }
                if !left.isEmpty { return anchorLetters(polished[..<o.range.lowerBound]).suffix(2).elementsEqual(left) }
                if !right.isEmpty { return anchorLetters(polished[o.range.upperBound...]).prefix(1).elementsEqual(right) }
                return true
            }
            if placed { fixes[x.token, default: 0] += 1 }
        }
        return fixes
    }

    /// `text` replaces value[range] (UTF-16 offsets, as UITextView reports them). A space separates
    /// it from a Latin word or punctuation right before or after it; Chinese needs none. Returns the
    /// new value, where the inserted text starts and the caret after it (UTF-16 offsets).
    // Did a second recognition drop speech the first one has? The gateway's polish rule
    // (voice/service/text.mjs condenseCheck, without its numeric self-correction exception): less
    // than half the letters, or a sentence of 14+ distinct character pairs (fillers removed) whose
    // pairs mostly vanished. Whisper's one-piece decode of a long recording can skip whole sentences
    // after a long pause, which the 30-second live windows keep (voice/tools/bench_longform_app.mjs).
    private static let spokenNoise = try! NSRegularExpression(pattern:
        "嗯|呃|啊|哦|那个|然后|所谓的?|反正|就是说|就是|另外一个事情|还有一个事情?|还有就是|再回到|回到刚才|刚才说的|我再说一遍|前面说过了?|我刚才前面说过了?|我跟你说一下|的话") // l10n-ignore: filler words matched in transcripts
    private static func core(_ s: String) -> [Character] {
        Array(s.filter { $0.unicodeScalars.allSatisfy { CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0) } })
    }
    private static func pairs(_ c: [Character]) -> [String] { c.count < 2 ? [] : (0..<(c.count - 1)).map { String(c[$0]) + String(c[$0 + 1]) } }
    /// Sentences: at 。！？!? and line ends, at ， when 20+ characters of the line follow, and at a
    /// "." before a space or the end (not 3.5, not e.g./etc./Sr./Dra.); a Spanish ¿ or ¡ opens one
    /// (build 52, as text.mjs SENTENCE).
    private static let abbreviations = ["e.g", "i.e", "etc", "vs", "mr", "mrs", "ms", "dr", "dra", "sr", "sra", "srta", "ud", "uds", "p.ej", "aprox", "approx"]
    private static func abbreviated(_ s: String) -> Bool {
        let lower = s.lowercased()
        return abbreviations.contains { a in
            guard lower.hasSuffix(a) else { return false }
            return lower.dropLast(a.count).last.map { !$0.isLetter } ?? true
        }
    }
    private static func sentences(_ s: String) -> [String] {
        var out: [String] = [], cur = ""
        let chars = Array(s)
        for (i, ch) in chars.enumerated() {
            if "。！？!?\n".contains(ch) { out.append(cur); cur = ""; continue }
            if ch == "，", chars[(i + 1)...].prefix(20).prefix(while: { $0 != "\n" }).count >= 20 { out.append(cur); cur = ""; continue }
            if ch == ".", i + 1 == chars.count || chars[i + 1].isWhitespace, !abbreviated(cur) { out.append(cur); cur = ""; continue }
            if ch == "¿" || ch == "¡" { out.append(cur); cur = "" }
            cur.append(ch)
        }
        out.append(cur)
        return out
    }
    // English/Spanish: letter pairs (th, er, de) are everywhere, so a deleted sentence without Chinese
    // may still look kept; it is also judged by its word pairs (do not, not delete, the backup) when
    // it has four or more. A shorter one ("Encrypt backup volumes.") keeps the letter-pair rule only (build 52).
    private static let latinWord = try! NSRegularExpression(pattern: "[\\p{Latin}\\p{M}']+")
    private static let latinLetter = try! NSRegularExpression(pattern: "\\p{Latin}")
    private static let han = try! NSRegularExpression(pattern: "\\p{Han}")
    private static let fillers: Set<String> = ["um", "uh", "uhm", "erm", "hmm", "eh", "ehm", "mm", "mmm"]
    private static func wordPairs(_ s: String) -> [String] {
        let lower = s.lowercased().replacingOccurrences(of: "’", with: "'")
        let words = latinWord.matches(in: lower, range: NSRange(lower.startIndex..., in: lower)).compactMap { m -> String? in
            guard let r = Range(m.range, in: lower) else { return nil }
            let w = String(lower[r])
            return test(latinLetter, w) && !fillers.contains(w) ? w : nil
        }
        return words.count < 2 ? [] : (0..<(words.count - 1)).map { words[$0] + " " + words[$0 + 1] }
    }
    public static func droppedSentences(original: String, revised: String) -> [String] {
        let src = core(original), out = core(revised)
        guard src.count >= 150 else { return [] }
        let have = Set(pairs(out)), haveWords = Set(wordPairs(revised))
        return sentences(original).compactMap { sentence in
            let ns = sentence as NSString
            let quiet = spokenNoise.stringByReplacingMatches(in: sentence, range: NSRange(location: 0, length: ns.length), withTemplate: "")
            let p = Set(pairs(core(quiet)))
            guard p.count >= 14 else { return nil }
            var gone = Double(p.filter(have.contains).count) / Double(p.count) < 0.3
            if !gone, !test(han, sentence) {
                let w = Set(wordPairs(quiet))
                if w.count >= 4 { gone = Double(w.filter(haveWords.contains).count) / Double(w.count) < 0.3 }
            }
            return gone ? String(sentence.trimmingCharacters(in: .whitespaces).prefix(40)) : nil
        }
    }
    public static func dropsSpeech(original: String, revised: String) -> Bool {
        let src = core(original), out = core(revised)
        if !src.isEmpty, Double(out.count) / Double(src.count) < 0.5 { return true }
        return !droppedSentences(original: original, revised: revised).isEmpty
    }
    public static func insert(_ text: String, into value: String, at range: NSRange?) -> (value: String, start: Int, caret: Int) {
        let piece = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let ns = value as NSString
        let total = ns.length
        var r = range ?? NSRange(location: total, length: 0)
        r.location = max(0, min(r.location, total)); r.length = max(0, min(r.length, total - r.location))
        guard !piece.isEmpty else { return (value, r.location + r.length, r.location + r.length) }
        let before = r.location > 0 ? ns.substring(with: NSRange(location: r.location - 1, length: 1)) : ""
        let after = r.location + r.length < total ? ns.substring(with: NSRange(location: r.location + r.length, length: 1)) : ""
        func matches(_ s: String, _ pattern: String) -> Bool { s.range(of: pattern, options: .regularExpression) != nil }
        // Latin script, accented letters included (build 51).
        let latin: (String) -> Bool = { matches($0, "^[\\p{Latin}\\p{M}0-9.,;:!?)\\]\"']$") }
        let lead = latin(before) && matches(piece, "^[\\p{Latin}0-9(\"'\\[¿¡]") ? " " : ""
        // No space before punctuation that closes the phrase: "Hello" + world before "." is "Hello world." (build 52).
        let trail = matches(after, "^[\\p{Latin}\\p{M}0-9\"'¿¡]$") && matches(piece, "[\\p{Latin}\\p{M}0-9.,;:!?)\"'\\]]$") ? " " : ""
        let inserted = lead + piece + trail
        let out = ns.replacingCharacters(in: r, with: inserted)
        let start = r.location + (lead as NSString).length
        return (out, start, start + (piece as NSString).length)
    }
}
