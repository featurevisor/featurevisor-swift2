import Featurevisor
import Foundation

/// Field paths as form libraries write them: `address.city`, `items.0.name`, `items[].name`, `labels.*`.
enum Paths {
    /// One step of a field path: an object key, an array index, every item, or every value of an open object.
    enum Step: Equatable, Sendable {
        case key(String)
        case index(Int)
        case items
        case values

        var part: String {
            switch self {
            case .key(let key): return key
            case .index(let index): return String(index)
            case .items: return "[]"
            case .values: return "*"
            }
        }
    }

    private static func index(_ text: Substring) -> Int? {
        guard !text.isEmpty, text.count < 10, text.allSatisfy({ $0.isASCII && $0.isNumber }),
              text == "0" || text.first != "0" else { return nil }
        return Int(text)
    }

    /// A number after a dot or in brackets is an index, so `items.0` and `items[0]` are the same.
    static func parse(_ path: String) -> [Step] {
        var steps: [Step] = []
        var key = ""
        func flush() {
            guard !key.isEmpty else { return }
            if key == "*" { steps.append(.values) }
            else if let index = index(Substring(key)) { steps.append(.index(index)) }
            else { steps.append(.key(key)) }
            key = ""
        }
        var characters = Substring(path)
        while let character = characters.first {
            if character == "." {
                flush()
                characters = characters.dropFirst()
            } else if character == "[" {
                flush()
                let rest = characters.dropFirst()
                let end = rest.firstIndex(of: "]")
                let inside = end.map { rest[..<$0] } ?? rest
                if inside.isEmpty { steps.append(.items) }
                else if inside == "*" { steps.append(.values) }
                else if let index = index(inside) { steps.append(.index(index)) }
                else {
                    var unquoted = String(inside)
                    if unquoted.first == "\"" || unquoted.first == "'" { unquoted.removeFirst() }
                    if unquoted.last == "\"" || unquoted.last == "'" { unquoted.removeLast() }
                    steps.append(.key(unquoted))
                }
                characters = end.map { rest[rest.index(after: $0)...] } ?? Substring()
            } else {
                key.append(character)
                characters = characters.dropFirst()
            }
        }
        flush()
        return steps
    }

    /// A handle's path, such as `items[].name`.
    static func format(_ steps: [Step]) -> String {
        steps.map(\.part).joined(separator: ".").replacingOccurrences(of: ".[]", with: "[]")
    }

    /// The message path of a field: keys, `[]` for items and `*` for an open object's values.
    static func messagePath(_ field: String) -> [String] {
        parse(field).map { step in
            switch step {
            case .key(let key): return key
            case .values: return "*"
            default: return "[]"
            }
        }
    }

    /// Whether `inner` is `outer` or a path inside it.
    static func isAtOrInside(_ inner: [PathKey], _ outer: [PathKey]) -> Bool {
        inner.count >= outer.count && zip(inner, outer).allSatisfy { $0.description == $1.description }
    }

    /// Whether a concrete path matches a path with `[]` and `*` steps, at or inside it.
    static func matches(_ path: [PathKey], _ steps: [Step]) -> Bool {
        guard path.count >= steps.count else { return false }
        for (part, step) in zip(path, steps) {
            switch step {
            case .items, .values: continue
            case .index(let index): if part.description != String(index) { return false }
            case .key(let key): if part.description != key { return false }
            }
        }
        return true
    }

    /// The steps of a concrete path, for finding the field it names in a schema.
    static func steps(_ path: [PathKey]) -> [Step] {
        path.map { part in
            switch part {
            case .key(let key): return .key(key)
            case .index(let index): return .index(index)
            }
        }
    }
}
