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
