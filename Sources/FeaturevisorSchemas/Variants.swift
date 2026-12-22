import Featurevisor
import Foundation

/// A `oneOf` whose branches are objects told apart by one field, which holds another constant in each.
struct Variants {
    struct Branch {
        let node: Node
        let value: AnyValue
    }

    /// The field that tells the branches apart, such as `method`.
    let key: String
    let branches: [Branch]

    private static func fields(_ node: Node) -> Node { JSON.object(node["properties"]) ?? [:] }

    /// The constant a branch's field holds, or nil for a field that holds no one text, number or boolean.
    private static func constant(_ branch: Node, _ key: String, _ resolve: Resolver) -> AnyValue? {
        guard let field = fields(branch)[key], let value = Engine.followNode(field, resolve)?["const"] else { return nil }
        switch value {
        case .string, .int, .double, .bool: return value
        default: return nil
        }
    }

    private static func find(_ nodes: [Node?], _ resolve: Resolver) -> Variants? {
        let branches = nodes.compactMap { node -> Node? in
            guard let node, JSON.object(node["properties"]) != nil, node["type"] == nil || node["type"] == .string("object") else { return nil }
            return node
        }
        guard branches.count >= 2, branches.count == nodes.count else { return nil }
        // In name order, so every SDK finds the same one. Lint refuses a second.
        for key in JSON.sorted(fields(branches[0]).keys) {
            var values: [AnyValue] = []
            for branch in branches {
                guard let value = constant(branch, key, resolve), !values.contains(where: { JSON.same($0, value) }) else { break }
                values.append(value)
            }
            if values.count == branches.count {
                return Variants(key: key, branches: zip(branches, values).map { Branch(node: $0, value: $1) })
            }
        }
        return nil
    }

    /// The variants a node has, or nil for one that has none. A branch that is the node itself would be
    /// a variant of itself without end, which lint refuses.
    static func of(_ node: Node, _ resolve: Resolver) -> Variants? {
        guard let branches = JSON.array(node["oneOf"]) else { return nil }
        let nodes = branches.map { Engine.followNode($0, resolve) }
        if nodes.contains(where: { $0 == node }) { return nil }
        return find(nodes, resolve)
    }

    /// The branch a value says it is, or -1 while its field is missing or holds no branch's constant.
    func chosen(_ value: AnyValue?) -> Int {
        guard let given = JSON.object(value)?[key] else { return -1 }
        return branches.firstIndex { JSON.same($0.value, given) } ?? -1
    }

    /// The field that tells the variants apart, as a form offers it: a choice of every variant, with
    /// what each branch's annotations say about it, under what the node itself says of the field
    /// beside its `oneOf`.
    private func choice(_ node: Node, _ resolve: Resolver) -> AnyValue {
        let shared = JSON.object(node["properties"])?[key]
        if let own = JSON.object(shared), own["schema"] != nil || own["enum"] != nil { return .object(own) }
        var options: Node = [:]
        let listed = JSON.array(node["oneOf"]) ?? []
        for (index, branch) in branches.enumerated() {
            var said = Engine.annotations(listed[index], resolve) ?? [:]
            said["order"] = nil
            if !said.isEmpty { options[branch.value.asString() ?? JSON.stringify(branch.value)] = .object(said) }
        }
        var choice = JSON.merged(Variants.fields(branches[0].node)[key], shared, .object([
            "enum": .array(branches.map(\.value)),
            "annotations": .object(JSON.merged(.object(["options": .object(options)]), JSON.object(shared)?["annotations"])),
        ]))
        choice["const"] = nil
        return .object(choice)
    }

    private static func listed(_ first: AnyValue?, _ second: AnyValue?) -> [AnyValue] {
        (JSON.array(first) ?? []) + (JSON.array(second) ?? [])
    }

    /// A node with one of its branches, or none, as one object: the shared fields, then the branch's own.
    func settle(_ node: Node, _ index: Int, _ resolve: Resolver) -> Node {
        let branch: Node = index == -1 ? [:] : branches[index].node
        func maps(_ keyword: String) -> Node { JSON.merged(node[keyword], branch[keyword]) }
        let order = Variants.listed(JSON.object(node["annotations"])?["order"], JSON.object(branch["annotations"])?["order"])
        let required = Variants.listed(.array([.string(key)]), .array(Variants.listed(node["required"], branch["required"])))
        var unique: [AnyValue] = []
        for each in required where !unique.contains(where: { JSON.same($0, each) }) { unique.append(each) }
        var properties = maps("properties")
        properties[key] = choice(node, resolve)
        var annotations = JSON.merged(node["annotations"])
        if !order.isEmpty { annotations["order"] = .array(order) }
        var settled: Node = [
            "type": .string("object"),
            "properties": .object(properties),
            "required": .array(unique),
            "annotations": .object(annotations),
        ]
        // Nobody can say which keys are extra before a variant is chosen.
        if index == -1 { settled["additionalProperties"] = .bool(true) }
        else if let additional = branch["additionalProperties"] ?? node["additionalProperties"] { settled["additionalProperties"] = additional }
        if JSON.truthy(node["dependentRequired"]) || JSON.truthy(branch["dependentRequired"]) {
            settled["dependentRequired"] = .object(maps("dependentRequired"))
        }
        // The node's own messages, mutations and issues apply around its variants, and a branch's inside it.
        for keyword in ["oneOf", "messages", "issues"] where branch[keyword] != nil { settled[keyword] = branch[keyword] }
        if let mutations = JSON.array(branch["mutations"]) {
            let shared = Variants.listed(.array([.string(key)]), node["required"])
            settled["mutations"] = .array(mutations.map { item in
                var mutation = JSON.object(item) ?? [:]
                mutation["operations"] = .array((JSON.array(mutation["operations"]) ?? []).map { beside(JSON.object($0) ?? [:], node, shared) })
                return .object(mutation)
            })
        }
        if index == -1 { _ = Variants.unchosen.value(settled) { true } }
        return settled
    }

    /// The nodes that are a variant no value has chosen, whose `additionalProperties` says only that nobody can tell an extra key yet.
    private static let unchosen = JSON.NodeMemo<Bool>()

    static func isUnchosen(_ node: Node) -> Bool { unchosen.peek(node) != nil }

    /// A branch's operation on the variant it is part of. One that sets or removes a whole list or map
    /// of the branch's, such as its `required`, leaves what the node shares in place, and says which
    /// keys are its own.
    private func beside(_ operation: Node, _ node: Node, _ required: [AnyValue]) -> AnyValue {
        guard let path = JSON.array(operation["path"]), path.count == 1, case .string(let op)? = operation["op"],
              op == "set" || op == "remove", case .string(let keyword) = path[0] else { return .object(operation) }
        let value = operation["value"]
        switch keyword {
        case "required":
            let own = JSON.array(value) ?? []
            return .object(["op": .string("set"), "path": .array(path), "value": .array(required + own), "own": .array(own)])
        case "properties", "dependentRequired":
            return .object(["op": .string("set"), "path": .array(path), "value": .object(JSON.merged(node[keyword], value)),
                            "own": .array(JSON.sorted((JSON.object(value) ?? [:]).keys).map { .string($0) })])
        default:
            return .object(operation)
        }
    }

    /// A node with variants as one object for a value: its shared fields with those of the variant the
    /// value says it is, and with none of any variant before it says. Nil for a node without variants.
    static func variantFor(_ node: Node, _ value: AnyValue?, _ resolve: Resolver) -> Node? {
        guard let found = of(node, resolve) else { return nil }
        return found.settle(node, found.chosen(value), resolve)
    }

    /// The first variant that has a field, for a path in a schema that no value has chosen a variant of.
    static func variantWith(_ node: Node, _ key: String, _ resolve: Resolver) -> Node? {
        guard let found = of(node, resolve) else { return nil }
        let shared = key == found.key || fields(node)[key] != nil
        let index = shared ? -1 : found.branches.firstIndex { fields($0.node)[key] != nil } ?? -1
        return found.settle(node, index, resolve)
    }

    /// Whether a field belongs to one of a node's variants, rather than to them all.
    static func ofVariant(_ node: Node, _ key: String, _ resolve: Resolver) -> Bool {
        guard let found = of(node, resolve) else { return false }
        return found.branches.contains { fields($0.node)[key] != nil }
    }

    /// The fields a value holds that belong only to variants it is not, such as a card's on a bank transfer.
    static func strayFields(_ node: Node, _ value: AnyValue, _ resolve: Resolver) -> [String] {
        guard let found = of(node, resolve), case .object(let object) = value else { return [] }
        let own = fields(found.settle(node, found.chosen(value), resolve))
        return JSON.sorted(object.keys).filter { key in own[key] == nil && found.branches.contains { fields($0.node)[key] != nil } }
    }
}
