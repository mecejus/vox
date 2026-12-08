import Foundation

/// Joining the chunks of one long dictation into text that reads as if it
/// had been transcribed in one piece.
public enum Seam {
    /// The end of `text`, at most `maxChars` long and starting on a word,
    /// as context for the next chunk. Prefers to start at a sentence.
    public static func context(_ text: String, maxChars: Int) -> String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count > maxChars, maxChars > 0 else { return maxChars > 0 ? t : "" }
        var tail = String(t.suffix(maxChars))
        // Start after a sentence end if there is one in the first half,
        // else after the first space, so no word is cut in half.
        let half = tail.index(tail.startIndex, offsetBy: tail.count / 2)
        if let r = tail[..<half].range(of: #"[.!?]\s+"#, options: .regularExpression) {
            tail = String(tail[r.upperBound...])
        } else if let sp = tail.firstIndex(where: \.isWhitespace) {
            tail = String(tail[tail.index(after: sp)...])
        }
        return tail.trimmingCharacters(in: .whitespaces)
    }

    /// `next` without the words it repeats from the end of `previous`. The
    /// audio overlap at a cut, or the context itself, can make the model say
    /// the last word or few again. A single repeated word is dropped only
    /// when it has five letters or more, so a short word said twice on
    /// purpose ("that that", "no no") is kept.
    public static func dropRepeat(previous: String, next: String, maxWords: Int = 4) -> String {
        let prev = previous.split(whereSeparator: \.isWhitespace).suffix(maxWords).map(norm)
        let words = next.split(whereSeparator: \.isWhitespace)
        let limit = min(maxWords, prev.count, words.count)
        guard limit > 0 else { return next }
        for k in stride(from: limit, through: 1, by: -1) {
            let a = Array(prev.suffix(k))
            let b = words.prefix(k).map(norm)
            guard a == b, !a.contains("") else { continue }
            if k == 1, a[0].count < 5 { continue }
            return words.dropFirst(k).joined(separator: " ")
        }
        return next
    }

    static func norm<S: StringProtocol>(_ w: S) -> String {
        String(w.lowercased().filter { $0.isLetter || $0.isNumber })
    }
}
