import Featurevisor
import Foundation

/// What a handle derives from its node: constraints, choices, kind, field order and annotations.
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
            constraints.minLength = JSON.number(rules["minLength"]).map { Int($0) }
            constraints.maxLength = JSON.number(rules["maxLength"]).map { Int($0) }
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

    /// An object's fields' constraints by dot path, nested objects included and lists left to their rows' handles.
    static func fieldConstraints(_ node: AnyValue?, _ resolve: Resolver) -> [String: FieldConstraints] {
        var result: [String: FieldConstraints] = [:]
        func collect(_ node: Node, _ prefix: String, _ depth: Int) {
            guard depth < 64, let properties = JSON.object(node["properties"]) else { return }
            let required = JSON.array(node["required"]) ?? []
            for (key, property) in properties {
                let path = prefix + key
                result[path] = constraints(property, required: required.contains(.string(key)), resolve)
                if let child = Engine.resolveNode(property, resolve), isObjectNode(child) { collect(child, path + ".", depth + 1) }
            }
        }
        if let resolved = Engine.resolveNode(node, resolve), isObjectNode(resolved) { collect(resolved, "", 0) }
        return result
    }

    /// A node's choices in the order its rules list them, each as its value with what the schema says about it.
    private static func choices(_ node: AnyValue?, _ resolve: Resolver, branch: Bool = false, depth: Int = 0) -> [SchemaOption]? {
        guard depth < 64, let resolved = Engine.resolveNode(node, resolve) else { return nil }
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
                guard let found = choices(each, resolve, branch: list, depth: depth + 1) else { return nil }
                for option in found where !result.contains(where: { JSON.same($0.value, option.value) }) { result.append(option) }
            }
            return result
        }
        if JSON.string(resolved["type"]) == "array", let items = resolved["items"] {
            return choices(items, resolve, depth: depth + 1)
        }
        return nil
    }

    private static func valuesOf(_ node: AnyValue?, _ resolve: Resolver) -> [AnyValue]? {
        choices(node, resolve)?.map(\.value)
    }

    /// A node's own choices, empty when it lists none.
    static func options(_ node: AnyValue?, _ resolve: Resolver) -> [SchemaOption] {
        choices(node, resolve) ?? []
    }

    /// An object's fields' choices by dot path, only for fields that list some.
    static func fieldOptions(_ node: AnyValue?, _ resolve: Resolver) -> [String: [SchemaOption]] {
        var result: [String: [SchemaOption]] = [:]
        func collect(_ node: Node, _ prefix: String, _ depth: Int) {
            guard depth < 64, let properties = JSON.object(node["properties"]) else { return }
            for (key, property) in properties {
                let path = prefix + key
                if let found = choices(property, resolve) { result[path] = found }
                if let child = Engine.resolveNode(property, resolve), isObjectNode(child) { collect(child, path + ".", depth + 1) }
            }
        }
        if let resolved = Engine.resolveNode(node, resolve), isObjectNode(resolved) { collect(resolved, "", 0) }
        return result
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
        let rest = properties.keys.sorted { $0.unicodeScalars.lexicographicallyPrecedes($1.unicodeScalars) }
        for key in rest where !ordered.contains(key) { ordered.append(key) }
        return ordered
    }

    /// A node's annotations, over those of a schema it references.
    static func annotations(_ node: AnyValue?, _ resolve: Resolver) -> [String: AnyValue] {
        Engine.annotations(node, resolve) ?? [:]
    }

    /// What a node's rules make a field, or nil for a `oneOf` of shapes.
    static func kind(_ node: AnyValue?, _ resolve: Resolver, depth: Int = 0) -> FieldKind? {
        guard depth < 64, let resolved = Engine.resolveNode(node, resolve) else { return nil }
        if JSON.array(resolved["enum"]) != nil || resolved["const"] != nil || Engine.isConstList(resolved, resolve) {
            return isBooleanChoice(valuesOf(.object(resolved), resolve)) ? .boolean : .select
        }
        if JSON.array(resolved["oneOf"]) != nil {
            // A nullable field is what its other branch is.
            return nonNullBranch(resolved, resolve).flatMap { kind(.object($0), resolve, depth: depth + 1) }
        }
        switch JSON.string(resolved["type"]) {
        case "string":
            switch JSON.string(resolved["format"]) {
            case "date-time": return .dateTime
            case "semver": return .version
            default: return .text
            }
        case "array": return kind(resolved["items"], resolve, depth: depth + 1) == .select ? .multiselect : .list
        case "integer", "number": return .number
        case "boolean": return .boolean
        default: return isObjectNode(resolved) ? .object : nil
        }
    }
}
