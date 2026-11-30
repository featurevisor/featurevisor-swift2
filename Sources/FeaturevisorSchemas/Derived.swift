import Featurevisor
import Foundation

/// What a handle derives from its node: constraints, choices, what a field renders as, field order and annotations.
enum Derived {
    /// The branch a nullable field's rules come from: a `oneOf` whose other branches only allow `null`.
    static func nonNullBranch(_ node: Node, _ resolve: Resolver) -> Node? {
        guard let branches = JSON.array(node["oneOf"]) else { return node }
        let rules = branches.compactMap { Engine.resolveNode($0, resolve) }.filter { $0["const"] != .null }
        return rules.count == 1 ? rules[0] : nil
    }

    static func isObjectNode(_ node: Node?) -> Bool {
        guard let node else { return false }
        let type = JSON.string(node["type"])
        return type == "object" || (node["type"] == nil && JSON.object(node["properties"]) != nil)
    }

    /// Whether a node takes `null`: a `const: null`, an `enum` listing it, or a `oneOf` branch that does.
    static func takesNull(_ node: AnyValue?, _ resolve: Resolver, depth: Int = 0) -> Bool {
        guard depth < 64, let resolved = Engine.resolveNode(node, resolve) else { return false }
        if let constant = resolved["const"] { return constant == .null }
        if let options = JSON.array(resolved["enum"]) { return options.contains(.null) }
        return (JSON.array(resolved["oneOf"]) ?? []).contains { takesNull($0, resolve, depth: depth + 1) }
    }

    /// Whether a choice is between booleans, such as `const: true` for accepting terms.
    private static func isBooleanChoice(_ values: [AnyValue]?) -> Bool {
        guard let values else { return false }
        var some = false
        for value in values {
            if case .bool = value { some = true } else if value != .null { return false }
        }
        return some
    }

    /// Whether an input left empty fails a field's rules, as `required` tells a browser.
    private static func emptyFails(_ rules: Node, _ resolve: Resolver) -> Bool {
        if JSON.string(rules["type"]) == "boolean" { return false }
        if JSON.string(rules["type"]) == "array" { return (JSON.number(rules["minItems"]) ?? 0) > 0 }
        let values = valuesOf(.object(rules), resolve)
        return !isBooleanChoice(values) || !(values ?? []).contains(.bool(false))
    }

    /// A length bound as an `Int`, kept in range so a huge one such as `1e30` cannot abort the process.
    /// Validation compares the bound as a number, where no string is that long, and a clamped one answers alike.
    private static func clamped(_ number: Double) -> Int? {
        guard number.isFinite else { return nil }
        if number >= 9.2e18 { return Int.max }
        if number <= -9.2e18 { return Int.min }
        return Int(number)
    }

    static func constraints(_ node: AnyValue?, required: Bool, _ resolve: Resolver) -> FieldConstraints {
        var constraints = FieldConstraints()
        let resolved = Engine.resolveNode(node, resolve)
        let rules = resolved.flatMap { nonNullBranch($0, resolve) }
        if required && !takesNull(resolved.map { .object($0) }, resolve) && (rules.map { emptyFails($0, resolve) } ?? true) {
            constraints.required = true
        }
        guard let rules else { return constraints }
        switch JSON.string(rules["type"]) {
        case "string":
            constraints.minLength = JSON.number(rules["minLength"]).flatMap(clamped)
            constraints.maxLength = JSON.number(rules["maxLength"]).flatMap(clamped)
        case "integer", "number":
            constraints.min = JSON.number(rules["minimum"])
            constraints.max = JSON.number(rules["maximum"])
            if JSON.string(rules["type"]) == "integer" { constraints.step = 1 }
        case "array":
            constraints.multiple = true
        default:
            break
        }
        return constraints
    }

    /// What `read` makes of each field of an object by dot path, nested objects included and lists left to
    /// their rows' handles. A field it makes nothing of is left out. A schema that comes back to itself
    /// along the way stops the walk, while one two fields use, such as an address, is walked for each.
    private static func byPath<T>(_ node: AnyValue?, _ resolve: Resolver, top: String?, _ read: (AnyValue, Bool) -> T?) -> [String: T] {
        var result: [String: T] = [:]
        func collect(_ node: Node, _ prefix: String, _ ancestors: [String]) {
            guard let properties = JSON.object(node["properties"]) else { return }
            for (key, property) in properties {
                let path = prefix + key
                if let found = read(property, JSON.lists(node["required"], key)) { result[path] = found }
                guard let child = Engine.target(property, resolve), isObjectNode(child.node) else { continue }
                if let schema = child.schema, ancestors.contains(schema) { continue }
                collect(child.node, path + ".", child.schema.map { ancestors + [$0] } ?? ancestors)
            }
        }
        if let resolved = Engine.target(node, resolve), isObjectNode(resolved.node) {
            collect(resolved.node, "", (top.map { [$0] } ?? []) + (resolved.schema.map { [$0] } ?? []))
        }
        return result
    }

    /// An object's fields' constraints by dot path.
    static func fieldConstraints(_ node: AnyValue?, _ resolve: Resolver, top: String? = nil) -> [String: FieldConstraints] {
        byPath(node, resolve, top: top) { property, required in constraints(property, required: required, resolve) }
    }

    /// A node's choices in the order its rules list them, each as its value with what the schema says about it.
    /// `seen` holds the schemas on the way, so a loop stops while two branches naming one schema both count.
    private static func choices(_ node: AnyValue?, _ resolve: Resolver, branch: Bool = false, seen: [String] = []) -> [SchemaOption]? {
        guard let target = Engine.target(node, resolve) else { return nil }
        let resolved = target.node
        if let schema = target.schema, seen.contains(schema) { return nil }
        let seen = target.schema.map { seen + [$0] } ?? seen
        if let options = JSON.array(resolved["enum"]) {
            return options.map { SchemaOption(value: $0, entry: Engine.optionEntry(resolved, $0)) }
        }
        if let constant = resolved["const"] {
            return [SchemaOption(value: constant, entry: branch ? Engine.annotations(node, resolve) : nil)]
        }
        if let branches = JSON.array(resolved["oneOf"]) {
            // Only a list of choices gives its branches' annotations to the choices. Any other branch's are a field's.
            let list = Engine.isConstList(resolved, resolve)
            var result: [SchemaOption] = []
            for each in branches {
                guard let found = choices(each, resolve, branch: list, seen: seen) else { return nil }
                for option in found where !result.contains(where: { JSON.same($0.value, option.value) }) { result.append(option) }
            }
            return result
        }
        if JSON.string(resolved["type"]) == "array", let items = resolved["items"] {
            return choices(items, resolve, seen: seen)
        }
        return nil
    }

    private static func valuesOf(_ node: AnyValue?, _ resolve: Resolver) -> [AnyValue]? {
        choices(node, resolve)?.map(\.value)
    }

    /// A node's own choices, empty when it lists none.
    static func options(_ node: AnyValue?, _ resolve: Resolver, top: String? = nil) -> [SchemaOption] {
        choices(node, resolve, seen: top.map { [$0] } ?? []) ?? []
    }

    /// An object's fields' choices by dot path, only for fields that list some.
    static func fieldOptions(_ node: AnyValue?, _ resolve: Resolver, top: String? = nil) -> [String: [SchemaOption]] {
        byPath(node, resolve, top: top) { property, _ in choices(property, resolve) }
    }

    /// The keys of an object's fields, the ones its `order` lists first, then the
    /// rest in key order, since Swift's dictionaries keep no order of their own.
    static func fieldKeys(_ node: AnyValue?, _ resolve: Resolver) -> [String] {
        guard let properties = JSON.object(Engine.resolveNode(node, resolve)?["properties"]) else { return [] }
        var ordered: [String] = []
        for key in JSON.array(Engine.annotations(node, resolve)?["order"]) ?? [] {
            if let key = JSON.string(key), properties[key] != nil, !ordered.contains(key) { ordered.append(key) }
        }
        // The rest in name order by code point, as every SDK orders them, without Swift's normalizing comparison.
        let rest = JSON.sorted(properties.keys)
        for key in rest where !ordered.contains(key) { ordered.append(key) }
        return ordered
    }

    /// A node's annotations, over those of a schema it references.
    static func annotations(_ node: AnyValue?, _ resolve: Resolver) -> [String: AnyValue] {
        Engine.annotations(node, resolve) ?? [:]
    }

    /// What a node's rules say a field renders as, or nil for a `oneOf` of shapes. `seen` holds the schemas on the
    /// way, so a schema that comes back to itself, such as a list of such lists, stops.
    static func renderAs(_ node: AnyValue?, _ resolve: Resolver, top: String? = nil) -> RenderAs? {
        renderAs(node, resolve, seen: top.map { [$0] } ?? [])
    }

    private static func renderAs(_ node: AnyValue?, _ resolve: Resolver, seen: [String]) -> RenderAs? {
        guard let target = Engine.target(node, resolve) else { return nil }
        let resolved = target.node
        if let schema = target.schema, seen.contains(schema) { return nil }
        let seen = target.schema.map { seen + [$0] } ?? seen
        if JSON.array(resolved["enum"]) != nil || resolved["const"] != nil || Engine.isConstList(resolved, resolve) {
            return isBooleanChoice(valuesOf(.object(resolved), resolve)) ? .boolean : .select
        }
        if JSON.array(resolved["oneOf"]) != nil {
            // A nullable field is what its other branch is.
            return nonNullBranch(resolved, resolve).flatMap { renderAs(.object($0), resolve, seen: seen) }
        }
        switch JSON.string(resolved["type"]) {
        case "string":
            switch JSON.string(resolved["format"]) {
            case "date-time": return .dateTime
            case "semver": return .version
            default: return .text
            }
        case "array": return renderAs(resolved["items"], resolve, seen: seen) == .select ? .multiselect : .list
        case "integer", "number": return .number
        case "boolean": return .boolean
        default: return isObjectNode(resolved) ? .object : nil
        }
    }
}
