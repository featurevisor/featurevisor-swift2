import Featurevisor
import Foundation

/// Reads an attribute, a global variable or a feature's variable in the schema's evaluation, as a
/// condition's `valueFrom` does, or nothing for one with no value.
typealias Reader = (_ source: Node) -> AnyValue?

/// Limits and choices a schema can read when it validates, rather than hold: from an attribute, a
/// variable or a table.
enum Keywords {
    /// The keywords whose value a schema can read when it validates.
    static let read: [String] = [
        "minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum", "minLength", "maxLength", "minItems", "maxItems", "enum",
    ]
    /// Those that hold a number and cannot read one, or text, in this release.
    private static let fixed: [String] = ["multipleOf", "pattern", "uniqueItems", "type"]
    private static let sourceKeys: Set<String> = ["attribute", "variable", "feature", "path", "lookup", "key", "ifMissing"]
    private static let sourceFields: Set<String> = ["attribute", "variable", "feature", "path"]

    /// Why a read gave no value a keyword can use.
    struct Problem {
        let code: String
        let keyword: String
        let read: String
    }

    /// A node's keywords with every read replaced by its value.
    struct Resolved {
        var rules: Node
        var problem: Problem?
        /// What `ifMissing: skip` left out.
        var skipped: [(keyword: String, read: String)] = []
    }

    /// The keywords of a node that read their value, since no keyword that can be one holds a map otherwise.
    static func names(_ node: Node) -> [String] {
        read.filter { JSON.object(node[$0]) != nil }
    }

    /// Whether an annotation's `default` is a read: a map that names one, on a field that is no object.
    static func isDefaultRead(_ node: Node) -> Bool {
        guard let value = JSON.object(JSON.object(node["annotations"])?["default"]), node["type"] != .string("object") else { return false }
        return value.keys.allSatisfy { sourceKeys.contains($0) } && ["attribute", "variable", "lookup"].contains { value[$0] != nil }
    }

    /// What a lookup's table or key holds that this release does not know, or nil: a source, or the one
    /// thing only it can be, a `table` or an `input`.
    private static func unsupportedPart(_ part: AnyValue?, own: String) -> String? {
        guard let part = JSON.object(part) else { return "" }
        if let unknown = JSON.sorted(part.keys).first(where: { $0 != own && !sourceFields.contains($0) }) { return "." + unknown }
        return ["attribute", "variable", own].contains { part[$0] != nil } ? nil : ""
    }

    /// The part of a node's reads this release does not know, as a keyword's path, such as
    /// `maximum.sum`, or nil. A source, or a way to treat a missing one, from a newer release fails
    /// closed, as a newer keyword does.
    static func unsupported(_ node: Node) -> String? {
        for keyword in fixed where JSON.object(node[keyword]) != nil { return keyword }
        for keyword in names(node) {
            let source = JSON.object(node[keyword])!
            if let unknown = JSON.sorted(source.keys).first(where: { !sourceKeys.contains($0) }) { return "\(keyword).\(unknown)" }
            if source["lookup"] != nil {
                if let table = unsupportedPart(source["lookup"], own: "table") { return "\(keyword).lookup\(table)" }
                if let key = unsupportedPart(source["key"], own: "input") { return "\(keyword).key\(key)" }
            } else if source["attribute"] == nil && source["variable"] == nil {
                return keyword
            }
            if let missing = source["ifMissing"], missing != .string("fail"), missing != .string("skip"),
               JSON.object(missing)?["value"] == nil {
                return "\(keyword).ifMissing"
            }
        }
        return nil
    }

    /// What a source gives: an input of the object around the field, an entry of a table by a key of
    /// any kind, or what the SDK reads. Nothing without a value.
    static func source(_ source: Node, _ read: Reader, _ around: AnyValue?) -> AnyValue? {
        if case .string(let path)? = source["input"] { return around.flatMap { Engine.readInput($0, path) } }
        guard let lookup = JSON.object(source["lookup"]) else { return read(source) }
        let key = JSON.object(source["key"]).flatMap { Keywords.source($0, read, around) }
        let name: String
        switch key {
        case .string(let text)?: name = text
        case .int, .double, .bool: name = JSON.text(key!)
        default: return nil
        }
        let table = JSON.object(lookup["table"]).map { AnyValue.object($0) } ?? read(lookup)
        return JSON.object(table)?[name]
    }

    /// The fields of the object around a field that a source reads, through a lookup's key.
    static func inputs(_ source: AnyValue?, _ found: (String) -> Void) {
        guard let source = JSON.object(source) else { return }
        if case .string(let path)? = source["input"] { found(path) }
        inputs(source["key"], found)
    }

    /// A source in words, for a diagnostic.
    private static func describe(_ source: Node) -> String {
        if let lookup = JSON.object(source["lookup"]) {
            let table = JSON.object(lookup["table"]) != nil ? "a table" : describe(lookup)
            return "the entry of \(table) for \(JSON.object(source["key"]).map(describe) ?? "no key")"
        }
        if let input = source["input"] { return "input \(JSON.stringify(input))" }
        if let attribute = source["attribute"] { return "attribute \(JSON.stringify(attribute))" }
        let variable = "variable \(JSON.stringify(source["variable"]))"
        return source["feature"] == nil ? variable : "\(variable) of feature \(JSON.stringify(source["feature"]))"
    }

    /// Whether a source is a lookup keyed by a field of the object around, which has no value yet.
    private static func waitsForKey(_ source: Node, _ around: AnyValue?) -> Bool {
        guard JSON.object(source["lookup"]) != nil, let key = JSON.object(source["key"]), case .string(let path)? = key["input"] else { return false }
        guard let found = Engine.readInput(around ?? .null, path) else { return true }
        return found == .null
    }

    /// Whether a value that was read can be a keyword's: a finite bound, a whole length or count, or a list.
    private static func fits(_ keyword: String, _ value: AnyValue) -> Bool {
        if keyword == "enum" { return JSON.array(value) != nil }
        guard let number = JSON.number(value), number.isFinite else { return false }
        return keyword.hasSuffix("imum") || (number.rounded() == number && number >= 0)
    }

    /// A node's keywords with each read answered. It stops at the first read with no value the
    /// keyword can use, unless the read says to skip the keyword or what to use instead. `null`
    /// counts as no value, since no keyword takes it.
    static func resolve(_ node: Node, _ names: [String], _ read: Reader, _ around: AnyValue?) -> Resolved {
        var resolved = Resolved(rules: node)
        for keyword in names {
            let source = JSON.object(node[keyword])!
            var value = Keywords.source(source, read, around)
            if value == nil || value == .null {
                let missing = source["ifMissing"]
                // A form not filled in yet has no value for a field a lookup is keyed by, which is no fault of the
                // schema's, so the limit waits for it, as an entry waits, and says nothing. A value `ifMissing`
                // gives is what the author said to use without one.
                if JSON.object(missing) == nil, waitsForKey(source, around) {
                    resolved.rules[keyword] = nil
                    continue
                }
                if missing == .string("skip") {
                    resolved.skipped.append((keyword, describe(source)))
                    resolved.rules[keyword] = nil
                    continue
                }
                guard let instead = JSON.object(missing) else {
                    resolved.problem = Problem(code: "schema_read_missing", keyword: keyword, read: describe(source))
                    return resolved
                }
                value = instead["value"]
            }
            guard let value, fits(keyword, value) else {
                resolved.problem = Problem(code: "schema_read_invalid", keyword: keyword, read: describe(source))
                return resolved
            }
            resolved.rules[keyword] = value
        }
        return resolved
    }

    /// A node as a form reads it: each keyword with its value, and without the ones whose value is
    /// missing or does not fit, which validating reports. An annotation's `default` that is read is
    /// answered too, or left out.
    static func describe(_ node: Node, _ read: Reader, _ around: AnyValue?) -> Node {
        var described = node
        for keyword in names(node) {
            let resolved = resolve(node, [keyword], read, around)
            if resolved.problem != nil || resolved.rules[keyword] == nil { described[keyword] = nil } else { described[keyword] = resolved.rules[keyword] }
        }
        if isDefaultRead(node) {
            var annotations = JSON.object(node["annotations"])!
            let source = JSON.object(annotations["default"])!
            var value = Keywords.source(source, read, around)
            if value == nil || value == .null, let instead = JSON.object(source["ifMissing"]) { value = instead["value"] }
            annotations["default"] = value == .null ? nil : value
            described["annotations"] = .object(annotations)
        }
        return described
    }
}
