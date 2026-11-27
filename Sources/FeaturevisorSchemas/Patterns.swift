import Foundation

/// Schema patterns, written for JavaScript's `RegExp` with the `u` flag,
/// compiled to mean the same in ICU's `NSRegularExpression`. Both read code
/// points, so `^.$` takes an emoji in each. Without the rewrites, ICU's `$`
/// matches before a final line break, its `\s` misses the BOM, its `.` refuses
/// U+000B and U+0085, and its `[` nests sets and `&&` and `--` combine them.
/// What the `u` flag rejects, such as an escaped letter without a meaning or a
/// lone brace, does not compile here either, so it fails every value as it
/// does in JavaScript.
///
/// One difference stays: ICU's `\b` treats letters such as `é` as word
/// characters, which lint keeps out of the patterns targets deliver.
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
        let compiled = translate(source).flatMap { try? NSRegularExpression(pattern: $0) }
        lock.lock()
        if cache.count < 4096 { cache[source] = compiled }
        lock.unlock()
        return compiled
    }

    /// Whether a pattern finds a match anywhere in a value, as JavaScript's `test` does.
    static func test(_ regex: NSRegularExpression, _ value: String) -> Bool {
        regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
    }

    /// Characters the `u` flag lets an escape name as themselves, besides `-` in a class.
    private static let syntax: Set<Unicode.Scalar> = ["^", "$", "\\", ".", "*", "+", "?", "(", ")", "[", "]", "{", "}", "|", "/"]

    private enum Atom { case none, character, classEscape }

    private static func isHex(_ scalar: Unicode.Scalar?) -> Bool {
        guard let scalar else { return false }
        return ("0"..."9").contains(scalar) || ("a"..."f").contains(scalar) || ("A"..."F").contains(scalar)
    }

    private static func isAsciiLetter(_ scalar: Unicode.Scalar?) -> Bool {
        guard let scalar else { return false }
        return ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar)
    }

    /// JavaScript's pattern in ICU's syntax, walked by Unicode scalar so a combining
    /// mark never hides a bracket, or nil for one the `u` flag rejects.
    static func translate(_ source: String) -> String? {
        let scalars = Array(source.unicodeScalars)
        var out = ""
        var inClass = false
        // The class's last item, which a dash can make the low end of a range, and whether one waits for its high end.
        var lastAtom = Atom.none
        var rangePending = false
        var index = 0
        func at(_ offset: Int) -> Unicode.Scalar? {
            index + offset < scalars.count ? scalars[index + offset] : nil
        }
        func classItem(_ atom: Atom) -> Bool {
            guard inClass else { return true }
            if rangePending {
                // `u` lets no class, such as `\d`, bound a range.
                if atom == .classEscape || lastAtom == .classEscape { return false }
                lastAtom = .none
                rangePending = false
            } else {
                lastAtom = atom
            }
            return true
        }
        while index < scalars.count {
            let current = scalars[index]
            if current == "\\" {
                guard let code = at(1) else { return nil }
                index += 2
                let classEscape = "dDwWsS".unicodeScalars.contains(code)
                guard classItem(classEscape ? .classEscape : .character) else { return nil }
                switch code {
                case "d": out += inClass ? "0-9" : "[0-9]"
                case "D": out += inClass ? notDigits : "[^0-9]"
                case "w": out += inClass ? "A-Za-z0-9_" : "[A-Za-z0-9_]"
                case "W": out += inClass ? notWord : "[^A-Za-z0-9_]"
                case "s": out += inClass ? spaces : "[\(spaces)]"
                case "S": out += inClass ? notSpaces : "[^\(spaces)]"
                case "v": out += #"\x{0B}"#
                case "b": out += inClass ? #"\x{08}"# : #"\b"#
                case "B":
                    if inClass { return nil }
                    out += #"\B"#
                case "n", "r", "t", "f": out += "\\" + String(code)
                case "c":
                    guard isAsciiLetter(at(0)) else { return nil }
                    out += "\\c" + String(scalars[index])
                    index += 1
                case "x":
                    guard isHex(at(0)), isHex(at(1)) else { return nil }
                    out += "\\x" + String(scalars[index]) + String(scalars[index + 1])
                    index += 2
                case "u":
                    if (0..<4).allSatisfy({ isHex(at($0)) }) {
                        out += "\\u" + scalars[index..<index + 4].map(String.init).joined()
                        index += 4
                    } else if at(0) == "{" {
                        var end = index + 1
                        while end < scalars.count, isHex(scalars[end]) { end += 1 }
                        guard end > index + 1, end < scalars.count, scalars[end] == "}" else { return nil }
                        out += "\\x{" + scalars[index + 1..<end].map(String.init).joined() + "}"
                        index = end + 1
                    } else {
                        return nil
                    }
                case "0":
                    if let next = at(0), ("0"..."9").contains(next) { return nil }
                    out += #"\x{00}"#
                default:
                    if ("1"..."9").contains(code) {
                        // A back reference, which lint refuses in delivered schemas.
                        out += "\\" + String(code)
                    } else if syntax.contains(code) || (inClass && code == "-") {
                        out += "\\" + String(code)
                    } else {
                        // `u` rejects an escape without a meaning, such as `\a` or `\-` outside a class.
                        return nil
                    }
                }
                continue
            }
            if inClass {
                if current == "]" {
                    inClass = false
                    out += "]"
                } else {
                    if current == "-", lastAtom != .none, !rangePending, let next = at(1), next != "]" {
                        rangePending = true
                    } else {
                        guard classItem(.character) else { return nil }
                    }
                    // ICU nests sets on `[` and combines them on `&&` and `--`, where JavaScript reads the characters.
                    if current == "[" || current == "&" || current == "-" && at(1) == "-" {
                        out += "\\" + String(current)
                    } else {
                        out.unicodeScalars.append(current)
                    }
                }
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
                lastAtom = .none
                rangePending = false
                out += "["
                if at(1) == "^" { out += "^"; index += 1 }
            case ".": out += #"[^\n\r\x{2028}\x{2029}]"#
            case "$": out += #"\z"#
            case "{":
                guard let end = quantifierEnd(scalars, index) else { return nil }
                for scalar in scalars[index...end] { out.unicodeScalars.append(scalar) }
                index = end
            case "}", "]": return nil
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
