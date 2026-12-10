import Featurevisor
import Foundation

/// Set once a condition fails a schema's evaluation, which then answers `.error`, so the walk
/// words no more issues: the caller never gets them, and nothing of the application's runs on them.
final class Halt {
    var conditionFailed = false
}

/// One validation: where issues go and how they are worded.
final class Run {
    let schema: String
    var issues: [SchemaIssue] = []
    let sources: Messages.Sources
    let translate: (@Sendable (SchemaIssue, MessageInfo) -> String?)?
    /// Counting `oneOf` branches only notes whether a branch failed, without wording anything.
    let trial: Bool
    var failed = false
    /// The paths of the issues of shape found so far, which hold back the `issues` entries that read them.
    var shapes: [[PathKey]] = []
    /// How many references the walk follows at this point, which only a value nested as deep can need.
    var depth = 0
    /// Answers conditions in the schema's package evaluation, with the context its modules leave.
    let match: Matcher
    /// Says when a condition failed the schema's evaluation, in a validation that answers through it.
    let halt: Halt?

    init(schema: String, sources: Messages.Sources, translate: (@Sendable (SchemaIssue, MessageInfo) -> String?)?,
         match: @escaping Matcher, trial: Bool = false, halt: Halt? = nil) {
        self.schema = schema
        self.sources = sources
        self.translate = translate
        self.match = match
        self.trial = trial
        self.halt = halt
    }

    /// Whether a condition failed the evaluation, after which nothing is worded.
    var halted: Bool { halt?.conditionFailed == true }

    func trialRun() -> Run {
        let run = Run(schema: schema, sources: sources, translate: translate, match: match, trial: true, halt: halt)
        run.depth = depth
        return run
    }

    func untranslated() -> Run {
        Run(schema: schema, sources: sources, translate: nil, match: match, halt: halt)
    }
}

/// Answers a schema's conditions in its package evaluation, with `input` leaves reading the value at the node.
typealias Matcher = (_ conditions: AnyValue, _ input: @escaping ConditionReader) -> Bool

/// Where validation is in a value: its path, its message path and the schema messages around it.
struct Position {
    var path: [PathKey]
    var lookup: Messages.Lookup
}

/// A compiled schema node.
typealias Validator = (AnyValue, Run, Position) -> Void

/// Schemas of the current datafile by key, compiled.
protocol Resolver: AnyObject {
    func resolve(_ key: String) -> (node: Node, validate: Validator)?
    /// A schema's node, without compiling it, for what reads a node: references, annotations and messages.
    func node(_ key: String) -> Node?
    /// Reports, once, a schema that follows references deeper than any value can need, which fails the value.
    func referenceTooDeep(_ schema: String)
    /// Reports, once, a pattern ICU cannot compile, which fails every value.
    func unsupportedPattern(_ pattern: String)
    /// Reports, once, mutations the interpreter refuses, whose node then fails every value.
    func mutationFailed(_ schema: String, _ error: Error)
}

/// Compiles schema nodes, as the datafile holds them, into validators: the port of the JavaScript package's engine.
enum Engine {
    /// References a walk follows inside one another. Only a schema that references itself
    /// without reading deeper into the value gets this far, so the walk fails closed there.
    static let maxReferenceDepth = 128

    /// Issues after which an object's `issues` could not trust the values they compare.
    /// Issues after which an object's `issues` could not trust the values they compare, `format` among them,
    /// since the operators that read timestamps and versions cannot compare a value that is neither.
    static let shapeCodes: Set<IssueCode> = [.type, .required, .enum, .const, .additionalProperties, .oneOf, .schemaNotFound, .format]

    /// Reports an issue at one position: its path, and the messages and title around it.
    /// A check's own message, when it has one, comes before every other wording.
    static func report(_ run: Run, _ at: Position, _ code: IssueCode, _ params: [String: AnyValue], own: String? = nil) {
        run.failed = true
        if shapeCodes.contains(code) { run.shapes.append(at.path) }
        // Once a condition failed the evaluation, the value fails closed and these issues are dropped.
        if run.trial || run.halted { return }
        var params = params
        // The field's title, so a message can say `{title} is required`.
        if let title = at.lookup.title { params["title"] = .string(title) }
        let message = Messages.choose(code, params, at.path, at.lookup, run.sources, own: own)
        run.issues.append(SchemaIssue(message: message, path: at.path, code: code, params: params, schema: run.schema, mutation: nil))
    }

    /// Hands each issue from an index on to the instance's `message`, the last step of its wording,
    /// once mutations have named theirs, so a translator sees `mutation` too.
    static func translate(_ run: Run, from: Int = 0) {
        guard let translate = run.translate, from < run.issues.count, !run.halted else { return }
        for index in from..<run.issues.count {
            if let message = translate(run.issues[index], run.sources.info) {
                run.issues[index] = run.issues[index].with(message: message)
            }
        }
    }

    /// A node's annotations, over those of the schema it references, so the reference's own win.
    static func annotations(_ node: AnyValue?, _ resolve: Resolver, seen: Set<String> = []) -> Node? {
        guard let map = JSON.object(node) else { return nil }
        let own = JSON.object(map["annotations"])
        guard let schema = JSON.string(map["schema"]), !seen.contains(schema) else { return own }
        let referenced = annotations(resolve.node(schema).map { .object($0) }, resolve, seen: seen.union([schema]))
        if let referenced, let own { return referenced.merging(own) { _, new in new } }
        return own ?? referenced
    }

    /// A node's `title` annotation, through the schema it references.
    static func title(_ node: AnyValue?, _ resolve: Resolver) -> String? {
        JSON.string(annotations(node, resolve)?["title"])
    }

    /// What an `enum`'s `options` annotation says about one value, keyed by the value, or its JSON text.
    static func optionEntry(_ node: Node, _ value: AnyValue) -> Node? {
        guard let options = JSON.object(JSON.object(node["annotations"])?["options"]) else { return nil }
        return JSON.object(options[JSON.string(value) ?? JSON.stringify(value)])
    }

    /// Each choice's title, when every choice has one, for an `enum` issue's `titles`.
    private static func putTitles(_ params: inout [String: AnyValue], _ entries: [Node?]) {
        let titles = entries.map { JSON.string($0?["title"]) }
        guard !titles.isEmpty, titles.allSatisfy({ $0 != nil }) else { return }
        params["titles"] = .array(titles.map { .string($0!) })
    }

    /// Schema messages around a field: its own node's, and a referenced schema's root's.
    static func ownScopes(_ node: AnyValue?, base: Int, _ resolve: Resolver, into scopes: inout [Messages.Scope], seen: Set<String> = []) {
        guard let map = JSON.object(node) else { return }
        if let messages = JSON.object(map["messages"]) { scopes.append(Messages.Scope(messages: messages, base: base)) }
        if let schema = JSON.string(map["schema"]), !seen.contains(schema) {
            ownScopes(resolve.node(schema).map { .object($0) }, base: base, resolve, into: &scopes, seen: seen.union([schema]))
        }
    }

    /// The node a reference resolves to, through any chain of references.
    static func resolveNode(_ node: AnyValue?, _ resolve: Resolver) -> Node? {
        target(node, resolve)?.node
    }

    /// The node a reference resolves to and the schema it came to, which names it where nodes have
    /// no identity: a walk that must stop at a schema that comes back to itself keeps these keys
    /// for the nodes on its way. An inline node has none, since it cannot come back.
    static func target(_ node: AnyValue?, _ resolve: Resolver) -> (node: Node, schema: String?)? {
        var seen = Set<String>()
        var current = node
        var last: String?
        while true {
            guard let map = JSON.object(current) else { return nil }
            guard let schema = JSON.string(map["schema"]) else { return (map, last) }
            guard seen.insert(schema).inserted else { return nil }
            last = schema
            current = resolve.node(schema).map { .object($0) }
        }
    }

    /// The kinds of value a branch takes, or nil when the branch alone cannot say.
    private static func branchKinds(_ resolved: Node) -> Set<String>? {
        if JSON.array(resolved["oneOf"]) != nil { return nil }
        if let type = JSON.string(resolved["type"]), !type.isEmpty { return [type == "integer" ? "number" : type] }
        if let constant = resolved["const"] { return [JSON.kind(constant)] }
        if let options = JSON.array(resolved["enum"]) { return Set(options.map(JSON.kind)) }
        return nil
    }

    /// The branch that takes each kind of value, or nil unless every branch can say what it takes and no kind repeats.
    private static func kindSelection(_ branchNodes: [AnyValue], _ resolve: Resolver) -> [String: Int]? {
        var select: [String: Int] = [:]
        for (index, branch) in branchNodes.enumerated() {
            guard let kinds = resolveNode(branch, resolve).flatMap(branchKinds) else { return nil }
            for kind in kinds {
                if select.updateValue(index, forKey: kind) != nil { return nil }
            }
        }
        return select
    }

    /// Whether a node is a `oneOf` whose every branch is a `const`, a list of choices like an `enum`.
    static func isConstList(_ node: Node, _ resolve: Resolver) -> Bool {
        guard let branches = JSON.array(node["oneOf"]), !branches.isEmpty else { return false }
        return branches.allSatisfy { resolveNode($0, resolve)?["const"] != nil }
    }

    private static func compileConstList(_ node: Node, _ resolve: Resolver) -> Validator {
        let branches = JSON.array(node["oneOf"]) ?? []
        return { value, run, at in
            let options = branches.map { resolveNode($0, resolve)?["const"] ?? .null }
            if options.contains(where: { JSON.same(value, $0) }) { return }
            var params: [String: AnyValue] = ["options": .array(options)]
            putTitles(&params, branches.map { annotations($0, resolve) })
            report(run, at, .enum, params)
        }
    }

    private static func compileOneOf(_ node: Node, _ resolve: Resolver) -> Validator {
        if isConstList(node, resolve) { return compileConstList(node, resolve) }
        let branchNodes = JSON.array(node["oneOf"]) ?? []
        let branches = branchNodes.map { compileNode($0, resolve) }
        return { value, run, at in
            // The branch that takes each kind of value, when no two branches take the same kind. Read again
            // each time, since a branch's reference can resolve to another schema, and values have no identity to keep it by.
            if let select = kindSelection(branchNodes, resolve) {
                // The value's type selects a branch, whose own issues are the ones reported.
                if let selected = select[JSON.kind(value)] {
                    branches[selected](value, run, at)
                } else {
                    report(run, at, .oneOf, ["matches": .int(0)])
                }
                return
            }
            var matches = 0
            for branch in branches {
                let trial = run.trialRun()
                branch(value, trial, at)
                if !trial.failed { matches += 1 }
            }
            if matches != 1 { report(run, at, .oneOf, ["matches": .int(matches)]) }
        }
    }

    private static func compileString(_ node: Node, _ resolve: Resolver) -> Validator {
        let minLength = JSON.number(node["minLength"]).map { _ in node["minLength"]! }
        let maxLength = JSON.number(node["maxLength"]).map { _ in node["maxLength"]! }
        let format = JSON.string(node["format"])
        let source = JSON.string(node["pattern"])
        let pattern = source.flatMap(Patterns.compile)
        return { value, run, at in
            guard case .string(let text) = value else { return }
            if format == "date-time", getPortableTimestamp(text) == nil {
                report(run, at, .format, ["format": .string("date-time")])
            } else if format == "semver", !isValidVersion(text) {
                report(run, at, .format, ["format": .string("semver")])
            }
            if minLength != nil || maxLength != nil {
                let length = JSON.codePointLength(text)
                if let minLength, Double(length) < JSON.number(minLength)! {
                    report(run, at, .minLength, ["minLength": minLength, "length": .int(length)])
                }
                if let maxLength, Double(length) > JSON.number(maxLength)! {
                    report(run, at, .maxLength, ["maxLength": maxLength, "length": .int(length)])
                }
            }
            if let source {
                if let pattern {
                    if !Patterns.test(pattern, text) { report(run, at, .pattern, ["pattern": .string(source)]) }
                } else {
                    // A pattern ICU cannot compile fails closed, since no value can be shown to match it.
                    resolve.unsupportedPattern(source)
                    report(run, at, .pattern, ["pattern": .string(source)])
                }
            }
        }
    }

    private static func compileNumber(_ node: Node) -> Validator {
        let minimum = JSON.number(node["minimum"]).map { _ in node["minimum"]! }
        let maximum = JSON.number(node["maximum"]).map { _ in node["maximum"]! }
        return { value, run, at in
            guard let number = JSON.number(value) else { return }
            if let minimum, number < JSON.number(minimum)! { report(run, at, .minimum, ["minimum": minimum, "value": value]) }
            if let maximum, number > JSON.number(maximum)! { report(run, at, .maximum, ["maximum": maximum, "value": value]) }
        }
    }

    private static func compileArray(_ node: Node, _ resolve: Resolver) -> Validator {
        let minItems = JSON.number(node["minItems"]).map { _ in node["minItems"]! }
        let maxItems = JSON.number(node["maxItems"]).map { _ in node["maxItems"]! }
        let items = node["items"].map { compileNode($0, resolve) }
        let unique = node["uniqueItems"] == .bool(true)
        return { value, run, at in
            guard case .array(let list) = value else { return }
            if let minItems, Double(list.count) < JSON.number(minItems)! {
                report(run, at, .minItems, ["minItems": minItems, "count": .int(list.count)])
            }
            if let maxItems, Double(list.count) > JSON.number(maxItems)! {
                report(run, at, .maxItems, ["maxItems": maxItems, "count": .int(list.count)])
            }
            if unique {
                outer: for index in list.indices.dropFirst() {
                    for earlier in 0..<index where JSON.same(list[earlier], list[index]) {
                        report(run, at, .uniqueItems, ["index": .int(index)])
                        break outer
                    }
                }
            }
            let mpath = at.lookup.mpath + ["[]"]
            for (index, item) in list.enumerated() {
                let position = Position(path: at.path + [.index(index)], lookup: Messages.Lookup(mpath: mpath, scopes: at.lookup.scopes))
                if let items { items(item, run, position) }
                else if case .string = item {} else {
                    // An array without `items` holds strings only.
                    report(run, position, .type, ["type": .string("string"), "received": .string(JSON.kind(item))])
                }
            }
        }
    }

    private static func compileObject(_ node: Node, _ resolve: Resolver) -> Validator {
        let properties = JSON.object(node["properties"])
        var compiled: [String: Validator] = [:]
        for (key, property) in properties ?? [:] { compiled[key] = compileNode(property, resolve) }
        let required = (JSON.array(node["required"]) ?? []).compactMap(JSON.string)
        let additional = node["additionalProperties"]
        let compiledAdditional = additional.flatMap { JSON.object($0) != nil ? compileNode($0, resolve) : nil }
        // Anything but `true` or a schema, `false` included, takes no key beyond `properties`.
        let closed = additional != nil && additional != .bool(true) && compiledAdditional == nil

        return { value, run, at in
            guard case .object(let object) = value else { return }
            // Each key `required` lists must be there, whatever `properties` holds.
            for key in required where object[key] == nil {
                // A missing key's issue is at the key, worded by the messages for that field, with its title.
                let mpath = at.lookup.mpath + [key]
                var scopes = at.lookup.scopes
                let field = properties?[key]
                ownScopes(field, base: mpath.count, resolve, into: &scopes)
                report(run, Position(path: at.path + [.key(key)],
                                     lookup: Messages.Lookup(mpath: mpath, scopes: scopes, title: title(field, resolve))),
                       .required, ["key": .string(key)])
            }
            // Keys in a stable order, since Swift's dictionaries have none.
            for key in JSON.sorted(object.keys) {
                let child = object[key]!
                if let property = compiled[key] {
                    property(child, run, Position(path: at.path + [.key(key)], lookup: Messages.Lookup(mpath: at.lookup.mpath + [key], scopes: at.lookup.scopes)))
                } else if additional == .bool(true) {
                    continue
                } else if let compiledAdditional {
                    compiledAdditional(child, run, Position(path: at.path + [.key(key)], lookup: Messages.Lookup(mpath: at.lookup.mpath + ["*"], scopes: at.lookup.scopes)))
                } else if properties != nil || closed {
                    // An extra key has no field of its own, so the object that rejects it words its issue, without a title.
                    report(run, Position(path: at.path + [.key(key)], lookup: Messages.Lookup(mpath: at.lookup.mpath, scopes: at.lookup.scopes)),
                           .additionalProperties, ["key": .string(key)])
                } else if !JSON.isPrimitive(child) {
                    // Without `properties` or `additionalProperties`, an object is flat.
                    report(run, Position(path: at.path + [.key(key)], lookup: Messages.Lookup(mpath: at.lookup.mpath, scopes: at.lookup.scopes)),
                           .type, ["type": .string("primitive"), "received": .string(JSON.kind(child))])
                }
            }
        }
    }

    private static func typeMatches(_ type: String, _ value: AnyValue) -> Bool {
        switch type {
        case "string": if case .string = value { return true } else { return false }
        case "integer": return JSON.isInteger(value)
        case "number": return JSON.isFiniteNumber(value)
        case "boolean": if case .bool = value { return true } else { return false }
        case "array": if case .array = value { return true } else { return false }
        case "object": if case .object = value { return true } else { return false }
        default: return true
        }
    }

    private static func compileRules(_ node: Node, _ resolve: Resolver) -> Validator {
        if let reference = JSON.string(node["schema"]) {
            return { value, run, at in
                guard run.depth < maxReferenceDepth else {
                    resolve.referenceTooDeep(run.schema)
                    report(run, at, .refineError, [:])
                    return
                }
                guard let target = resolve.resolve(reference) else {
                    report(run, at, .schemaNotFound, ["schema": .string(reference)])
                    return
                }
                run.depth += 1
                defer { run.depth -= 1 }
                target.validate(value, run, at)
            }
        }
        if JSON.array(node["oneOf"]) != nil { return compileOneOf(node, resolve) }

        // A listed timestamp must still be one, so its typed rules run after the value matches.
        let typed = JSON.string(node["format"]) == "date-time" ? compileTyped(node, resolve) : nil

        if let constant = node["const"] {
            return { value, run, at in
                if !JSON.same(value, constant) { report(run, at, .const, ["const": constant]) }
                else { typed?(value, run, at) }
            }
        }
        if let options = JSON.array(node["enum"]) {
            return { value, run, at in
                if options.contains(where: { JSON.same(value, $0) }) {
                    typed?(value, run, at)
                    return
                }
                var params: [String: AnyValue] = ["options": .array(options)]
                putTitles(&params, options.map { optionEntry(node, $0) })
                report(run, at, .enum, params)
            }
        }
        return compileTyped(node, resolve)
    }

    /// A node's rules by its type: the type itself, then the keywords that type takes.
    private static func compileTyped(_ node: Node, _ resolve: Resolver) -> Validator {
        let rawType = node["type"]
        let type = JSON.string(rawType)
        let known = type.map { ["string", "integer", "number", "boolean", "array", "object"].contains($0) } ?? false
        // A type this package does not know, such as `null`, fails every value.
        let unknown = rawType != nil && !known
        // With a type, only its own keywords can apply, so only they are compiled.
        let string = type == nil || type == "string" ? compileString(node, resolve) : nil
        let number = type == nil || type == "integer" || type == "number" ? compileNumber(node) : nil
        let array = type == nil || type == "array" ? compileArray(node, resolve) : nil
        let object = type == nil || type == "object" ? compileObject(node, resolve) : nil
        return { value, run, at in
            if unknown, let rawType {
                report(run, at, .type, ["type": rawType, "received": .string(JSON.kind(value))])
                return
            }
            if known, let type, !typeMatches(type, value) {
                report(run, at, .type, ["type": .string(type), "received": .string(JSON.kind(value))])
                return
            }
            switch value {
            case .string: string?(value, run, at)
            case .int, .double: number?(value, run, at)
            case .array: array?(value, run, at)
            case .object: object?(value, run, at)
            default: break
            }
        }
    }

    /// The reader of `input` leaves for a value: each path read inside it.
    static func inputReader(_ value: AnyValue) -> ConditionReader {
        { path in readInput(value, path) }
    }

    /// The value at a dot path inside a value, through own keys only, for `input` leaves, or nil.
    static func readInput(_ value: AnyValue, _ path: String) -> AnyValue? {
        var current: AnyValue = value
        for part in path.split(separator: ".", omittingEmptySubsequences: false) {
            switch current {
            case .object(let object):
                guard let next = object[String(part)] else { return nil }
                current = next
            case .array(let array):
                // A list's own keys are its indexes and its length, as JavaScript reads `items.0.name`.
                if part == "length" { current = .int(array.count); continue }
                guard let index = Int(part), String(index) == part, array.indices.contains(index) else { return nil }
                current = array[index]
            default:
                return nil
            }
        }
        return current
    }

    /// Where the rule an issue reports sits in a node's rules, such as
    /// `properties.taxId.pattern`, and whether the walk reached it, which it does
    /// not through a reference or a `oneOf`.
    private static func rule(of rules: Node, _ path: [PathKey], _ code: IssueCode) -> ([AnyValue], Bool) {
        // A missing or an extra key is a rule of the object around it.
        let parent = code == .required || code == .additionalProperties
        let steps = parent ? Array(path.dropLast()) : path
        var at: [AnyValue] = []
        var current: AnyValue = .object(rules)
        for step in steps {
            let node = JSON.object(current)
            let properties = JSON.object(node?["properties"])
            if case .key(let key) = step, let property = properties?[key] {
                at += [.string("properties"), .string(key)]
                current = property
            } else if case .index = step, let items = node?["items"], JSON.object(items) != nil {
                at.append(.string("items"))
                current = items
            } else if let additional = node?["additionalProperties"], JSON.object(additional) != nil {
                at.append(.string("additionalProperties"))
                current = additional
            } else {
                return (at, false)
            }
        }
        if code == .required { at.append(.string("required")) }
        else if code == .additionalProperties, let last = path.last { at += [.string("properties"), .string(last.description)] }
        else { at.append(.string(code.rawValue)) }
        return (at, true)
    }

    /// Whether an operation's path reaches a rule, as a prefix of it or, when the rule was reached, beyond it.
    private static func reaches(_ operation: [AnyValue], _ rule: [AnyValue], whole: Bool) -> Bool {
        for (part, step) in zip(operation, rule) {
            // A selector picks an item by its fields, as any item can.
            if case .object = part { continue }
            if !JSON.same(part, step) || JSON.kind(part) != JSON.kind(step) { return false }
        }
        return operation.count <= rule.count || whole
    }

    static func hasMutations(_ node: Node) -> Bool {
        !(JSON.array(node["mutations"]) ?? []).isEmpty
    }

    /// Which of a node's mutations match the value at it, as an id such as `0,2,`.
    static func matchingMutations(_ node: Node, _ value: AnyValue, _ match: Matcher) -> String {
        let mutations = JSON.array(node["mutations"]) ?? []
        // `input` reads the value at this node, so a mutation in `address` reads the address's own fields.
        let input = inputReader(value)
        var id = ""
        for (index, mutation) in mutations.enumerated() {
            if match(JSON.object(mutation)?["conditions"] ?? .null, input) {
                id += "\(index),"
            }
        }
        return id
    }

    /// The positions of the mutations an id such as `0,2,` names.
    static func matchedOf(_ id: String) -> [Int] {
        id.split(separator: ",").compactMap { Int($0) }
    }

    /// A node's rules with the mutations an id names applied in order, without `mutations`.
    static func mutatedRules(_ node: Node, id: String) throws -> Node {
        let mutations = JSON.array(node["mutations"]) ?? []
        var rules: AnyValue = .object(node.filter { $0.key != "mutations" })
        for index in matchedOf(id) {
            let data = try JSONEncoder().encode(JSON.object(mutations[index])?["operations"] ?? .array([]))
            let operations = try JSONDecoder().decode([VariableMutationOperation].self, from: data)
            rules = try applyVariableOperations(rules, operations: operations)
        }
        return JSON.object(rules) ?? [:]
    }

    private final class Variants: @unchecked Sendable {
        let lock = NSLock()
        var byId: [String: (validate: Validator, rules: Node, matched: [Int])] = [:]
    }

    /// A node whose rules change under conditions: each value is validated against
    /// the node with every mutation whose conditions match applied, in order. Each
    /// combination of matches compiles once and is kept for the node. An issue
    /// whose rule a matching mutation set or changed names the last such mutation.
    private static func compileMutations(_ node: Node, _ resolve: Resolver) -> Validator {
        let mutations = (JSON.array(node["mutations"]) ?? []).map { JSON.object($0) ?? [:] }
        let variants = Variants()
        return { value, run, at in
            let id = matchingMutations(node, value, run.match)
            variants.lock.lock()
            var variant = variants.byId[id]
            variants.lock.unlock()
            if variant == nil {
                let matched = matchedOf(id)
                do {
                    let rules = try mutatedRules(node, id: id)
                    variant = (compileNode(.object(rules), resolve), rules, matched)
                } catch {
                    // Operations the interpreter refuses fail closed: no value can be shown to meet rules nobody can read.
                    resolve.mutationFailed(run.schema, error)
                    let failing: Validator = { _, run, at in report(run, at, .refineError, [:]) }
                    variant = (failing, [:], [])
                }
                variants.lock.lock()
                variants.byId[id] = variant
                variants.lock.unlock()
            }
            let (validate, rules, matched) = variant!
            let start = run.issues.count
            validate(value, run, at)
            guard !matched.isEmpty else { return }
            for position in start..<run.issues.count {
                let issue = run.issues[position]
                // A mutation inside the node applies last, so its claim stands.
                if issue.mutation != nil { continue }
                // An issue entry's issue sits at its own path, so the mutation is one that changed `issues`.
                let sets: ([AnyValue]) -> Bool
                if issue.code == .refine {
                    sets = { $0.contains(.string("issues")) }
                } else {
                    let (rule, whole) = rule(of: rules, Array(issue.path.dropFirst(at.path.count)), issue.code)
                    sets = { reaches($0, rule, whole: whole) }
                }
                for index in matched.reversed() {
                    let mutation = mutations[index]
                    let operations = JSON.array(mutation["operations"]) ?? []
                    let changes = operations.contains { operation in
                        JSON.array(JSON.object(operation)?["path"]).map(sets) ?? false
                    }
                    if changes, let key = JSON.string(mutation["key"]) {
                        run.issues[position] = issue.with(mutation: key)
                        break
                    }
                }
            }
        }
    }

    /// Whether `inner`, a path relative to an object, is `outer` or a path inside it.
    private static func atOrInside(_ inner: ArraySlice<PathKey>, _ outer: [String]) -> Bool {
        inner.count >= outer.count && zip(inner, outer).allSatisfy { $0.description == $1 }
    }

    /// An object's `issues`: after its own rules, each entry whose conditions match
    /// reports its issue at its path, with that field's title and the messages
    /// around it. An entry waits while an issue of shape sits at or inside its
    /// path, or anywhere in the object for an entry without one, as a check in code
    /// does, or at or inside a field its conditions read.
    private static func compileIssues(_ node: Node, _ rules: @escaping Validator, _ resolve: Resolver) -> Validator {
        let entries = (JSON.array(node["issues"]) ?? []).compactMap(JSON.object)
        // Each entry's own path, split once, then the paths its conditions read.
        let waits: [[[String]]] = entries.map { entry in
            let path = JSON.string(entry["path"]) ?? ""
            var own: [[String]] = [path.isEmpty ? [] : path.split(separator: ".", omittingEmptySubsequences: false).map(String.init)]
            Views.inputs(entry["conditions"]) { read in
                own.append(read.split(separator: ".", omittingEmptySubsequences: false).map(String.init))
            }
            return own
        }
        return { value, run, at in
            let before = run.shapes.count
            rules(value, run, at)
            guard case .object = value else { return }
            let found = run.shapes[before...].map { $0.dropFirst(min(at.path.count, $0.count)) }
            let input = inputReader(value)
            for (index, entry) in entries.enumerated() {
                if found.contains(where: { path in waits[index].contains { atOrInside(path, $0) } }) { continue }
                guard run.match(entry["conditions"] ?? .null, input) else { continue }
                let parts = waits[index][0].filter { !$0.isEmpty }
                var scopes = at.lookup.scopes
                var field: AnyValue? = .object(node)
                for (depth, part) in parts.enumerated() {
                    field = JSON.object(resolveNode(field, resolve)?["properties"])?[part]
                    ownScopes(field, base: at.lookup.mpath.count + depth + 1, resolve, into: &scopes)
                }
                let lookup = Messages.Lookup(
                    mpath: at.lookup.mpath + parts,
                    scopes: scopes,
                    title: parts.isEmpty ? at.lookup.title : title(field, resolve),
                    own: JSON.string(entry["message"])
                )
                report(run, Position(path: at.path + parts.map { .key($0) }, lookup: lookup), .refine, ["refine": entry["key"] ?? .null])
            }
        }
    }

    /// Compiles a schema node into a validator, with its messages and title in scope.
    static func compileNode(_ value: AnyValue, _ resolve: Resolver) -> Validator {
        guard case .object(let node) = value else { return { _, _, _ in } }
        if hasMutations(node) { return compileMutations(node, resolve) }
        let own = compileRules(node, resolve)
        let rules = (JSON.array(node["issues"]) ?? []).isEmpty ? own : compileIssues(node, own, resolve)
        let messages = JSON.object(node["messages"])
        let title = JSON.string(JSON.object(node["annotations"])?["title"])
        if messages == nil && title == nil { return rules }
        return { input, run, at in
            var lookup = at.lookup
            if let messages { lookup.scopes.append(Messages.Scope(messages: messages, base: at.lookup.mpath.count)) }
            // A reference's own title wins over the title of the schema it references.
            lookup.title = at.lookup.title ?? title
            rules(input, run, Position(path: at.path, lookup: lookup))
        }
    }
}
