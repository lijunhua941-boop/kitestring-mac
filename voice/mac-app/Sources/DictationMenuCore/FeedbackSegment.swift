import Foundation

/// UTF-16 helpers: Accessibility ranges (AXSelectedTextRange) are NSString/UTF-16 offsets.
public enum UTF16Text {
    public static func length(_ s: String) -> Int { (s as NSString).length }

    public static func slice(_ s: String, _ location: Int, _ length: Int) -> String? {
        let ns = s as NSString
        guard location >= 0, length >= 0, location + length <= ns.length else { return nil }
        return ns.substring(with: NSRange(location: location, length: length))
    }
}

/// Where a dictation was inserted inside a text field, plus a little surrounding context, so that
/// later we can find out what the user finally kept in that region.
public struct InsertionSnapshot: Equatable, Sendable {
    public let start: Int        // UTF-16 offset of the inserted text
    public let length: Int       // UTF-16 length of the inserted text
    public let totalLength: Int  // UTF-16 length of the whole field right after insertion
    public let prefix: String    // context immediately before the insertion
    public let suffix: String    // context immediately after the insertion

    public static let maxSegment = 6000

    public init?(value: String, start: Int, length: Int, context: Int = 48) {
        let total = UTF16Text.length(value)
        guard start >= 0, length >= 0, start + length <= total else { return nil }
        let p = min(context, start)
        let s = min(context, total - start - length)
        guard let prefix = UTF16Text.slice(value, start - p, p),
              let suffix = UTF16Text.slice(value, start + length, s) else { return nil }
        self.start = start
        self.length = length
        self.totalLength = total
        self.prefix = prefix
        self.suffix = suffix
    }

    /// The text that now occupies the insertion region of `newValue`, or nil when the field changed in a way
    /// that makes the region ambiguous (edits outside the region, context gone, implausible growth, too long).
    public func finalSegment(in newValue: String) -> String? {
        let newTotal = UTF16Text.length(newValue)
        let newLength = length + (newTotal - totalLength)
        guard newLength >= 0, start + newLength <= newTotal else { return nil }
        // Growth far beyond the dictation most likely means the user kept typing after it, not that they edited it.
        guard newLength <= max(length * 2, length + 40), newLength <= Self.maxSegment else { return nil }
        let p = UTF16Text.length(prefix), s = UTF16Text.length(suffix)
        guard UTF16Text.slice(newValue, start - p, p) == prefix,
              UTF16Text.slice(newValue, start + newLength, s) == suffix else { return nil }
        return UTF16Text.slice(newValue, start, newLength)
    }
}
