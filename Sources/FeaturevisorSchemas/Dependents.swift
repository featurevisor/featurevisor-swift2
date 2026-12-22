import Featurevisor
import Foundation

// Which fields to validate again when another changes.

/// Names in the order they were added, each once.
private struct Names {
    private(set) var all: [String] = []
    private var held: Set<String> = []

    init(_ names: [String] = []) { names.forEach { add($0) } }

    mutating func add(_ name: String) {
        if held.insert(name).inserted { all.append(name) }
    }

    func contains(_ name: String) -> Bool { held.contains(name) }
}

extension Views {
    /// A node with the shapes of its `oneOf` as an operation that writes some leaves them.
    private static func reshaped(_ operation: Node, _ written: Written, _ resolve: Resolver) -> Node {
        var node = Engine.followNode(written.before, resolve) ?? [:]
        let shapes = JSON.array(node["oneOf"]) ?? []
        // The whole list, one shape in the place of another, or one beside the others.
        var others: [AnyValue] = []
        if operation["op"] != .string("set") {
            others = shapes
        } else if written.rest.count > 1 {
            others = shapes.enumerated().filter { .int($0.offset) != written.rest[1] }.map { $0.element }
        }
        let value = operation["value"] ?? .null
        node["oneOf"] = .array(others + (JSON.array(value) ?? [value]))
        return node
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

    /// Whether an operation writes into `required` or `dependentRequired`, so the fields it names are
    /// asked for or not, and no more.
    private static func listsFields(_ written: Written) -> Bool {
        let keyword = written.rest.first
        return keyword == .string("required") || keyword == .string("dependentRequired")
    }

    /// The fields, relative to a node, that one of its mutation's operations changes: the field it
    /// writes into, or for a change to what that object requires, every field it names. One that sets
    /// or removes a whole list changes every field the list can hold too, whether the node, another
    /// mutation or a schema it reaches into put it there. A change to `messages` changes no rule.
    private static func changedFields(
        _ operation: Node, _ written: Written, _ listed: (String, String) -> [AnyValue?], _ resolve: Resolver
    ) -> [String] {
        guard case .string(let keyword)? = written.rest.first else { return written.at.isEmpty ? [] : [written.at] }
        if listsFields(written) {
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

    /// Whether a path as `readsOf` writes it leads inside what another does.
    private static func isInside(_ path: String, _ around: String) -> Bool {
        var rest = path.utf8[...]
        for byte in around.utf8 where rest.popFirst() != byte { return false }
        return rest.first == UInt8(ascii: ".") || rest.first == UInt8(ascii: "[")
    }

    /// The fields to validate again when another changes, by what that one is read as.
    struct Dependents {
        var index: [String: [String]] = [:]
        /// Those of them whose rules change inside them too, where the others are only asked for or told of.
        var reaching: [String: Set<String>] = [:]
    }

    /// Whether a field's rules can take an object, so it can be there with nothing in it.
    private static func canHoldObject(_ field: AnyValue?, _ resolve: Resolver) -> Bool {
        var target = JSON.object(field)
        if let reference = target, JSON.string(reference["schema"]) != nil { target = Engine.referenceOf(reference, resolve) }
        guard let target else { return false }
        return target["type"] == .string("object") || JSON.object(target["properties"]) != nil || JSON.array(target["oneOf"]) != nil
    }

    /// Collects the names of an object's own fields, its variants' too, and of those it requires,
    /// since an open object can require a key it does not list.
    private static func ownFields(_ node: AnyValue?, _ resolve: Resolver, _ listed: inout Names, _ required: inout Names, _ seen: [String]) {
        guard let object = JSON.object(node) else { return }
        if let key = JSON.string(object["schema"]) {
            if !seen.contains(key) {
                ownFields(Engine.referenceOf(object, resolve).map { .object($0) }, resolve, &listed, &required, seen + [key])
            }
            return
        }
        for name in JSON.sorted((JSON.object(object["properties"]) ?? [:]).keys) { listed.add(name) }
        for name in JSON.array(object["required"]) ?? [] { if case .string(let name) = name { required.add(name) } }
        for branch in JSON.array(object["oneOf"]) ?? [] { ownFields(branch, resolve, &listed, &required, seen) }
    }

    /// The path of a node's child, as `children` names it: a key, its items or its values, or a branch at its own.
    private static func childPath(_ at: String, _ name: String?, _ many: String?) -> String {
        name.map { joinKey(at, $0) } ?? (many == "[]" ? at + "[]" : many.map { join(at, $0) } ?? at)
    }

    /// Collects the path of everything inside a node at a place, at every depth.
    private static func pathsInside(_ node: AnyValue?, _ at: String, _ resolve: Resolver, _ found: inout Names, _ seen: [String], _ depth: Int = 0) {
        guard depth < Engine.maxValueDepth, let object = JSON.object(node) else { return }
        if let key = JSON.string(object["schema"]) {
            if !seen.contains(key) {
                pathsInside(Engine.referenceOf(object, resolve).map { .object($0) }, at, resolve, &found, seen + [key], depth + 1)
            }
            return
        }
        children(object) { child, name, many in
            let path = childPath(at, name, many)
            if name != nil || many != nil { found.add(path) }
            pathsInside(child, path, resolve, &found, seen, depth + 1)
        }
    }

    /// Which fields, relative to a node, to validate again when another changes: for each field the
    /// conditions of a mutation or an issue entry read, at any depth and through references, the
    /// fields that mutation changes and the field that entry reports at, whether its conditions match
    /// now or not, as `readsOf` writes paths. An entry's `params` read too, since its message words
    /// what they read. An entry also waits while a field it reads, or its own, is malformed, so what
    /// can change the rules there changes the entry's answer, and any rule reads an excluded field as
    /// absent.
    static func dependentsOf(_ node: AnyValue?, _ resolve: Resolver) -> Dependents {
        var index: [String: [String]] = [:]
        // The keys in the order added, so a list has the same order each time.
        var order: [String] = []
        // What each list holds, since a wide group lists thousands.
        var listed: [String: Set<String>] = [:]
        var reaching: [String: Set<String>] = [:]
        var entries: [(reads: [String], target: String)] = []
        // The fields a field excludes or asks for, by that field.
        var decides: [(by: String, field: String, excludes: Bool)] = []
        // The places that hold an object, which is there once it is asked for, even with no value in
        // it, and the fields it then requires.
        var objects: [String: Names] = [:]
        // The places whose `required` a mutation writes, and those it writes whole, which can change
        // what an object always requires.
        var rewritten: Set<String> = []
        // The fields mutations require in an object, by the object's place.
        var brought: [String: [String]] = [:]
        // What mutations write, by its place, and the fields they write whole, which the schema need
        // not list.
        var parts: [(at: String, part: AnyValue?)] = []
        var wholes: [(at: String, owner: String, inBranch: Bool)] = []
        // The field that tells an object's variants apart, by the object's place.
        var telling: [String: String] = [:]
        func put(_ read: String, _ target: String) {
            if index[read] == nil { order.append(read) }
            if listed[read, default: []].insert(target).inserted { index[read, default: []].append(target) }
        }
        func add(_ read: String, _ target: String, reaches: Bool = false) {
            if target.isEmpty || target == read { return }
            put(read, target)
            if reaches { reaching[read, default: []].insert(target) }
        }
        // A field told of what is inside it is a dependent of itself, so a change inside finds it.
        func addSelf(_ target: String) {
            if !target.isEmpty { put(target, target) }
        }
        func reaches(_ read: String, _ target: String) -> Bool { reaching[read]?.contains(target) ?? false }
        // Choosing another variant takes away the fields of the one before.
        func takesAway(_ by: String, _ field: String) {
            add(by, field, reaches: true)
            decides.append((by, field, true))
        }
        func choose(_ current: Node, _ at: String) {
            let variants = Variants.of(current, resolve)
            // Items that repeat, and a value that fits no shape or several, are told at the list and the choice.
            if current["uniqueItems"] == .bool(true) || (variants == nil && Derived.nonNullBranch(current, resolve) == nil) {
                addSelf(at)
            }
            guard let variants else { return }
            let by = joinKey(at, variants.key)
            telling[at] = by
            for branch in variants.branches {
                for name in JSON.sorted((JSON.object(branch.node["properties"]) ?? [:]).keys) {
                    takesAway(by, joinKey(at, name))
                }
            }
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
                let written = write.written
                let place = placed(at, written.at)
                let whole = written.rest.isEmpty
                let keyword = written.rest.first
                let fields = changedFields(write.operation, written, listed, resolve)
                // A field written whole, or in another variant, is excluded, or not, as what is written says.
                let excludes = whole || keyword == .string("oneOf")
                    || (JSON.object(written.part) != nil && someNode(written.part, resolve) { $0["excluded"] != nil })
                let requires = keyword == .string("required")
                if whole || requires { rewritten.insert(place) }
                parts.append((place, written.part))
                if whole, let within = written.owner { wholes.append((place, placed(at, within), written.inBranch)) }
                namesIn(JSON.object(written.part)?["required"], &brought[place, default: []])
                let reachesInside = !listsFields(written)
                inputs(write.mutation["conditions"]) { path in
                    let by = joinDots(at, path)
                    for field in fields {
                        let target = placed(at, field)
                        add(by, target, reaches: reachesInside)
                        if excludes || requires { decides.append((by, target, excludes)) }
                    }
                }
                // What it writes reads once the mutation matches, as what the node holds does.
                visit(written.part, place, seen, ownerOf(at, written, owner), depth + 1)
                if keyword == .string("oneOf"), write.operation["op"] != .string("remove") {
                    choose(reshaped(write.operation, written, resolve), place)
                }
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
            choose(current, at)
            if let dependent = JSON.object(current["dependentRequired"]) {
                for trigger in JSON.sorted(dependent.keys) {
                    var names: [String] = []
                    namesIn(dependent[trigger], &names)
                    let by = joinKey(at, trigger)
                    for name in names {
                        let target = joinKey(at, name)
                        add(by, target)
                        decides.append((by, target, false))
                    }
                }
            }
            if let key = JSON.string(current["schema"]), !seen.contains(key) {
                visit(Engine.referenceOf(current, resolve).map { .object($0) }, at, seen + [key], owner, depth + 1)
            }
            children(current) { child, name, many in
                visit(child, childPath(at, name, many), seen, name != nil || many == "*" ? at : owner, depth + 1)
            }
        }
        visit(node, "", [], nil, 0)
        for (at, owner, inBranch) in wholes where inBranch {
            if let by = telling[owner] { takesAway(by, at) }
        }
        var added = Names(wholes.map { $0.at })
        for (at, part) in parts { pathsInside(part, at, resolve, &added, []) }
        // An optional object left with no values once read is not there, so each field inside one
        // decides whether its own fields are asked for, at every depth, the fields mutations add too.
        // One its parent always requires is there whatever its fields hold, so they decide nothing.
        func optional(_ child: AnyValue?, _ path: String, _ always: Bool, _ seen: [String]) {
            guard canHoldObject(child, resolve) else { return }
            var own = Names()
            var required = Names(brought[path] ?? [])
            ownFields(child, resolve, &own, &required, seen)
            // Two variants can each hold a group of one name.
            for name in required.all { objects[path, default: Names()].add(joinKey(path, name)) }
            if objects[path] == nil { objects[path] = Names() }
            if always { return }
            for name in required.all { own.add(name) }
            let fields = own.all.map { joinKey(path, $0) }
            var found = Names()
            pathsInside(child, path, resolve, &found, seen)
            for field in added.all where isInside(field, path) { found.add(field) }
            for read in found.all { for field in fields { add(read, field) } }
        }
        func optionals(_ current: AnyValue?, _ at: String, _ seen: [String], _ depth: Int) {
            guard depth < Engine.maxValueDepth, let object = JSON.object(current) else { return }
            if let key = JSON.string(object["schema"]) {
                if !seen.contains(key) { optionals(Engine.referenceOf(object, resolve).map { .object($0) }, at, seen + [key], depth + 1) }
                return
            }
            children(object) { child, name, many in
                let path = childPath(at, name, many)
                // Items, open values and branches are never left out for being empty, and a mutation
                // can change what the parent requires.
                let always = name.map { name in
                    (JSON.array(object["required"]) ?? []).contains(.string(name)) && !rewritten.contains(at) && !Derived.takesNull(child, resolve)
                } ?? true
                optional(child, path, always, seen)
                optionals(child, path, seen, depth + 1)
            }
        }
        optionals(node, "", [], 0)
        for (at, part) in parts {
            if added.contains(at) { optional(part, at, false, []) }
            optionals(part, at, [], 0)
        }
        for (by, field, excludes) in decides where !excludes {
            for required in objects[field]?.all ?? [] { add(by, required) }
        }
        // Entries judge no shape themselves, so one pass over what the rest can change is enough.
        let shaped = order
        for entry in entries {
            for read in entry.reads { add(read, entry.target) }
            addSelf(entry.target)
            let waitsFor = entry.reads + [entry.target]
            for changed in shaped {
                let waits = (index[changed] ?? []).contains { field in
                    waitsFor.contains { each in
                        field == each || isInside(field, each) || (isInside(each, field) && reaches(changed, field))
                    }
                }
                if waits { add(changed, entry.target) }
            }
        }
        // Rules read an excluded field as absent, which changes what holds it too, and an empty object
        // as there only once it is asked for. So what decides either decides what they answer too,
        // through as many fields as decide about one another in turn.
        var known = Names(order)
        for decided in decides { known.add(decided.by) }
        var leads: [String: Names] = [:]
        var leading: [String] = []
        for (by, field, excludes) in decides {
            for read in known.all {
                let reached = read == field
                    ? excludes || objects[field] != nil
                    : excludes && (isInside(read, field) || isInside(field, read))
                if !reached { continue }
                if leads[by] == nil { leading.append(by) }
                leads[by, default: Names()].add(read)
            }
        }
        // What each field names before any of this is added, since a walk reaches every step itself.
        let own = index
        for by in leading {
            // Each read reached once, in the order it was found.
            var found = Names([by])
            var next = 0
            while next < found.all.count {
                for read in leads[found.all[next]]?.all ?? [] { found.add(read) }
                next += 1
            }
            for read in found.all {
                for target in own[read] ?? [] { add(by, target, reaches: reaches(read, target)) }
            }
        }
        return Dependents(index: index, reaching: reaching)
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
}
