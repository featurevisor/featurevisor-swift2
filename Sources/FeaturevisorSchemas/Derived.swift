import Featurevisor
import Foundation

/// What a handle derives from its node: constraints, choices, what a field renders as, field order and annotations.
enum Derived {
    /// The branch a nullable field's rules come from: a `oneOf` whose other branches only allow `null`.
    static func nonNullBranch(_ node: Node, _ resolve: Resolver, _ value: AnyValue? = nil) -> Node? {
        guard let branches = JSON.array(node["oneOf"]) else { return node }
        let rules = branches.compactMap { Engine.resolveNode($0, resolve, value) }.filter { $0["const"] != .null }
        return rules.count == 1 ? rules[0] : nil
    }

    /// The branch that holds the rules of a nullable node, or nil for a node that is not one.
    static func nullableOf(_ node: Node, _ resolve: Resolver, _ value: AnyValue? = nil) -> Node? {
        JSON.array(node["oneOf"]) != nil ? nonNullBranch(node, resolve, value) : nil
    }

    /// The node a field's rules are read from: what it references, and a nullable one's other branch.
    private static func rulesOf(_ node: AnyValue?, _ resolve: Resolver) -> Node? {
        rulesTarget(node, resolve)?.node
    }

    /// The node a field's rules are read from, with the schema it came to, which names it where nodes have no identity.
    private static func rulesTarget(_ node: AnyValue?, _ resolve: Resolver) -> (node: Node, schema: String?)? {
        guard let resolved = Engine.resolveNode(node, resolve) else { return nil }
        let schema = Engine.target(node, resolve)?.schema
        guard let branches = JSON.array(resolved["oneOf"]) else { return (resolved, schema) }
        let kept = branches.filter { Engine.resolveNode($0, resolve).map { $0["const"] != .null } ?? false }
        guard kept.count == 1, let rules = Engine.resolveNode(kept[0], resolve) else { return nil }
        return (rules, Engine.target(kept[0], resolve)?.schema ?? schema)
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

    /// Whether choices are a box to tick: booleans, null aside, with one answer, such as `const: true` for
    /// accepting terms. Two answers, `true` and `false`, are a yes or no question, which no unticked box can answer.
    private static func isBox(_ values: [AnyValue]?) -> Bool {
        guard let values else { return false }
        var some = false
        for value in values {
            if case .bool = value { some = true } else if value != .null { return false }
        }
        return some && !(values.contains(.bool(true)) && values.contains(.bool(false)))
    }

    /// Whether an input left empty fails a field's rules, as `required` tells a browser. An unchecked box reads
    /// as `false` and a required list with nothing chosen as `[]`, so each passes unless its rules say
    /// otherwise, while a question nobody answered is missing.
    private static func emptyFails(_ rules: Node, _ resolve: Resolver) -> Bool {
        if JSON.string(rules["type"]) == "array" { return (JSON.number(rules["minItems"]) ?? 0) > 0 }
        guard let values = valuesOf(.object(rules), resolve) else { return JSON.string(rules["type"]) != "boolean" }
        return !isBox(values) || !values.contains(.bool(false))
    }

    /// A length bound as an `Int`, kept in range so a huge one such as `1e30` cannot abort the process.
    /// Validation compares the bound as a number, where no string is that long, and a clamped one answers alike.
    private static func clamped(_ number: Double) -> Int? {
        guard number.isFinite else { return nil }
        if number >= 9.2e18 { return Int.max }
        if number <= -9.2e18 { return Int.min }
        return Int(number)
    }

    /// A number's `min`, `max` and `step`. An integer above an exclusive bound starts at the next one, and
    /// a multiple at the next multiple, since a browser counts steps from `min`. A decimal has no next
    /// value, so its exclusive bound stays.
    private static func rangeOf(_ rules: Node) -> (min: Double?, max: Double?, step: Double?) {
        let numbers = Engine.Numbers(rules)
        let integer = JSON.string(rules["type"]) == "integer"
        let minimum = JSON.number(numbers.minimum), maximum = JSON.number(numbers.maximum)
        let exclusiveMinimum = JSON.number(numbers.exclusiveMinimum), exclusiveMaximum = JSON.number(numbers.exclusiveMaximum)
        let multiple = JSON.number(numbers.multipleOf)
        if exclusiveMinimum == nil && exclusiveMaximum == nil && (multiple ?? 0) == 0 && !integer { return (minimum, maximum, nil) }
        let step: Double? = integer ? ((multiple ?? 0) == 0 ? 1 : multiple) : nil
        func limit(_ bound: Double?, _ exclusive: Double?, _ round: (Double) -> Double, _ towards: Double) -> Double? {
            var limits: [Double] = []
            if let bound { limits.append(bound) }
            if let exclusive { limits.append(integer && exclusive.rounded() == exclusive ? exclusive + towards : exclusive) }
            guard let tightest = towards == 1 ? limits.max() : limits.min() else { return nil }
            // Adding zero turns the -0 that rounding up a negative can give into 0.
            guard let step else { return tightest }
            return round(tightest / step) * step + 0
        }
        return (limit(minimum, exclusiveMinimum, { $0.rounded(.up) }, 1), limit(maximum, exclusiveMaximum, { $0.rounded(.down) }, -1), step)
    }

    /// Whether an object takes keys its `properties` do not list: any, for one without `properties`.
    static func allowsOtherKeys(_ node: AnyValue?, _ resolve: Resolver) -> Bool {
        guard let resolved = rulesOf(node, resolve) else { return false }
        return JSON.truthy(resolved["additionalProperties"]) || JSON.object(resolved["properties"]) == nil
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
            let range = rangeOf(rules)
            constraints.min = range.min
            constraints.max = range.max
            constraints.step = range.step
        case "array":
            constraints.multiple = true
            // So an add button can stop at the limit and a counter say "3 of 20".
            constraints.minItems = JSON.number(rules["minItems"]).flatMap(clamped)
            constraints.maxItems = JSON.number(rules["maxItems"]).flatMap(clamped)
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
            guard ancestors.count <= Engine.maxReferenceDepth, let properties = JSON.object(node["properties"]) else { return }
            for (key, property) in properties {
                let path = Paths.joinKey(prefix, key)
                if let found = read(property, JSON.lists(node["required"], key)) { result[path] = found }
                guard let child = rulesTarget(property, resolve), isObjectNode(child.node) else { continue }
                if let schema = child.schema, ancestors.contains(schema) { continue }
                collect(child.node, path, child.schema.map { ancestors + [$0] } ?? ancestors + [""])
            }
        }
        if let resolved = rulesTarget(node, resolve), isObjectNode(resolved.node) {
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
        guard let resolved = Engine.resolveNode(node, resolve) else { return nil }
        let schema = Engine.target(node, resolve)?.schema
        if let schema, seen.contains(schema) { return nil }
        let seen = schema.map { seen + [$0] } ?? seen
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

    /// The keys of an object's fields, the ones its `order` lists first, then the rest in name order by
    /// code point, as every SDK orders them, without Swift's normalizing comparison.
    static func fieldKeys(_ node: AnyValue?, _ resolve: Resolver) -> [String] {
        guard let resolved = rulesOf(node, resolve), let properties = JSON.object(resolved["properties"]) else { return [] }
        var ordered: [String] = []
        let order = Engine.annotations(node, resolve)?["order"] ?? JSON.object(resolved["annotations"])?["order"]
        for key in JSON.array(order) ?? [] {
            if let key = JSON.string(key), properties[key] != nil, !ordered.contains(key) { ordered.append(key) }
        }
        for key in JSON.sorted(properties.keys) where !ordered.contains(key) { ordered.append(key) }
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
        guard let resolved = Engine.resolveNode(node, resolve) else { return nil }
        let schema = Engine.target(node, resolve)?.schema
        if let schema, seen.contains(schema) { return nil }
        let seen = schema.map { seen + [$0] } ?? seen
        if JSON.array(resolved["enum"]) != nil || resolved["const"] != nil || Engine.isConstList(resolved, resolve) {
            return isBox(valuesOf(.object(resolved), resolve)) ? .boolean : .select
        }
        if JSON.array(resolved["oneOf"]) != nil {
            // A nullable field is what its other branch is.
            return nonNullBranch(resolved, resolve).flatMap { renderAs(.object($0), resolve, seen: seen) }
        }
        switch JSON.string(resolved["type"]) {
        case "string":
            switch JSON.string(resolved["format"]) {
            case "date": return .date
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
