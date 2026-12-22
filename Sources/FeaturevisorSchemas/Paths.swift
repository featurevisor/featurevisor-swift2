import Featurevisor
import Foundation

/// Field paths as form libraries write them: `address.city`, `items.0.name`, `items[].name`, `labels.*`.
enum Paths {
    /// How many steps a form name or a field's path can have.
    static let maxSteps = 256
    /// How long a path can be and still be kept, since a request can name one of any length.
    static let maxKeptLength = 256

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

    /// An index is `0` or at most nine digits without a leading zero, as in every SDK, so it fits a
    /// 32 bit integer. A longer number is a key.
    private static func index(_ text: Substring) -> Int? {
        guard !text.isEmpty, text.count <= 9, text.allSatisfy({ $0.isASCII && $0.isNumber }),
              text == "0" || text.first != "0" else { return nil }
        return Int(text)
    }

    /// Whether `parse` reads a key as that one key, so `2fa` does and `2`, `*` and `a.b` do not.
    static func readsAsKey(_ key: String) -> Bool {
        !key.isEmpty && key != "*" && index(Substring(key)) == nil && !key.contains(where: { ".[]".contains($0) })
    }

    /// The key in quotes at the start of `rest`, which begins at the opening quote, and what follows the
    /// bracket that closes it, or nil where no bracket follows the closing quote. A backslash escapes the
    /// next character, and double quotes read as JSON reads them.
    private static func readQuoted(_ rest: Substring) -> (key: String, after: Substring)? {
        guard let quote = rest.first else { return nil }
        var index = rest.index(after: rest.startIndex)
        while index < rest.endIndex {
            let character = rest[index]
            if character == "\\" {
                index = rest.index(after: index)
                if index < rest.endIndex { index = rest.index(after: index) }
                continue
            }
            if character != quote { index = rest.index(after: index); continue }
            let next = rest.index(after: index)
            guard next < rest.endIndex, rest[next] == "]" else { return nil }
            let inside = String(rest[rest.index(after: rest.startIndex)..<index])
            var key = unescaped(inside)
            if quote == "\"", let data = ("\"" + inside + "\"").data(using: .utf8),
               let decoded = try? JSONDecoder().decode(String.self, from: data) { key = decoded }
            return (key, rest[rest.index(after: next)...])
        }
        return nil
    }

    /// Text with each backslash standing for the character after it.
    private static func unescaped(_ text: String) -> String {
        var out = ""
        var escaped = false
        for character in text {
            if escaped || character != "\\" { out.append(character); escaped = false } else { escaped = true }
        }
        return out
    }

    /// A key after a path: by a dot, or quoted in brackets as JSON quotes text where a path would read the
    /// key otherwise: an empty key, `*`, one with a dot or a bracket, or digits that read as an index.
    static func joinKey(_ at: String, _ key: String) -> String {
        if !readsAsKey(key) { return at + "[" + JSON.quote(key) + "]" }
        return at.isEmpty ? key : at + "." + key
    }

    /// A number after a dot or in brackets is an index, so `items.0` and `items[0]` are the same.
    static func parse(_ path: String) -> [Step] {
        // Without a bracket, a path is its dotted parts.
        if !path.utf8.contains(0x5B) {
            var steps: [Step] = []
            for part in path.split(separator: ".", omittingEmptySubsequences: true) {
                if part == "*" { steps.append(.values) }
                else if let index = index(part) { steps.append(.index(index)) }
                else { steps.append(.key(String(part))) }
            }
            return steps
        }
        var steps: [Step] = []
        var key = ""
        // A step's text is `*`, an index or a key, read before a bracket's quotes go, so `["0"]` is the key `0`.
        func push(_ text: Substring, name: String) {
            if text == "*" { steps.append(.values) }
            else if let index = index(text) { steps.append(.index(index)) }
            else { steps.append(.key(name)) }
        }
        func flush() {
            guard !key.isEmpty else { return }
            push(Substring(key), name: key)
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
                // A key in quotes in brackets is that key, whatever it holds.
                if let quote = rest.first, quote == "\"" || quote == "'", let found = readQuoted(rest) {
                    steps.append(.key(found.key))
                    characters = found.after
                    continue
                }
                let end = rest.firstIndex(of: "]")
                let inside = end.map { rest[..<$0] } ?? rest
                if inside.isEmpty { steps.append(.items) }
                else {
                    var unquoted = String(inside)
                    if unquoted.first == "\"" || unquoted.first == "'" { unquoted.removeFirst() }
                    if unquoted.last == "\"" || unquoted.last == "'" { unquoted.removeLast() }
                    push(inside, name: unquoted)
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
        var text = ""
        for step in steps {
            switch step {
            case .key(let key): text = joinKey(text, key)
            case .index(let index): text = text.isEmpty ? String(index) : text + "." + String(index)
            case .items: text += "[]"
            case .values: text = text.isEmpty ? "*" : text + ".*"
            }
        }
        return text
    }

    /// A concrete path as a field name with dots, such as `items.0.name`.
    static func format(_ path: [PathKey]) -> String {
        var text = ""
        for step in path {
            switch step {
            case .key(let key): text = joinKey(text, key)
            case .index(let index): text = text.isEmpty ? String(index) : text + "." + String(index)
            }
        }
        return text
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

    /// Concrete paths, asked whether any is at or inside another without reading each.
    final class Tree {
        private var inside: [String: Tree] = [:]
        /// Whether a path ends here or goes on from here.
        private var reached = false

        func add(_ path: [PathKey]) {
            var node = self
            node.reached = true
            for part in path {
                let text = part.description
                if let next = node.inside[text] {
                    node = next
                } else {
                    let next = Tree()
                    node.inside[text] = next
                    node = next
                }
                node.reached = true
            }
        }

        func reaches(_ path: [PathKey]) -> Bool {
            var node = self
            for part in path {
                guard let next = node.inside[part.description] else { return false }
                node = next
            }
            return node.reached
        }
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
