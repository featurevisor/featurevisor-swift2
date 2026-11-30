import Featurevisor
import Foundation

/// What a handle's members describe with an input: rules with every matching mutation applied, at every depth.
enum Views {
    typealias Adjust = (AnyValue?, AnyValue?) -> AnyValue?

    /// Applies a node's mutations whose conditions match the value at it and the context.
    static func adjuster(_ match: @escaping Matcher) -> Adjust {
        { node, value in
            guard let map = JSON.object(node), Engine.hasMutations(map) else { return node }
            let id = Engine.matchingMutations(map, value ?? .null, match)
            return (try? Engine.mutatedRules(map, id: id)).map { .object($0) } ?? node
        }
    }

    /// A child mapped: a property with its key, items and an open object's values with `[]` or `*`, a branch with neither.
    private static func mapChildren(_ node: Node, _ map: (AnyValue, String?, String?) -> AnyValue) -> Node {
        var copy = node
        if let properties = JSON.object(node["properties"]) {
            var mapped: Node = [:]
            for (key, property) in properties { mapped[key] = map(property, key, nil) }
            copy["properties"] = .object(mapped)
        }
        if let items = node["items"], JSON.object(items) != nil { copy["items"] = map(items, nil, "[]") }
        if let additional = node["additionalProperties"], JSON.object(additional) != nil {
            copy["additionalProperties"] = map(additional, nil, "*")
        }
        if let branches = JSON.array(node["oneOf"]) { copy["oneOf"] = .array(branches.map { map($0, nil, nil) }) }
        return copy
    }

    /// A node's subtree for a value, with the matching mutations applied at every
    /// node for the value there. References are inlined, so each use of a schema,
    /// such as a billing and a shipping address, resolves for its own value. Items
    /// and the values of an open object resolve for no value, since each is its own.
    static func resolveTree(_ node: AnyValue?, _ value: AnyValue?, _ adjust: Adjust, _ resolve: Resolver, seen: [String] = []) -> AnyValue? {
        let current = adjust(node, value)
        guard let map = JSON.object(current) else { return current }
        guard let key = JSON.string(map["schema"]) else {
            return .object(mapChildren(map) { child, name, many in
                resolveTree(child, many != nil ? nil : name.map { JSON.object(value)?[$0] } ?? value, adjust, resolve, seen: seen) ?? child
            })
        }
        guard !seen.contains(key), let target = resolve.node(key) else { return current }
        var inner = JSON.object(resolveTree(.object(target), value, adjust, resolve, seen: seen + [key])) ?? [:]
        // The reference's own annotations win over the referenced schema's, as they do outside a view.
        let annotations = (JSON.object(inner["annotations"]) ?? [:]).merging(JSON.object(map["annotations"]) ?? [:]) { _, new in new }
        inner["annotations"] = .object(annotations)
        return .object(inner)
    }

    /// How far past the end of a list a value is placed, filling the gap with `null`.
    private static let maxPadding = 10_000

    /// A copy of values with a value at a path, so the fields around it read as they will. `[]` and `*` name no one place.
    static func place(_ values: AnyValue?, _ steps: ArraySlice<Paths.Step>, _ value: AnyValue) -> AnyValue {
        guard let step = steps.first else { return value }
        let rest = steps.dropFirst()
        switch step {
        case .key(let key):
            var copy = JSON.object(values) ?? [:]
            copy[key] = place(copy[key], rest, value)
            return .object(copy)
        case .index(let index):
            var list = JSON.array(values) ?? []
            // An index far beyond the list names no place a form could fill, and padding up to it would
            // allocate that much, so the values stay as they are.
            guard index <= list.count + maxPadding else { return values ?? .null }
            while list.count <= index { list.append(.null) }
            list[index] = place(list[index], rest, value)
            return .array(list)
        default:
            return values ?? .null
        }
    }

    /// Calls back with the input paths conditions read, in `input` and `valueFrom`, through every group.
    static func inputs(_ conditions: AnyValue?, _ found: (String) -> Void) {
        var conditions = conditions
        // Datafiles can carry conditions as JSON text, as features' are.
        if case .string(let text)? = conditions {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{") || trimmed.hasPrefix("[") || trimmed.hasPrefix("\""),
                  let parsed = try? JSONDecoder().decode(AnyValue.self, from: Data(trimmed.utf8)) else { return }
            conditions = parsed
        }
        if let items = JSON.array(conditions) {
            for item in items { inputs(item, found) }
            return
        }
        guard let map = JSON.object(conditions) else { return }
        if let path = JSON.string(map["input"]) { found(path) }
        if let path = JSON.string(JSON.object(map["valueFrom"])?["input"]) { found(path) }
        for group in ["and", "or", "not"] { inputs(map[group], found) }
    }

    /// The fields, relative to a node, that the conditions of its mutations and
    /// issues read, at any depth and through references, as `field` takes paths:
    /// `accountType`, `address.country` or `items[].room`.
    static func reads(_ node: AnyValue?, _ resolve: Resolver) -> [String] {
        var reads: [String] = []
        func join(_ at: String, _ path: String) -> String { at.isEmpty ? path : "\(at).\(path)" }
        func visit(_ node: AnyValue?, _ at: String, _ seen: [String]) {
            guard let current = JSON.object(node) else { return }
            for list in ["mutations", "issues"] {
                for entry in JSON.array(current[list]) ?? [] {
                    inputs(JSON.object(entry)?["conditions"]) { path in
                        let joined = join(at, path)
                        if !reads.contains(joined) { reads.append(joined) }
                    }
                }
            }
            if let key = JSON.string(current["schema"]), !seen.contains(key) {
                visit(resolve.node(key).map { .object($0) }, at, seen + [key])
            }
            // Children in a stable order, since Swift's dictionaries have none.
            if let properties = JSON.object(current["properties"]) {
                for key in JSON.sorted(properties.keys) { visit(properties[key], join(at, key), seen) }
            }
            if let items = current["items"] { visit(items, at + "[]", seen) }
            if let additional = current["additionalProperties"] { visit(additional, join(at, "*"), seen) }
            for branch in JSON.array(current["oneOf"]) ?? [] { visit(branch, at, seen) }
        }
        visit(node, "", [])
        return reads
    }
}
