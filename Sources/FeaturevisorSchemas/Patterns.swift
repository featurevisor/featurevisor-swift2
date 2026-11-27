import Foundation

/// Schema patterns, written for JavaScript's `RegExp` without flags, compiled to
/// mean the same in ICU's `NSRegularExpression`. Without the rewrites, ICU's `$`
/// matches before a final line break, its `\s` misses the BOM, its `.` refuses
/// U+000B and U+0085, its `[` nests sets and `&&` and `--` combine them, and its
/// `{` fails where JavaScript reads a literal brace.
///
/// Two differences stay: JavaScript without flags reads a string in UTF-16
/// units, so `^.$` refuses an emoji there and accepts it here, and ICU's `\b`
/// treats letters such as `é` as word characters.
enum Patterns {
    /// JavaScript's whitespace and line terminators, for `\s`.
    private static let spaces = #"\t\n\x{0B}\f\r \x{A0}\x{1680}\x{2000}-\x{200A}\x{2028}\x{2029}\x{202F}\x{205F}\x{3000}\x{FEFF}"#
    /// Everything else, for `\S` inside a class.
    private static let notSpaces = #"\x{0}-\x{8}\x{E}-\x{1F}\x{21}-\x{9F}\x{A1}-\x{167F}\x{1681}-\x{1FFF}\x{200B}-\x{2027}\x{202A}-\x{202E}\x{2030}-\x{205E}\x{2060}-\x{2FFF}\x{3001}-\x{FEFE}\x{FF00}-\x{10FFFF}"#
    private static let notDigits = #"\x{0}-\x{2F}\x{3A}-\x{10FFFF}"#
    private static let notWord = #"\x{0}-\x{2F}\x{3A}-\x{40}\x{5B}-\x{5E}\x{60}\x{7B}-\x{10FFFF}"#

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: NSRegularExpression?] = [:]

    /// The pattern compiled, or nil when ICU cannot compile it.
    static func compile(_ source: String) -> NSRegularExpression? {
        lock.lock()
        if let cached = cache[source] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let compiled = try? NSRegularExpression(pattern: translate(source))
        lock.lock()
        if cache.count < 4096 { cache[source] = compiled }
        lock.unlock()
        return compiled
    }

    /// Whether a pattern finds a match anywhere in a value, as JavaScript's `test` does.
    static func test(_ regex: NSRegularExpression, _ value: String) -> Bool {
        regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
    }

    /// JavaScript's pattern in ICU's syntax, walked by Unicode scalar so a combining mark never hides a bracket.
    static func translate(_ source: String) -> String {
        let scalars = Array(source.unicodeScalars)
        var out = ""
        var inClass = false
        var index = 0
        func at(_ offset: Int) -> Unicode.Scalar? {
            index + offset < scalars.count ? scalars[index + offset] : nil
        }
        while index < scalars.count {
            let current = scalars[index]
            if current == "\\", let code = at(1) {
                index += 2
                switch code {
                case "d": out += inClass ? "0-9" : "[0-9]"
                case "D": out += inClass ? notDigits : "[^0-9]"
                case "w": out += inClass ? "A-Za-z0-9_" : "[A-Za-z0-9_]"
                case "W": out += inClass ? notWord : "[^A-Za-z0-9_]"
                case "s": out += inClass ? spaces : "[\(spaces)]"
                case "S": out += inClass ? notSpaces : "[^\(spaces)]"
                case "v": out += #"\x{0B}"#
                case "b": out += inClass ? #"\x{08}"# : #"\b"#
                case "B": out += inClass ? "B" : #"\B"#
                case "n", "r", "t", "f", "c", "x", "u": out += "\\" + String(code)
                case "0":
                    if let next = at(0), CharacterSet.decimalDigits.contains(next) { out += "\\0" } else { out += #"\x{00}"# }
                default:
                    if CharacterSet.decimalDigits.contains(code) {
                        // A back reference, which lint refuses in delivered schemas.
                        out += "\\" + String(code)
                    } else if CharacterSet.letters.contains(code) {
                        // Without flags JavaScript reads an unknown escape, such as `\p`, as the letter.
                        out.unicodeScalars.append(code)
                    } else {
                        out += "\\" + String(code)
                    }
                }
                continue
            }
            if inClass {
                if current == "]" { inClass = false; out += "]" }
                // ICU nests sets on `[` and combines them on `&&` and `--`, where JavaScript reads the characters.
                else if current == "[" || current == "&" { out += "\\" + String(current) }
                else if current == "-", at(1) == "-" { out += "\\-" }
                else { out.unicodeScalars.append(current) }
                index += 1
                continue
            }
            switch current {
            case "[":
                if at(1) == "^", at(2) == "]" {
                    // Any character, as JavaScript reads an empty negated class.
                    out += #"[\x{0}-\x{10FFFF}]"#
                    index += 3
                    continue
                }
                if at(1) == "]" {
                    // Nothing, as JavaScript reads an empty class.
                    out += "(?!)"
                    index += 2
                    continue
                }
                inClass = true
                out += "["
                if at(1) == "^" { out += "^"; index += 1 }
            case ".": out += #"[^\n\r\x{2028}\x{2029}]"#
            case "$": out += #"\z"#
            case "{":
                if let end = quantifierEnd(scalars, index) {
                    for scalar in scalars[index...end] { out.unicodeScalars.append(scalar) }
                    index = end
                } else {
                    out += "\\{"
                }
            case "}": out += "\\}"
            default: out.unicodeScalars.append(current)
            }
            index += 1
        }
        return out
    }

    /// Where a `{` that starts `{n}`, `{n,}` or `{n,m}` ends, which JavaScript reads as a quantifier.
    private static func quantifierEnd(_ scalars: [Unicode.Scalar], _ start: Int) -> Int? {
        var index = start + 1
        var digits = 0
        func isDigit(_ at: Int) -> Bool { at < scalars.count && ("0"..."9").contains(scalars[at]) }
        while isDigit(index) { index += 1; digits += 1 }
        guard digits > 0, index < scalars.count else { return nil }
        if scalars[index] == "}" { return index }
        guard scalars[index] == "," else { return nil }
        index += 1
        while isDigit(index) { index += 1 }
        return index < scalars.count && scalars[index] == "}" ? index : nil
    }
}
