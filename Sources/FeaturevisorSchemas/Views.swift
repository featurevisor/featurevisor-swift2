import Featurevisor
import Foundation

/// Applies a node's mutations whose conditions match the value at it and the context.
struct Adjust {
    /// Answers a mutation's conditions, or nil for nodes that stay as they are, mutations and all.
    let match: Matcher?
    /// What the validation already asked, when there is one.
    var memo: MatchMemo?

    init(match: Matcher?, memo: MatchMemo? = nil) {
        self.match = match
        self.memo = memo
    }

    /// Leaves every node as it is, for what describes a schema without an input.
    static var unchanged: Adjust { Adjust(match: nil) }

    /// Applies the mutations that always apply, for what describes a schema without an input.
    static var always: Adjust { Adjust(match: { conditions, _ in conditions == .string("*") }) }

    /// Which of a node's mutations match the value at it, as an id such as `0,2,`, or nil for a node without any.
    func matched(_ node: AnyValue?, _ value: AnyValue?) -> String? {
        guard let match, let map = JSON.object(node), Engine.hasMutations(map) else { return nil }
        return Engine.matchingMutations(map, value ?? .null, match, memo)
    }

    /// The node with the mutations an id names applied. One that cannot be applied stays as it is, since a
    /// view describes a form and validating reports the failure.
    func rules(_ node: AnyValue?, _ matched: String?) -> AnyValue? {
        guard let matched, let map = JSON.object(node) else { return node }
        return (try? Engine.mutatedRules(map, id: matched)).map { .object($0) } ?? node
    }

    func callAsFunction(_ node: AnyValue?, _ value: AnyValue?) -> AnyValue? {
        rules(node, matched(node, value))
    }
}

/// What a handle's members describe with an input: rules with every matching mutation applied, at every depth.
enum Views {
    /// The key a node of a view keeps the schemas it came through under, which `resolveTree` put it in place of.
    static let inlined = "\u{0}inlined"

    /// A node's children, each with its key, or `[]` or `*` for the items and an open object's values, a `oneOf` branch with none.
    private static func children(_ node: Node, _ visit: (AnyValue, String?, String?) -> Void) {
        if let properties = JSON.object(node["properties"]) {
            for key in JSON.sorted(properties.keys) { visit(properties[key]!, key, nil) }
        }
        if let items = node["items"], JSON.object(items) != nil { visit(items, nil, "[]") }
        if let additional = node["additionalProperties"], JSON.object(additional) != nil { visit(additional, nil, "*") }
        for branch in JSON.array(node["oneOf"]) ?? [] { visit(branch, nil, nil) }
    }

    /// A copy of a node with each child mapped, or nil when every child maps to itself, so a node nothing
    /// changes is the node and not a copy of it.
    private static func mapChildren(_ node: Node, _ map: (AnyValue, String?, String?) -> AnyValue) -> Node? {
        var copy: Node?
        if let properties = JSON.object(node["properties"]) {
            var mapped: Node?
            for (key, property) in properties {
                let result = map(property, key, nil)
                if mapped == nil, !JSON.sameStorage(result, property) { mapped = properties }
                if mapped != nil { mapped![key] = result }
            }
            if let mapped {
                if copy == nil { copy = node }
                copy!["properties"] = .object(mapped)
            }
        }
        if let items = node["items"], JSON.object(items) != nil {
            let result = map(items, nil, "[]")
            if !JSON.sameStorage(result, items) {
                if copy == nil { copy = node }
                copy!["items"] = result
            }
        }
        if let additional = node["additionalProperties"], JSON.object(additional) != nil {
            let result = map(additional, nil, "*")
            if !JSON.sameStorage(result, additional) {
                if copy == nil { copy = node }
                copy!["additionalProperties"] = result
            }
        }
        if let branches = JSON.array(node["oneOf"]) {
            var mapped: [AnyValue]?
            for (index, branch) in branches.enumerated() {
                let result = map(branch, nil, nil)
                if mapped == nil, !JSON.sameStorage(result, branch) { mapped = branches }
                if mapped != nil { mapped![index] = result }
            }
            if let mapped {
                if copy == nil { copy = node }
                copy!["oneOf"] = .array(mapped)
            }
        }
        return copy
    }

    /// Whether a test holds for a node or any under it, at any depth and through references. A schema
    /// that is a branch of itself ends, since each reference is followed once.
    static func someNode(_ node: AnyValue?, _ resolve: Resolver, seen: [String] = [], _ test: (Node) -> Bool) -> Bool {
        var seen = seen
        return some(node, resolve, &seen, 0, test)
    }

    private static func some(_ node: AnyValue?, _ resolve: Resolver, _ seen: inout [String], _ depth: Int, _ test: (Node) -> Bool) -> Bool {
        guard let object = JSON.object(node), depth < Engine.maxValueDepth else { return false }
        if test(object) { return true }
        if let key = JSON.string(object["schema"]), !seen.contains(key) {
            seen.append(key)
            if some(Engine.referenceOf(object, resolve).map { .object($0) }, resolve, &seen, depth + 1, test) { return true }
        }
        var found = false
        children(object) { child, _, _ in
            if !found { found = some(child, resolve, &seen, depth + 1, test) }
        }
        return found
    }

    /// Whether a schema has `issues` entries at any depth, or a mutation that writes them, through references too.
    static func holdsEntries(_ node: AnyValue?, _ resolve: Resolver) -> Bool {
        someNode(node, resolve) { each in
            if !(JSON.array(each["issues"]) ?? []).isEmpty { return true }
            return (JSON.array(each["mutations"]) ?? []).contains { mutation in
                (JSON.array(JSON.object(mutation)?["operations"]) ?? []).contains { operation in
                    (JSON.array(JSON.object(operation)?["path"]) ?? []).contains(.string("issues"))
                }
            }
        }
    }

    /// Whether a schema has mutations that always apply, at any depth, which the build could not apply itself.
    static func alwaysChanges(_ node: AnyValue?, _ resolve: Resolver) -> Bool {
        someNode(node, resolve) { each in
            JSON.array(each["mutations"])?.contains { JSON.object($0)?["conditions"] == .string("*") } ?? false
        }
    }

    /// What a schema reads from outside its value, at any depth, through references and what its mutations
    /// write: the leaves of its mutations' and issue entries' conditions, each alone, and every attribute,
    /// variable or table its keywords, defaults and entries' params read. Answering them tells whether the
    /// same value could validate otherwise, without the context itself.
    struct OutsideReads {
        var conditions: [AnyValue] = []
        var sources: [AnyValue] = []
    }

    /// The parts of a source that read outside the value: an attribute or a variable, and a lookup's table and key.
    private static func outsideSources(_ source: AnyValue?, _ into: inout [AnyValue]) {
        guard let object = JSON.object(source), !(object["input"].map { JSON.string($0) != nil } ?? false) else { return }
        if let lookup = JSON.object(object["lookup"]) {
            if JSON.object(lookup["table"]) == nil { outsideSources(.object(lookup), &into) }
            outsideSources(object["key"], &into)
            return
        }
        into.append(.object(object))
    }

    /// The leaves of conditions that read outside the value, each alone, and the sources compared with it.
    private static func outsideLeaves(_ conditions: AnyValue?, _ reads: inout OutsideReads, _ depth: Int = 0) {
        guard depth < Engine.maxValueDepth, let tree = Engine.conditionTree(conditions) else { return }
        switch tree {
        case .array(let items): for item in items { outsideLeaves(item, &reads, depth + 1) }
        case .string(let text): if text != "*" { reads.conditions.append(tree) }
        case .object(let object):
            let groups = ["and", "or", "not"].filter { object[$0] != nil }
            if !groups.isEmpty {
                for group in groups { outsideLeaves(object[group], &reads, depth + 1) }
                return
            }
            let from = object["valueFrom"]
            if JSON.string(object["input"]) != nil {
                // The value's own side is the input, so only the other side reads outside.
                outsideSources(from, &reads.sources)
            } else if let fromObject = JSON.object(from), JSON.string(fromObject["input"]) != nil {
                // Compared with a field, so what the leaf's own side reads is what can change.
                if case .string(let attribute)? = object["attribute"] {
                    reads.sources.append(.object(["attribute": .string(attribute)]))
                } else if case .string(let variable)? = object["variable"] {
                    var source: Node = ["variable": .string(variable)]
                    if let feature = object["feature"] { source["feature"] = feature }
                    if let path = object["path"] { source["path"] = path }
                    reads.sources.append(.object(source))
                }
            } else {
                reads.conditions.append(tree)
            }
        default: break
        }
    }

    static func outsideReads(_ node: AnyValue?, _ resolve: Resolver) -> OutsideReads {
        var reads = OutsideReads()
        var seen: [Node] = []
        func collect(_ each: Node) -> Bool {
            if seen.contains(where: { JSON.sameStorage($0, each) }) { return false }
            seen.append(each)
            for keyword in Keywords.names(each) { outsideSources(each[keyword], &reads.sources) }
            if Keywords.isDefaultRead(each) { outsideSources(JSON.object(each["annotations"])?["default"], &reads.sources) }
            for list in [each["mutations"], each["issues"]] {
                for entry in JSON.array(list) ?? [] {
                    guard let entry = JSON.object(entry) else { continue }
                    outsideLeaves(entry["conditions"], &reads)
                    for name in JSON.sorted((JSON.object(entry["params"]) ?? [:]).keys) { outsideSources(JSON.object(entry["params"])?[name], &reads.sources) }
                }
            }
            for write in writesOf(each, resolve) {
                if let part = write.written.part, JSON.object(part) != nil { _ = someNode(part, resolve, collect) }
            }
            return false
        }
        _ = someNode(node, resolve, collect)
        return reads
    }

    /// Whether conditions read the value at their node, through `input` or a `valueFrom` that reads it.
    static func readsInputCondition(_ conditions: AnyValue?) -> Bool {
        var found = false
        inputs(conditions) { _ in found = true }
        return found
    }

    /// A matcher for what describes a schema without an input: conditions that read the input do not
    /// match, and those that read only the context, or nothing, as `*`, are answered.
    static func contextOnly(_ match: @escaping Matcher) -> Matcher {
        { conditions, input in !readsInputCondition(conditions) && match(conditions, input) }
    }

    /// Whether a schema has mutations, at any depth and through references, whose conditions read the context alone.
    static func contextMutates(_ node: AnyValue?, _ resolve: Resolver) -> Bool {
        someNode(node, resolve) { each in
            JSON.array(each["mutations"])?.contains { mutation in
                let conditions = JSON.object(mutation)?["conditions"]
                return conditions != .string("*") && !readsInputCondition(conditions)
            } ?? false
        }
    }

    /// Whether a schema has mutations or variants at any depth, through references, so how its form data reads depends on what was read.
    static func readsFormAgain(_ node: AnyValue?, _ resolve: Resolver) -> Bool {
        someNode(node, resolve) { each in !(JSON.array(each["mutations"]) ?? []).isEmpty || Variants.of(each, resolve) != nil }
    }

    /// Whether a schema has mutations at any depth, through references, which can change how its form data reads.
    static func holdsMutations(_ node: AnyValue?, _ resolve: Resolver) -> Bool {
        someNode(node, resolve) { !(JSON.array($0["mutations"]) ?? []).isEmpty }
    }

    /// The keys of the schemas a node references, one through another and through a nullable one's branch.
    static func referencesOf(_ node: AnyValue?, _ resolve: Resolver) -> [String] {
        guard let object = JSON.object(node) else { return [] }
        if let branches = JSON.array(object["oneOf"]) {
            let others = branches.filter { JSON.object($0)?["const"] != .null }
            return others.count == 1 ? referencesOf(others[0], resolve) : []
        }
        var keys = (JSON.array(object[inlined]) ?? []).compactMap(JSON.string)
        var current: Node? = object
        while let reference = current, let key = JSON.string(reference["schema"]), !keys.contains(key) {
            keys.append(key)
            current = Engine.referenceOf(reference, resolve)
        }
        return keys
    }

    /// A node's subtree for a value, with the matching mutations applied at every node for the value
    /// there, and what its keywords read in their place. References are inlined, so each use of a
    /// schema, such as a billing and a shipping address, resolves for its own value. Items and the
    /// values of an open object resolve for no value, since each is its own, and keep every variant to
    /// choose from, as a node does outside a view. `hops` counts the steps taken since the walk last went
    /// into a field, which a schema that is a variant of itself would take without end.
    static func resolveTree(
        _ node: AnyValue?, _ value: AnyValue?, _ adjust: Adjust, _ resolve: Resolver,
        read: Reader? = nil, around: AnyValue? = nil, open: Bool = false, seen: [String] = [], hops: Int = 0
    ) -> AnyValue? {
        let adjusted = adjust(node, value)
        guard hops <= Engine.maxReferenceDepth, var current = JSON.object(adjusted) else { return adjusted }
        if let read, !Keywords.names(current).isEmpty || Keywords.isDefaultRead(current) {
            current = Keywords.describe(current, read, around)
        }
        let key = JSON.string(current["schema"])
        if !open, key == nil, let variant = Variants.variantFor(current, value, resolve) {
            return resolveTree(.object(variant), value, adjust, resolve, read: read, around: around, open: open, seen: seen, hops: hops + 1)
        }
        guard let key else {
            // What the value's own keys bring is required of it as any key is.
            if JSON.object(current["dependentRequired"]) != nil {
                current["required"] = .array(Engine.requiredKeys(current, value).map { .string($0.key) })
            }
            let mapped = mapChildren(current) { child, name, many in
                resolveTree(
                    child,
                    many != nil ? nil : name.map { JSON.object(value)?[$0] } ?? value,
                    adjust, resolve, read: read,
                    // A field's and an open value's is this object. An item's is the one around its list.
                    around: name != nil || many == "*" ? value : around,
                    open: open || many != nil, seen: seen, hops: 0
                ) ?? child
            }
            return .object(mapped ?? current)
        }
        guard !seen.contains(key), let target = Engine.referenceOf(current, resolve) else { return .object(current) }
        var inner = JSON.object(resolveTree(.object(target), value, adjust, resolve, read: read, around: around, open: open, seen: seen + [key], hops: hops + 1)) ?? [:]
        // The reference's own annotations win over the referenced schema's, as they do outside a view.
        inner["annotations"] = .object(JSON.merged(inner["annotations"], current["annotations"]))
        inner[inlined] = .array([.string(key)] + (JSON.array(inner[inlined]) ?? []))
        return .object(inner)
    }

    /// Whether a value a mutation writes holds a keyword that reads, at any depth.
    private static func writesReads(_ value: AnyValue?) -> Bool {
        switch value {
        case .array(let items)?: return items.contains { writesReads($0) }
        case .object(let object)?: return !Keywords.names(object).isEmpty || Keywords.isDefaultRead(object) || object.values.contains { writesReads($0) }
        default: return false
        }
    }

    /// Whether a mutation's operation can leave a keyword that reads: one it writes, or one in a node it writes.
    private static func operationReads(_ operation: Node) -> Bool {
        let last = JSON.array(operation["path"])?.last
        let value = operation["value"]
        if writesReads(value) { return true }
        if JSON.object(value) != nil, let last, Keywords.read.contains(last.asString() ?? "") || last == .string("default") { return true }
        return last == .string("annotations") && JSON.object(value).map { Keywords.isDefaultRead(["annotations": .object($0)]) } == true
    }

    /// Whether a node's own keywords or `default` are read, or can be once one of its mutations matches.
    private static func holdsReads(_ node: Node) -> Bool {
        !Keywords.names(node).isEmpty || Keywords.isDefaultRead(node)
            || (JSON.array(node["mutations"]) ?? []).contains { JSON.array(JSON.object($0)?["operations"])?.contains { operationReads(JSON.object($0) ?? [:]) } ?? false }
    }

    /// Whether a key of an object requires others, at any depth and through references.
    static func requiresByKey(_ node: AnyValue?, _ resolve: Resolver) -> Bool {
        someNode(node, resolve) { $0["dependentRequired"] != nil }
    }

    /// Whether any keyword of a node, at any depth and through references, or any `default` beside
    /// them, is read rather than written, or can be once a mutation matches, so what describes the node
    /// depends on the context.
    static func readsValues(_ node: AnyValue?, _ resolve: Resolver) -> Bool {
        someNode(node, resolve, holdsReads)
    }

    /// Whether a node's answers follow the context, at any depth and through references: through what
    /// its keywords read, or through a condition of its mutations or issues that reads more than the
    /// value validated.
    static func followsContext(_ node: AnyValue?, _ resolve: Resolver) -> Bool {
        someNode(node, resolve) { each in
            holdsReads(each) || ["mutations", "issues"].contains { list in
                JSON.array(each[list])?.contains { Engine.readsOutside(JSON.object($0)?["conditions"]) } ?? false
            }
        }
    }

    /// How far past the end of a list a value is placed, filling the gap with `null`.
    private static let maxPadding = 1_024

    /// Whether `place` can put a value at a path in the values, which it cannot for an index far past the end of a list.
    static func canPlace(_ values: AnyValue?, _ steps: ArraySlice<Paths.Step>) -> Bool {
        if steps.count > Paths.maxSteps { return false }
        var current = values
        for step in steps {
            switch step {
            case .key(let key): current = JSON.object(current)?[key]
            case .index(let index):
                let list = JSON.array(current) ?? []
                if index > list.count + maxPadding { return false }
                current = index < list.count ? list[index] : nil
            default: return true
            }
        }
        return true
    }

    /// Whether two values are one: the same list or map, or equal otherwise.
    static func unchanged(_ first: AnyValue?, _ second: AnyValue?) -> Bool {
        switch (first, second) {
        case (nil, nil): return true
        case (let a?, let b?): return JSON.sameStorage(a, b)
        default: return false
        }
    }

    /// Values with a value at a path, so the fields around it read as they will: the values themselves
    /// where they hold it already, as they do for every field of a form but the one that changes, or a
    /// copy. `[]` and `*` name no one place.
    static func place(_ values: AnyValue?, _ steps: ArraySlice<Paths.Step>, _ value: AnyValue?) -> AnyValue? {
        guard let step = steps.first else { return value }
        let rest = steps.dropFirst()
        switch step {
        case .key(let key):
            var copy = JSON.object(values) ?? [:]
            let held = copy[key]
            let placed = place(held, rest, value)
            if unchanged(held, placed), JSON.object(values) != nil { return values }
            copy[key] = placed
            return .object(copy)
        case .index(let index):
            var list = JSON.array(values) ?? []
            // An index far beyond the list names no place a form could fill, and padding up to it would
            // allocate that much, so the values stay as they are.
            guard index <= list.count + maxPadding else { return values }
            let held = index < list.count ? list[index] : nil
            let placed = place(held, rest, value)
            if index < list.count, unchanged(held, placed ?? .null) { return values }
            while list.count <= index { list.append(.null) }
            list[index] = placed ?? .null
            return .array(list)
        default:
            return values
        }
    }

    /// Calls back with the input paths conditions read, in `input` and `valueFrom`, through every group.
    static func inputs(_ conditions: AnyValue?, _ found: (String) -> Void) {
        inputs(conditions, found, depth: 0)
    }

    private static func inputs(_ conditions: AnyValue?, _ found: (String) -> Void, depth: Int) {
        guard depth < Engine.maxValueDepth, let tree = Engine.conditionTree(conditions) else { return }
        if let items = JSON.array(tree) {
            for item in items { inputs(item, found, depth: depth + 1) }
            return
        }
        guard let map = JSON.object(tree) else { return }
        if let path = JSON.string(map["input"]) { found(path) }
        if let path = JSON.string(JSON.object(map["valueFrom"])?["input"]) { found(path) }
        for group in ["and", "or", "not"] { inputs(map[group], found, depth: depth + 1) }
    }

    // MARK: What a mutation writes

    /// The part of a node that a mutation's operation writes.
    struct Written {
        /// The field it writes into, relative to the mutation's node, or an empty path for that node.
        var at = ""
        /// The object that field sits in, when it is not the mutation's node itself.
        var owner: String?
        /// What the field's node holds where nothing matches.
        var before: AnyValue?
        /// The path left inside the field's node: empty when the whole node is written.
        var rest: [AnyValue] = []
        /// The field's node as the operation writes it, with nothing but what it writes.
        var part: AnyValue?
        /// The schemas its path goes past, each with the field that references it.
        var past: [(at: String, node: Node)] = []
    }

    struct Write {
        let mutation: Node
        let operation: Node
        let written: Written
    }

    /// A field path joined as `readsOf` writes them: dots between keys.
    private static func join(_ at: String, _ path: String) -> String { at.isEmpty ? path : "\(at).\(path)" }

    /// A dot path, as conditions and entries write the fields they read, from a node's path, written as `field`
    /// takes paths, a key quoted where a path would read it otherwise.
    private static func joinDots(_ at: String, _ path: String) -> String {
        if path.isEmpty { return at }
        return path.split(separator: ".", omittingEmptySubsequences: false).reduce(at) { joinKey($0, String($1)) }
    }

    /// A key after a path, quoted where a path would read it otherwise.
    private static func joinKey(_ at: String, _ key: String) -> String { Paths.joinKey(at, key) }

    /// A path relative to a node, which may be the node's own or start at its items, joined to the node's.
    private static func placed(_ at: String, _ path: String) -> String {
        if path.isEmpty { return at }
        return path.hasPrefix("[") ? at + path : join(at, path)
    }

    /// Follows an operation's path through `properties`, `items` and references to the field it writes into.
    private static func writtenBy(_ operation: Node, _ node: Node, _ resolve: Resolver) -> Written {
        let path = JSON.array(operation["path"]) ?? []
        var written = Written(before: .object(node))
        var index = 0
        while index < path.count {
            let next = index + 1 < path.count ? path[index + 1] : nil
            var passed: [Node] = []
            var each = written.before
            while let reference = JSON.object(each), JSON.string(reference["schema"]) != nil {
                each = Engine.referenceOf(reference, resolve).map { .object($0) }
                guard let target = JSON.object(each), !passed.contains(where: { $0 == target }) else { break }
                passed.append(target)
                written.past.append((written.at, target))
            }
            written.before = Engine.followNode(written.before, resolve).map { .object($0) }
            if path[index] == .string("properties"), case .string(let name)? = next {
                written.owner = written.at
                written.at = joinKey(written.at, name)
                written.before = JSON.object(JSON.object(written.before)?["properties"])?[name]
                index += 2
            } else if path[index] == .string("items") {
                written.at += "[]"
                written.before = JSON.object(written.before)?["items"]
                index += 1
            } else if path[index] == .string("oneOf"), case .int(let branch)? = next {
                // A branch's fields sit where the node's do.
                let branches = JSON.array(JSON.object(written.before)?["oneOf"])
                written.before = branches.flatMap { $0.indices.contains(branch) ? $0[branch] : nil }
                index += 2
            } else {
                break
            }
        }
        written.rest = Array(path[index...])
        var part = operation["value"]
        for key in written.rest.reversed() {
            if case .string(let name) = key { part = .object([name: part ?? .null]) } else { part = .array([part ?? .null]) }
        }
        written.part = part
        return written
    }

    /// Every operation of a node's mutations, with its mutation and what it writes.
    static func writesOf(_ node: Node, _ resolve: Resolver) -> [Write] {
        var writes: [Write] = []
        for item in JSON.array(node["mutations"]) ?? [] {
            guard let mutation = JSON.object(item) else { continue }
            for each in JSON.array(mutation["operations"]) ?? [] {
                guard let operation = JSON.object(each), JSON.array(operation["path"]) != nil else { continue }
                writes.append(Write(mutation: mutation, operation: operation, written: writtenBy(operation, node, resolve)))
            }
        }
        return writes
    }

    /// The object around the field an operation writes into, whose fields a lookup there reads.
    private static func ownerOf(_ at: String, _ written: Written, _ owner: String?) -> String? {
        written.owner.map { placed(at, $0) } ?? owner
    }

    // MARK: Reads and dependents

    /// The fields, relative to a node, that its rules read beside the one they judge: those the
    /// conditions of its mutations and issues name, those that bring others through
    /// `dependentRequired`, and those a keyword looks up its value by, at any depth and through
    /// references, as `field` takes paths: `accountType`, `address.country` or `items[].room`.
    static func readsOf(_ node: AnyValue?, _ resolve: Resolver) -> [String] {
        var reads: [String] = []
        func add(_ read: String) { if !reads.contains(read) { reads.append(read) } }
        func visit(_ node: AnyValue?, _ at: String, _ seen: [String], _ owner: String?, _ depth: Int) {
            guard depth < Engine.maxValueDepth, let current = JSON.object(node) else { return }
            // A lookup's key is a field beside this one, which nothing names from the field itself.
            if let owner {
                for keyword in Keywords.names(current) { Keywords.inputs(current[keyword]) { add(joinDots(owner, $0)) } }
            }
            for list in ["mutations", "issues"] {
                for entry in JSON.array(current[list]) ?? [] { inputs(JSON.object(entry)?["conditions"]) { add(joinDots(at, $0)) } }
            }
            // What a mutation writes reads once it matches, as what the node holds does.
            for write in writesOf(current, resolve) {
                visit(write.written.part, placed(at, write.written.at), seen, ownerOf(at, write.written, owner), depth + 1)
            }
            // What tells variants apart is read, to know which fields there are.
            if let variants = Variants.of(current, resolve) { add(joinKey(at, variants.key)) }
            // A key that brings others is read, to know whether they are required.
            if let dependent = JSON.object(current["dependentRequired"]) {
                for trigger in JSON.sorted(dependent.keys) { add(joinKey(at, trigger)) }
            }
            if let key = JSON.string(current["schema"]), !seen.contains(key) {
                visit(Engine.referenceOf(current, resolve).map { .object($0) }, at, seen + [key], owner, depth + 1)
            }
            children(current) { child, name, many in
                visit(
                    child,
                    name.map { joinKey(at, $0) } ?? (many == "[]" ? at + "[]" : many.map { join(at, $0) } ?? at),
                    seen,
                    name != nil || many == "*" ? at : owner,
                    depth + 1
                )
            }
        }
        visit(node, "", [], nil, 0)
        return reads
    }

    /// The names a value lists, a string, strings, or the lists of a map, for a change to what is required.
    private static func namesIn(_ value: AnyValue?, _ into: inout [String]) {
        switch value {
        case .string(let name)?: if !into.contains(name) { into.append(name) }
        case .array(let items)?: for item in items { namesIn(item, &into) }
        case .object(let object)?: for key in JSON.sorted(object.keys) { namesIn(object[key], &into) }
        default: break
        }
    }

    /// The fields, relative to a node, that one of its mutation's operations changes: the field it
    /// writes into, or for a change to what that object requires, every field it names. One that sets
    /// or removes a whole list changes every field the list can hold too, whether the node, another
    /// mutation or a schema it reaches into put it there. A change to `messages` changes no rule.
    private static func changedFields(
        _ operation: Node, _ written: Written, _ listed: (String, String) -> [AnyValue?], _ resolve: Resolver
    ) -> [String] {
        guard case .string(let keyword)? = written.rest.first else { return written.at.isEmpty ? [] : [written.at] }
        if keyword == "required" || keyword == "dependentRequired" {
            var names: [String] = []
            namesIn(operation["value"], &names)
            if case .string(let op)? = operation["op"], op == "set" || op == "remove" {
                namesIn(JSON.object(written.before)?[keyword], &names)
                for other in listed(written.at, keyword) { namesIn(other, &names) }
                // A change to one use of a schema comes after the schema's own, so it undoes those too.
                for (from, node) in written.past {
                    for write in writesOf(node, resolve) where placed(from, write.written.at) == written.at && write.written.rest.first == .string(keyword) {
                        namesIn(write.operation["value"], &names)
                    }
                }
            }
            return names.map { joinKey(written.at, $0) }
        }
        return written.at.isEmpty ? [] : [written.at]
    }

    /// Which fields, relative to a node, to validate again when another changes: for each field the
    /// conditions of a mutation or an issue entry read, at any depth and through references, the
    /// fields that mutation changes and the field that entry reports at, whether its conditions match
    /// now or not, as `readsOf` writes paths. An entry's `params` read too, since its message words
    /// what they read. An entry also waits while a field it reads is malformed, so what can change that
    /// field's rules changes the entry's answer, and any rule reads an excluded field as absent.
    static func dependentsOf(_ node: AnyValue?, _ resolve: Resolver) -> [String: [String]] {
        var index: [String: [String]] = [:]
        // The keys in the order added, so a list has the same order each time.
        var order: [String] = []
        // What each list holds, since a wide group lists thousands.
        var listed: [String: Set<String>] = [:]
        var entries: [(reads: [String], target: String)] = []
        // The fields whose exclusion a field decides, by that field.
        var hides: [(by: String, field: String)] = []
        // The places whose `required` a mutation writes, and those it writes whole, which can change
        // what an object always requires.
        var rewritten: [String] = []
        func add(_ read: String, _ target: String) {
            if target.isEmpty || target == read { return }
            if index[read] == nil { order.append(read) }
            if listed[read, default: []].insert(target).inserted { index[read, default: []].append(target) }
        }
        func visit(_ node: AnyValue?, _ at: String, _ seen: [String], _ owner: String?, _ depth: Int) {
            guard depth < Engine.maxValueDepth, let current = JSON.object(node) else { return }
            if let owner {
                for keyword in Keywords.names(current) { Keywords.inputs(current[keyword]) { add(joinDots(owner, $0), at) } }
            }
            let writes = writesOf(current, resolve)
            let listed: (String, String) -> [AnyValue?] = { field, keyword in
                writes.filter { $0.written.at == field && $0.written.rest.first == .string(keyword) }.map { $0.operation["value"] }
            }
            for write in writes {
                let fields = changedFields(write.operation, write.written, listed, resolve)
                // A field written whole is excluded, or not, as what is written says.
                let excludes = write.written.rest.isEmpty || JSON.object(write.written.part)?["excluded"] != nil
                if write.written.rest.isEmpty || write.written.rest.first == .string("required") {
                    rewritten.append(placed(at, write.written.at))
                }
                inputs(write.mutation["conditions"]) { path in
                    for field in fields {
                        add(joinDots(at, path), placed(at, field))
                        if excludes { hides.append((joinDots(at, path), placed(at, field))) }
                    }
                }
                // What it writes reads once the mutation matches, as what the node holds does.
                visit(write.written.part, placed(at, write.written.at), seen, ownerOf(at, write.written, owner), depth + 1)
            }
            for item in JSON.array(current["issues"]) ?? [] {
                guard let entry = JSON.object(item) else { continue }
                let target = JSON.string(entry["path"]).map { joinDots(at, $0) } ?? at
                var reads: [String] = []
                inputs(entry["conditions"]) { reads.append(joinDots(at, $0)) }
                for name in JSON.sorted((JSON.object(entry["params"]) ?? [:]).keys) {
                    Keywords.inputs(JSON.object(entry["params"])?[name]) { reads.append(joinDots(at, $0)) }
                }
                entries.append((reads, target))
            }
            // Choosing another variant takes away the fields of the one before.
            if let variants = Variants.of(current, resolve) {
                let by = joinKey(at, variants.key)
                for branch in variants.branches {
                    for name in JSON.sorted((JSON.object(branch.node["properties"]) ?? [:]).keys) {
                        add(by, joinKey(at, name))
                        if name != variants.key { hides.append((by, joinKey(at, name))) }
                    }
                }
            }
            if let dependent = JSON.object(current["dependentRequired"]) {
                for trigger in JSON.sorted(dependent.keys) {
                    var names: [String] = []
                    namesIn(dependent[trigger], &names)
                    for name in names { add(joinKey(at, trigger), joinKey(at, name)) }
                }
            }
            if let key = JSON.string(current["schema"]), !seen.contains(key) {
                visit(Engine.referenceOf(current, resolve).map { .object($0) }, at, seen + [key], owner, depth + 1)
            }
            children(current) { child, name, many in
                visit(
                    child,
                    name.map { joinKey(at, $0) } ?? (many == "[]" ? at + "[]" : many.map { join(at, $0) } ?? at),
                    seen,
                    name != nil || many == "*" ? at : owner,
                    depth + 1
                )
            }
        }
        visit(node, "", [], nil, 0)
        // An optional object left with no values once read is not there, so each field inside one
        // decides whether its own fields are asked for, at every depth.
        func holdsObject(_ field: AnyValue?) -> Bool {
            var target = JSON.object(field)
            if let reference = target, JSON.string(reference["schema"]) != nil { target = Engine.referenceOf(reference, resolve) }
            guard let target else { return false }
            return target["type"] == .string("object") || JSON.object(target["properties"]) != nil || JSON.array(target["oneOf"]) != nil
        }
        func ownFields(_ current: AnyValue?, _ seen: [String], _ found: inout [String]) {
            guard let object = JSON.object(current) else { return }
            if let key = JSON.string(object["schema"]) {
                if !seen.contains(key) { ownFields(Engine.referenceOf(object, resolve).map { .object($0) }, seen + [key], &found) }
                return
            }
            for name in JSON.sorted((JSON.object(object["properties"]) ?? [:]).keys) { found.append(name) }
            // An open object can require a key it does not list.
            for name in JSON.array(object["required"]) ?? [] { if case .string(let name) = name { found.append(name) } }
            for branch in JSON.array(object["oneOf"]) ?? [] { ownFields(branch, seen, &found) }
        }
        func childPath(_ at: String, _ name: String?, _ many: String?) -> String {
            name.map { joinKey(at, $0) } ?? (many == "[]" ? at + "[]" : many.map { join(at, $0) } ?? at)
        }
        func once(_ names: [String]) -> [String] {
            var seen = Set<String>()
            return names.filter { seen.insert($0).inserted }
        }
        func inside(_ current: AnyValue?, _ at: String, _ seen: [String], _ found: inout [String]) {
            guard let object = JSON.object(current) else { return }
            if let key = JSON.string(object["schema"]) {
                if !seen.contains(key) { inside(Engine.referenceOf(object, resolve).map { .object($0) }, at, seen + [key], &found) }
                return
            }
            children(object) { child, name, many in
                let path = childPath(at, name, many)
                if name != nil || many != nil { found.append(path) }
                inside(child, path, seen, &found)
            }
        }
        func optionals(_ current: AnyValue?, _ at: String, _ seen: [String], _ depth: Int) {
            guard depth < Engine.maxValueDepth, let object = JSON.object(current) else { return }
            if let key = JSON.string(object["schema"]) {
                if !seen.contains(key) { optionals(Engine.referenceOf(object, resolve).map { .object($0) }, at, seen + [key], depth + 1) }
                return
            }
            children(object) { child, name, many in
                let path = childPath(at, name, many)
                // An object the parent always requires is there whatever its fields hold, so they decide
                // nothing about it, unless a mutation can change what the parent requires.
                let always = name.map { name in
                    (JSON.array(object["required"]) ?? []).contains(.string(name)) && !rewritten.contains(at) && !Derived.takesNull(child, resolve)
                } ?? false
                if name != nil, !always, holdsObject(child) {
                    var own: [String] = []
                    ownFields(child, seen, &own)
                    var found: [String] = []
                    inside(child, path, seen, &found)
                    let fields = once(own)
                    for read in once(found) { for field in fields { add(read, joinKey(path, field)) } }
                }
                optionals(child, path, seen, depth + 1)
            }
        }
        optionals(node, "", [], 0)
        // Entries judge no shape themselves, so one pass over what the rest can change is enough.
        let shaped = JSON.sorted(index.keys)
        for entry in entries {
            for read in entry.reads { add(read, entry.target) }
            let reads = Set(entry.reads)
            for changed in shaped where listed[changed]?.isDisjoint(with: reads) == false { add(changed, entry.target) }
        }
        // Rules read an excluded field as absent, so what decides that decides what they answer too,
        // through as many fields as exclude one another in turn.
        func size() -> Int { index.values.reduce(0) { $0 + $1.count } }
        var before = -1
        while !hides.isEmpty, before != size() {
            before = size()
            for (by, field) in hides {
                for read in order where read == field || read.hasPrefix(field + ".") || read.hasPrefix(field + "[]") {
                    for target in index[read] ?? [] { add(by, target) }
                }
            }
        }
        return index
    }

    /// A path as `readsOf` writes it, with `[]` for every index.
    static func canonicalRead(_ steps: [Paths.Step]) -> String {
        Paths.format(steps.map { if case .index = $0 { return .items } else { return $0 } })
    }

    /// A dependent's path for a form library, by the row and the key of the field that changed where
    /// the two share a list or an open object, so a row's dependents are that row's: `items[].price`
    /// for `items.2.room` is `items.2.price`, and `labels.*.note` for `labels.nl.text` is
    /// `labels.nl.note`. What they do not share keeps `[]` and `*`. `read` is what the change was found
    /// by, as `readsOf` writes it.
    static func placeDependent(_ dependent: String, _ read: String, _ changed: [Paths.Step]) -> String {
        let readSteps = Paths.parse(read)
        var shared = true
        return Paths.format(Paths.parse(dependent).enumerated().map { at, step in
            shared = shared && at < changed.count && at < readSteps.count && same(step, readSteps[at])
            return shared ? changed[at] : step
        })
    }

    /// Whether two steps are alike, with keys compared by their scalars, as JavaScript compares text.
    private static func same(_ one: Paths.Step, _ other: Paths.Step) -> Bool {
        if case .key(let first) = one, case .key(let second) = other { return JSON.sameText(first, second) }
        return one == other
    }

    // MARK: Progress

    /// Whether a value is one of a field's choices now, or the field has none. A list of choices is,
    /// while one of its items still is.
    private static func isChoice(_ field: AnyValue?, _ value: AnyValue, _ resolve: Resolver) -> Bool {
        let options = Derived.options(field, resolve)
        if options.isEmpty { return true }
        let offered = { (item: AnyValue) in options.contains { JSON.same($0.value, item) } }
        if case .array(let items) = value { return items.contains(where: offered) }
        return offered(value)
    }

    /// The fields required now in a value, by dots with each row's index, with each node's matching
    /// mutations applied for the value at it, inside the objects, open keys and rows the value holds,
    /// and those of them without a value. A field that is absent is not there, as validation reads it.
    static func progressOf(_ node: AnyValue?, _ value: AnyValue?, _ adjust: Adjust, _ resolve: Resolver, read: Reader? = nil) -> SchemaProgress {
        var required: [String] = []
        var missing: [String] = []
        // `seen` is the schemas followed at this place in the value, which going deeper into it starts
        // again, so a schema that holds itself counts at every depth, as far as validating follows one.
        func visit(_ current: AnyValue?, _ at: String, _ value: AnyValue?, _ depth: Int = 0, _ seen: [String] = []) {
            guard depth <= Engine.maxReferenceDepth else { return }
            var resolved = adjust(current, value)
            var followed = seen
            while let reference = JSON.object(resolved), let key = JSON.string(reference["schema"]) {
                if followed.contains(key) { return }
                followed.append(key)
                resolved = adjust(Engine.referenceOf(reference, resolve).map { .object($0) }, value)
            }
            // The variant the value says it is, or the branch that takes it, such as a nullable object's.
            guard let rules = JSON.object(resolved) else { return }
            if let variant = Variants.variantFor(rules, value, resolve) {
                return visit(.object(variant), at, value, depth, followed)
            }
            if JSON.array(rules["oneOf"]) != nil, let value, let branch = Engine.soleBranch(rules, value, resolve) {
                return visit(branch, at, value, depth, followed)
            }
            if let list = JSON.array(value) {
                guard let items = rules["items"] else { return }
                for (index, item) in list.enumerated() { visit(items, join(at, String(index)), item, depth + 1) }
                return
            }
            guard case .object(let object)? = value else { return }
            let properties = JSON.object(rules["properties"])
            let keys = Engine.requiredKeys(rules, value)
            let asked = Set(keys.map(\.key))
            for (name, _) in keys {
                let field = properties?[name]
                // An object is no field to fill: its own required fields are, below.
                if JSON.object(field)?["excluded"] == .bool(true) || Reading.holdsObject(field, resolve) { continue }
                let path = joinKey(at, name)
                let given = object[name]
                required.append(path)
                // The choices it has now, such as those a lookup by another field gives.
                var choices = field
                if let read, let object = JSON.object(field), !Keywords.names(object).isEmpty { choices = .object(Keywords.describe(object, read, value)) }
                if given == nil || given == .array([]) || !isChoice(choices, given!, resolve) { missing.append(path) }
            }
            // In name order, which every SDK can follow whatever its maps keep. A required object
            // nothing was entered for counts what it asks for.
            for name in JSON.sorted((properties ?? [:]).keys) {
                let field = properties![name]
                if let child = object[name] { visit(field, joinKey(at, name), child, depth + 1) }
                else if asked.contains(name), JSON.object(field)?["excluded"] != .bool(true), Reading.holdsObject(field, resolve) {
                    visit(field, joinKey(at, name), .object([:]), depth + 1, followed)
                }
            }
            if let values = rules["additionalProperties"], case .object = values {
                for name in JSON.sorted(object.keys) where properties.flatMap({ JSON.entry($0, name) }) == nil {
                    visit(values, joinKey(at, name), object[name], depth + 1)
                }
            }
        }
        visit(node, "", value)
        return SchemaProgress(required: required, missing: missing)
    }
}
