import Featurevisor
import Foundation

/// A schema node as the datafile holds it.
typealias Node = [String: AnyValue]

/// Values as JSON has them, the way the JavaScript package reads them.
enum JSON {
    static func object(_ value: AnyValue?) -> Node? {
        if case .object(let object)? = value { return object }
        return nil
    }

    static func array(_ value: AnyValue?) -> [AnyValue]? {
        if case .array(let array)? = value { return array }
        return nil
    }

    static func string(_ value: AnyValue?) -> String? {
        if case .string(let string)? = value { return string }
        return nil
    }

    /// A number's value as a double, as JavaScript holds every number.
    static func number(_ value: AnyValue?) -> Double? {
        switch value {
        case .int(let int)?: return Double(int)
        case .double(let double)?: return double
        default: return nil
        }
    }

    static func isFiniteNumber(_ value: AnyValue) -> Bool {
        number(value)?.isFinite == true
    }

    static func isInteger(_ value: AnyValue) -> Bool {
        guard let number = number(value), number.isFinite else { return false }
        return number.rounded() == number
    }

    static func isPrimitive(_ value: AnyValue) -> Bool {
        switch value {
        case .null, .string, .bool: return true
        case .int: return true
        case .double(let double): return double.isFinite
        default: return false
        }
    }

    /// A string's length in code points, as JSON Schema counts it, so an emoji counts one.
    static func codePointLength(_ value: String) -> Int {
        value.unicodeScalars.count
    }

    /// Whether two strings are the same text by unicode scalars, as JavaScript compares code units.
    /// Swift's `==` treats `\u{E9}` and `e\u{301}` as one string, which JSON does not.
    static func sameText(_ first: String, _ second: String) -> Bool {
        first.unicodeScalars.elementsEqual(second.unicodeScalars)
    }

    /// Whether one string comes before another by unicode scalars, which is the order of every SDK,
    /// where Swift's `<` compares canonical equivalents as equal.
    static func precedes(_ first: String, _ second: String) -> Bool {
        first.unicodeScalars.lexicographicallyPrecedes(second.unicodeScalars)
    }

    /// Whether a scalar is white space as JavaScript reads it, the set `\s` matches, which neither
    /// `CharacterSet.whitespacesAndNewlines` nor `trimmingCharacters` agree with: they take U+0085 and
    /// leave U+FEFF out.
    static func isSpace(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x09...0x0D, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF: return true
        default: return false
        }
    }

    /// Text without the white space around it.
    static func trimmed(_ text: String) -> String {
        let scalars = text.unicodeScalars
        guard let first = scalars.firstIndex(where: { !isSpace($0) }) else { return "" }
        let last = scalars.lastIndex(where: { !isSpace($0) })!
        return String(scalars[first...last])
    }

    /// Whether text is empty or all white space.
    static func isBlank(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy(isSpace)
    }

    /// The maps given, one over another, in a new one. Anything that is not a map is passed over.
    static func merged(_ sources: AnyValue?...) -> Node {
        var result: Node = [:]
        for case .object(let source)? in sources { result.merge(source) { _, new in new } }
        return result
    }

    /// Whether JavaScript's `if` takes a value: anything but nothing, `null`, `false`, zero, `NaN` and empty text.
    static func truthy(_ value: AnyValue?) -> Bool {
        switch value {
        case nil, .null?: return false
        case .bool(let bool)?: return bool
        case .string(let text)?: return !text.isEmpty
        case .int(let int)?: return int != 0
        case .double(let double)?: return double != 0 && !double.isNaN
        default: return true
        }
    }

    /// A number that two values share when `same` calls them the same, whatever order their keys came in,
    /// for what keeps an answer per node it was worked out for, where values have no identity.
    static func fingerprint(_ value: AnyValue, depth: Int = 0) -> Int {
        var hasher = Hasher()
        if depth > maxTextDepth { return 0 }
        switch value {
        case .null: hasher.combine(0)
        case .bool(let bool): hasher.combine(bool)
        case .int(let int): hasher.combine(Double(int))
        case .double(let double): hasher.combine(double)
        case .string(let text): hasher.combine(text.unicodeScalars.map(\.value))
        case .array(let items):
            hasher.combine(1)
            for item in items { hasher.combine(fingerprint(item, depth: depth + 1)) }
        case .object(let object):
            hasher.combine(2)
            var total = 0
            for (key, item) in object {
                var entry = Hasher()
                entry.combine(key.unicodeScalars.map(\.value))
                entry.combine(fingerprint(item, depth: depth + 1))
                total = total &+ entry.finalize()
            }
            hasher.combine(total)
        }
        return hasher.finalize()
    }

    /// Text that is the same as another by its scalars, which a `String` is not: Swift's `==` and `hash` take
    /// `\u{E9}` and `e\u{301}` for one string, which JSON does not.
    struct Scalars: Hashable {
        let text: String

        init(_ text: String) { self.text = text }

        static func == (first: Scalars, second: Scalars) -> Bool { first.text.utf8.elementsEqual(second.text.utf8) }

        func hash(into hasher: inout Hasher) {
            var copy = text
            copy.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
        }
    }

    /// How deep `canonicalText` reads a value: two values nested deeper are the same to `uniqueItems`.
    static let maxTextDepth = 1024

    /// A value as text that two values share when `same` calls them the same, so a repeat in a long list is
    /// found in one pass over it. A value nested deeper than `maxTextDepth` ends there, so a hostile one
    /// cannot run the stack out.
    static func canonicalText(_ value: AnyValue, depth: Int = 0) -> String {
        if depth > maxTextDepth { return "…" }
        switch value {
        case .array(let items): return "[" + items.map { canonicalText($0, depth: depth + 1) }.joined(separator: ",") + "]"
        case .object(let object):
            return "{" + sorted(object.keys).map { quote($0) + ":" + canonicalText(object[$0]!, depth: depth + 1) }.joined(separator: ",") + "}"
        case .string(let text): return quote(text)
        default: return text(value)
        }
    }

    /// Strings in scalar order, the one order every place that needs a stable one uses.
    static func sorted<S: Sequence>(_ strings: S) -> [String] where S.Element == String {
        strings.sorted(by: precedes)
    }

    /// Whether a JSON list holds a string, by scalars.
    static func lists(_ list: AnyValue?, _ text: String) -> Bool {
        (array(list) ?? []).contains { if case .string(let item) = $0 { return sameText(item, text) } else { return false } }
    }

    /// Deep equality of JSON values: arrays item by item, objects key by key in any order, numbers by value.
    static func same(_ first: AnyValue?, _ second: AnyValue?) -> Bool {
        switch (first, second) {
        case (nil, nil): return true
        case (.null?, .null?): return true
        case (.string(let a)?, .string(let b)?): return sameText(a, b)
        case (.bool(let a)?, .bool(let b)?): return a == b
        case (.array(let a)?, .array(let b)?):
            return a.count == b.count && zip(a, b).allSatisfy { same($0, $1) }
        case (.object(let a)?, .object(let b)?):
            return a.count == b.count && a.allSatisfy { key, value in b[key] != nil && same(value, b[key]) }
        default:
            if let a = number(first), let b = number(second) { return a == b }
            return false
        }
    }

    /// The kind of a value, as an issue names what it received.
    static func kind(_ value: AnyValue) -> String {
        switch value {
        case .null: return "null"
        case .array: return "array"
        case .object: return "object"
        case .string: return "string"
        case .bool: return "boolean"
        case .int: return "number"
        case .double(let double):
            if double.isFinite { return "number" }
            return double.isNaN ? "NaN" : double > 0 ? "Infinity" : "-Infinity"
        }
    }

    /// A number as JavaScript writes it: `2` for 2.0, `0.0001`, `1e+21`.
    static func numberText(_ value: Double) -> String {
        if value.isNaN { return "NaN" }
        if value.isInfinite { return value > 0 ? "Infinity" : "-Infinity" }
        if value == 0 { return "0" }
        if value.rounded() == value && abs(value) < 1e21 {
            return String(format: "%.0f", value)
        }
        var text = "\(value)"
        let magnitude = abs(value)
        if magnitude >= 1e21 || magnitude < 1e-6 {
            // Swift writes 1e+21 as "1e+21" and 1.5e-07 as "1.5e-07".
            if let range = text.range(of: "e") {
                var mantissa = String(text[..<range.lowerBound])
                if mantissa.hasSuffix(".0") { mantissa.removeLast(2) }
                var exponent = String(text[range.upperBound...])
                let sign = exponent.hasPrefix("-") ? "-" : "+"
                exponent = String(exponent.drop(while: { $0 == "-" || $0 == "+" }).drop(while: { $0 == "0" }))
                text = mantissa + "e" + sign + (exponent.isEmpty ? "0" : exponent)
            }
            return text
        }
        if text.contains("e") {
            // A small number Swift writes with an exponent, such as 1e-05, in full.
            text = String(format: "%.17f", value)
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
            return text
        }
        return text
    }

    static func text(_ value: AnyValue) -> String {
        switch value {
        case .int(let int): return String(int)
        case .double(let double): return numberText(double)
        default: return stringify(value)
        }
    }

    /// JSON text as JavaScript's `JSON.stringify` writes it, for messages.
    static func stringify(_ value: AnyValue?) -> String {
        guard let value else { return "null" }
        switch value {
        case .null: return "null"
        case .bool(let bool): return bool ? "true" : "false"
        case .int(let int): return String(int)
        case .double(let double): return double.isFinite ? numberText(double) : "null"
        case .string(let string): return quote(string)
        case .array(let items): return "[" + items.map { stringify($0) }.joined(separator: ",") + "]"
        case .object(let object):
            // Keys in scalar order, since Swift seeds dictionary order per process.
            return "{" + sorted(object.keys).map { quote($0) + ":" + stringify(object[$0]) }.joined(separator: ",") + "}"
        }
    }

    static func quote(_ string: String) -> String {
        var out = "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{8}": out += "\\b"
            case "\u{C}": out += "\\f"
            default:
                if scalar.value < 0x20 { out += String(format: "\\u%04x", scalar.value) }
                else { out.unicodeScalars.append(scalar) }
            }
        }
        return out + "\""
    }

    /// A value made of JSON, from anything `Encodable`, such as a request's `Codable` struct.
    static func encode<T: Encodable>(_ value: T) throws -> AnyValue {
        if let value = value as? AnyValue { return value }
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(AnyValue.self, from: data)
    }
}
