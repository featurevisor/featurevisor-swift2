import Featurevisor
import Foundation

/// Set once a condition fails a schema's evaluation, which then answers `.error`, so the walk words
/// no more issues: the caller never gets them, and nothing of the application's runs on them.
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
    /// The references being followed, each beside how deep in the value it was followed, so one that comes
    /// back to its schema at the same value fails at once, rather than after as many steps as its branches multiply to.
    var following: [(key: String, level: Int)] = []
    /// Whether the walk already runs on a thread with room for the deepest value it can follow.
    var onLargeStack = false
    /// Answers conditions in the schema's package evaluation, with the context its modules leave.
    let match: Matcher
    /// Reads what a keyword or an entry's param names, in the same evaluation.
    let read: Reader?
    /// Says when a condition failed the schema's evaluation, in a validation that answers through it.
    let halt: Halt?
    /// How the value is read, for a schema that does not read every value as given.
    var reading: Reading?

    init(schema: String, sources: Messages.Sources, translate: (@Sendable (SchemaIssue, MessageInfo) -> String?)?,
         match: @escaping Matcher, read: Reader? = nil, trial: Bool = false, halt: Halt? = nil, reading: Reading? = nil) {
        self.schema = schema
        self.sources = sources
        self.translate = translate
        self.match = match
        self.read = read
        self.trial = trial
        self.halt = halt
        self.reading = reading
    }

    /// Whether a condition failed the evaluation, after which nothing is worded.
    var halted: Bool { halt?.conditionFailed == true }

    func trialRun() -> Run {
        let run = Run(schema: schema, sources: sources, translate: translate, match: match, read: read, trial: true, halt: halt, reading: reading)
        run.depth = depth
        run.following = following
        run.onLargeStack = onLargeStack
        return run
    }

    func untranslated() -> Run {
        Run(schema: schema, sources: sources, translate: nil, match: match, read: read, halt: halt, reading: reading)
    }
}

/// Answers a schema's conditions in its package evaluation, with `input` leaves reading the value at the node.
typealias Matcher = (_ conditions: AnyValue, _ input: @escaping ConditionReader) -> Bool

/// Where validation is in a value: its path, its message path and the schema messages around it. A
/// value that passes reports nothing, so a position keeps its parent and its own step, and builds the
/// paths only when an issue asks for them. One belongs to one validation, a thread at a time.
final class Position {
    private let parent: Position?
    private let step: PathKey?
    /// The step in the message path, or nil for one that adds none.
    private let messageStep: String?
    private var builtPath: [PathKey]?
    private var builtMessagePath: [String]?
    /// How many steps the path and the message path have.
    let depth: Int
    let messageDepth: Int
    var scopes: [Messages.Scope]
    /// The field's `title` annotation, which every issue about the field carries in its params.
    var title: String?
    /// An issue entry's `message`, the field's own, which the schema's scopes can replace.
    var own: String?
    /// The object the field sits in, whose fields a lookup's key can read.
    let around: AnyValue?

    init(path: [PathKey], lookup: Messages.Lookup, around: AnyValue? = nil) {
        parent = nil
        step = nil
        messageStep = nil
        builtPath = path
        builtMessagePath = lookup.mpath
        depth = path.count
        messageDepth = lookup.mpath.count
        scopes = lookup.scopes
        title = lookup.title
        own = lookup.own
        self.around = around
    }

    /// The position of a field or an item under this one. `mpath` is the step it adds to the message path.
    init(under parent: Position, _ step: PathKey, mpath: String?, around: AnyValue? = nil) {
        self.parent = parent
        self.step = step
        messageStep = mpath
        depth = parent.depth + 1
        messageDepth = parent.messageDepth + (mpath == nil ? 0 : 1)
        scopes = parent.scopes
        self.around = around
    }

    /// The same place with other messages around it.
    init(_ other: Position, scopes: [Messages.Scope], title: String?) {
        parent = other.parent
        step = other.step
        messageStep = other.messageStep
        builtPath = other.builtPath
        builtMessagePath = other.builtMessagePath
        depth = other.depth
        messageDepth = other.messageDepth
        self.scopes = scopes
        self.title = title
        own = other.own
        around = other.around
    }

    var path: [PathKey] {
        if let builtPath { return builtPath }
        let built = (parent?.path ?? []) + (step.map { [$0] } ?? [])
        builtPath = built
        return built
    }

    var mpath: [String] {
        if let builtMessagePath { return builtMessagePath }
        let built = (parent?.mpath ?? []) + (messageStep.map { [$0] } ?? [])
        builtMessagePath = built
        return built
    }

    var lookup: Messages.Lookup { Messages.Lookup(mpath: mpath, scopes: scopes, title: title, own: own) }
}

/// A compiled schema node.
typealias Validator = (AnyValue, Run, Position) -> Void

/// A type's rules as a validator, made for the node itself with nil, or for a copy whose keywords hold what they read.
typealias Typed = (Node?) -> Validator

/// Why a schema fails values closed, reported once per datafile by the store as an error diagnostic.
enum Failure {
    case pattern(String)
    case mutation(schema: String, error: Error)
    case referenceDepth(schema: String)
    /// A key or a `format` this release does not read, from a newer release, by its name.
    case keyword(schema: String, keyword: String, format: String?)
    /// A keyword's value that has none, or one the keyword cannot use, by what it reads.
    case read(code: String, schema: String, keyword: String, read: String)
    case skipped(schema: String, keyword: String, read: String)
}

/// Schemas of the current datafile by key, compiled.
protocol Resolver: AnyObject {
    func resolve(_ key: String) -> (node: Node, validate: Validator)?
    /// A schema's node, without compiling it, for what reads a node: references, annotations and messages.
    func node(_ key: String) -> Node?
    /// Reports why a schema fails values closed, once per datafile.
    func fail(_ failure: Failure)
    /// A number that changes with every datafile the instance accepts, for what is worked out from the
    /// schemas a node references.
    var generation: Int { get }
}

/// Compiles schema nodes, as the datafile holds them, into validators: the port of the JavaScript package's engine.
enum Engine {
    /// References a walk follows inside one another. Only a schema that references itself
    /// without reading deeper into the value gets this far, so the walk fails closed there.
    static let maxReferenceDepth = 128

    /// How deep a value is followed where the schema does not say how far it goes.
    static let maxValueDepth = 1024

    /// After this many references a walk goes on a thread with a large stack, since a frame of a tree's level
    /// takes about 4 KB and a thread Foundation, Dispatch or iOS starts has 512 KB, which 128 levels outgrow.
    static let stackHop = 16

    /// Runs the body on a thread of its own with room for the deepest walk, and waits for it. Only the
    /// pages a walk touches are ever given memory.
    static func onLargeStack(_ body: @escaping () -> Void) {
        final class Work: @unchecked Sendable {
            let body: () -> Void
            init(_ body: @escaping () -> Void) { self.body = body }
        }
        let work = Work(body)
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            work.body()
            done.signal()
        }
        thread.stackSize = 32 << 20
        thread.start()
        done.wait()
    }

    /// Where a reference keeps what mutations of the nodes around it change for this use of the schema.
    static let overrides = "\u{0}overrides"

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
        if let title = at.title { params["title"] = .string(title) }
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

    /// Where a missing field's issue sits: at the field, worded by the messages for that field, with its title.
    static func missingField(_ path: [PathKey], _ mpath: [String], _ scopes: [Messages.Scope], _ field: AnyValue?, _ resolve: Resolver) -> Position {
        var scopes = scopes
        ownScopes(field, base: mpath.count, resolve, into: &scopes)
        return Position(path: path, lookup: Messages.Lookup(mpath: mpath, scopes: scopes, title: title(field, resolve)))
    }

    /// Where a missing key's issue sits, under the object that lacks it.
    static func missingKey(_ key: String, in at: Position, _ field: AnyValue?, _ resolve: Resolver) -> Position {
        let position = Position(under: at, .key(key), mpath: key)
        ownScopes(field, base: position.messageDepth, resolve, into: &position.scopes)
        position.title = title(field, resolve)
        return position
    }

    // MARK: References

    /// The schema a reference leads to, as this use of it has it: after the schema's own mutations come
    /// the changes that mutations of the nodes around the reference make, so the use has the last word,
    /// and every other use stays as it is.
    static func referenceOf(_ node: Node, _ resolve: Resolver) -> Node? {
        guard let name = JSON.string(node["schema"]), var target = resolve.node(name) else { return nil }
        guard case .array(let changes)? = node[overrides] else { return target }
        target["mutations"] = .array((JSON.array(target["mutations"]) ?? []) + changes)
        return target
    }

    /// What sits beside a reference and belongs to the use, so a path to it stays there.
    private static let besideReference: [AnyValue] = [.string("schema"), .string("messages"), .string("annotations"), .string("excluded")]

    /// How much of an operation's path leads to a reference that the rest goes on past, or nil.
    static func pastReference(_ rules: AnyValue?, _ path: [AnyValue]) -> [AnyValue]? {
        var node = rules
        var index = 0
        while index < path.count {
            let part = path[index]
            if let object = JSON.object(node), JSON.string(object["schema"]) != nil, !besideReference.contains(part) {
                return Array(path[..<index])
            }
            let object = JSON.object(node)
            if part == .string("properties") {
                guard case .string(let key)? = index + 1 < path.count ? path[index + 1] : nil else { node = nil; index += 2; continue }
                node = JSON.object(object?["properties"])?[key]
            } else if part == .string("items") || part == .string("additionalProperties") {
                node = object?[part.asString()!]
            } else if part == .string("oneOf") {
                if case .int(let at)? = index + 1 < path.count ? path[index + 1] : nil, let branches = JSON.array(object?["oneOf"]), branches.indices.contains(at) {
                    node = branches[at]
                } else { node = nil }
            } else {
                return nil
            }
            index += part == .string("properties") || part == .string("oneOf") ? 2 : 1
        }
        return nil
    }

    /// A node's annotations, over those of the schema it references, so the reference's own win.
    static func annotations(_ node: AnyValue?, _ resolve: Resolver, seen: Set<String> = []) -> Node? {
        guard let map = JSON.object(node) else { return nil }
        let own = JSON.object(map["annotations"])
        guard let schema = JSON.string(map["schema"]), !seen.contains(schema) else { return own }
        let referenced = annotations(referenceOf(map, resolve).map { .object($0) }, resolve, seen: seen.union([schema]))
        if let referenced, let own { return referenced.merging(own) { _, new in new } }
        return own ?? referenced
    }

    /// A title, which text that is empty or all white space is not.
    private static func ownTitle(_ annotations: Node?) -> String? {
        guard case .string(let title)? = annotations?["title"], !JSON.isBlank(title) else { return nil }
        return title
    }

    /// A node's `title` annotation, through the schema it references.
    static func title(_ node: AnyValue?, _ resolve: Resolver) -> String? {
        ownTitle(annotations(node, resolve))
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
            ownScopes(referenceOf(map, resolve).map { .object($0) }, base: base, resolve, into: &scopes, seen: seen.union([schema]))
        }
    }

    /// What a node says of a value: the node a reference leads to, and for one with variants, its
    /// shared fields with those of the variant the value says it is. Without a value, the shared fields alone.
    static func resolveNode(_ node: AnyValue?, _ resolve: Resolver, _ value: AnyValue? = nil) -> Node? {
        var resolved = followNode(node, resolve)
        // A variant can have variants of its own, though never more than a value can nest.
        var turns = 0
        while let current = resolved, turns < maxReferenceDepth, let variant = Variants.variantFor(current, value, resolve) {
            resolved = variant
            turns += 1
        }
        return resolved
    }

    /// The node a reference leads to, through any chain of references, or nil for a loop.
    static func followNode(_ node: AnyValue?, _ resolve: Resolver) -> Node? {
        target(node, resolve)?.node
    }

    /// The node a reference resolves to and the schema it came to, which names it where nodes have
    /// no identity: a walk that must stop at a schema that comes back to itself keeps these keys
    /// for the nodes on its way. An inline node has none, since it cannot come back.
    static func target(_ node: AnyValue?, _ resolve: Resolver) -> (node: Node, schema: String?)? {
        var seen = Set<String>()
        var current = JSON.object(node)
        var last: String?
        while true {
            guard let map = current else { return nil }
            guard let schema = JSON.string(map["schema"]) else { return (map, last) }
            guard seen.insert(schema).inserted else { return nil }
            last = schema
            current = referenceOf(map, resolve)
        }
    }

    // MARK: oneOf

    /// The kinds of value a branch takes, or nil when the branch alone cannot say.
    private static func branchKinds(_ branch: AnyValue, _ resolve: Resolver) -> Set<String>? {
        guard let resolved = resolveNode(branch, resolve) else { return nil }
        if JSON.array(resolved["oneOf"]) != nil { return nil }
        if let type = JSON.string(resolved["type"]), !type.isEmpty { return [type == "integer" ? "number" : type] }
        if let constant = resolved["const"] { return [JSON.kind(constant)] }
        if let options = JSON.array(resolved["enum"]) { return Set(options.map(JSON.kind)) }
        return nil
    }

    /// The one branch of a `oneOf` that takes a value's kind, or nil when several do, none does, or a
    /// branch cannot say what it takes.
    static func soleBranch(_ node: Node, _ value: AnyValue, _ resolve: Resolver) -> AnyValue? {
        let kind = JSON.kind(value)
        var sole: AnyValue?
        for branch in JSON.array(node["oneOf"]) ?? [] {
            guard let kinds = branchKinds(branch, resolve) else { return nil }
            if !kinds.contains(kind) { continue }
            if sole != nil { return nil }
            sole = branch
        }
        return sole
    }

    /// The branch that takes each kind of value, or nil unless every branch can say what it takes and no kind repeats.
    private static func kindSelection(_ branchNodes: [AnyValue], _ resolve: Resolver) -> [String: Int]? {
        var select: [String: Int] = [:]
        for (index, branch) in branchNodes.enumerated() {
            guard let kinds = branchKinds(branch, resolve) else { return nil }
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

    /// What a `oneOf` works out from the schemas its branches reference, kept until the datafile changes.
    private final class OneOfKnown: @unchecked Sendable {
        struct Facts {
            let generation: Int
            let variants: Variants?
            let select: [String: Int]?
        }

        private let lock = NSLock()
        private var facts: Facts?
        private var settled: [Int: Validator] = [:]

        func facts(_ generation: Int, _ make: () -> (Variants?, [String: Int]?)) -> Facts {
            lock.lock()
            defer { lock.unlock() }
            if let facts, facts.generation == generation { return facts }
            let (variants, select) = make()
            let made = Facts(generation: generation, variants: variants, select: select)
            facts = made
            settled = [:]
            return made
        }

        func validator(_ index: Int, _ make: () -> Validator) -> Validator {
            lock.lock()
            if let found = settled[index] { lock.unlock(); return found }
            lock.unlock()
            let made = make()
            lock.lock()
            settled[index] = made
            lock.unlock()
            return made
        }
    }

    private static func compileOneOf(_ node: Node, _ resolve: Resolver) -> Validator {
        if isConstList(node, resolve) { return compileConstList(node, resolve) }
        let branchNodes = JSON.array(node["oneOf"]) ?? []
        let branches = branchNodes.map { compileNode($0, resolve) }
        let known = OneOfKnown()
        return { value, run, at in
            let facts = known.facts(resolve.generation) { (Variants.of(node, resolve), kindSelection(branchNodes, resolve)) }
            // Objects told apart by a field: the one the value names judges it, with the shared fields.
            if let variants = facts.variants {
                let index = variants.chosen(value)
                let validate = known.validator(index) { compileNode(.object(variants.settle(node, index, resolve)), resolve) }
                validate(value, run, at)
                return
            }
            if let select = facts.select {
                // The value's type selects a branch, whose own issues are the ones reported.
                if let selected = select[JSON.kind(value)] {
                    branches[selected](value, run, at)
                } else {
                    report(run, at, .oneOf, ["matches": .int(0)])
                }
                return
            }
            var matches = 0
            var taken: (branch: AnyValue, read: AnyValue?)?
            for (index, branch) in branches.enumerated() {
                let trial = run.trialRun()
                // Each branch can exclude, trim or leave blank other fields than the next.
                let read = run.reading?.read(branchNodes[index], value, at: at.path)
                branch(read ?? value, trial, at)
                if !trial.failed {
                    matches += 1
                    taken = (branchNodes[index], read)
                }
            }
            if matches != 1 { report(run, at, .oneOf, ["matches": .int(matches)]) }
            else if let reading = run.reading, let taken { reading.took(node, value, at: at.path, branch: taken.branch, read: taken.read) }
        }
    }

    // MARK: Typed rules

    /// A keyword that holds a number, or nil without one.
    private static func numberIn(_ node: Node, _ keyword: String) -> AnyValue? {
        JSON.number(node[keyword]) == nil ? nil : node[keyword]
    }

    /// What a type's rules take from a node, worked out once for the node itself and again for a copy that holds what it read.
    private static func ofRules<T>(_ node: Node, _ take: @escaping (Node) -> T) -> (Node?) -> T {
        let own = take(node)
        return { rules in rules.map(take) ?? own }
    }

    private static func compileString(_ node: Node, _ resolve: Resolver) -> Typed {
        let lengths = ofRules(node) { (numberIn($0, "minLength"), numberIn($0, "maxLength")) }
        let format = JSON.string(node["format"])
        let source = JSON.string(node["pattern"])
        let pattern = source.flatMap(Patterns.compile)
        return { rules in
            let (minLength, maxLength) = lengths(rules)
            return { value, run, at in
                guard case .string(let text) = value else { return }
                if let format, !Formats.matches(format, text) { report(run, at, .format, ["format": .string(format)]) }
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
                        resolve.fail(.pattern(source))
                        report(run, at, .pattern, ["pattern": .string(source)])
                    }
                }
            }
        }
    }

    /// The keywords a number's rules hold, each only when it is a number.
    struct Numbers {
        let minimum: AnyValue?
        let maximum: AnyValue?
        let exclusiveMinimum: AnyValue?
        let exclusiveMaximum: AnyValue?
        let multipleOf: AnyValue?

        init(_ node: Node) {
            minimum = numberIn(node, "minimum")
            maximum = numberIn(node, "maximum")
            exclusiveMinimum = numberIn(node, "exclusiveMinimum")
            exclusiveMaximum = numberIn(node, "exclusiveMaximum")
            multipleOf = numberIn(node, "multipleOf")
        }
    }

    private static func compileNumber(_ node: Node) -> Typed {
        let numbers = ofRules(node) { Numbers($0) }
        return { rules in
            let found = numbers(rules)
            return { value, run, at in
                guard let number = JSON.number(value) else { return }
                if let minimum = found.minimum, number < JSON.number(minimum)! { report(run, at, .minimum, ["minimum": minimum, "value": value]) }
                if let maximum = found.maximum, number > JSON.number(maximum)! { report(run, at, .maximum, ["maximum": maximum, "value": value]) }
                if let bound = found.exclusiveMinimum, number <= JSON.number(bound)! { report(run, at, .exclusiveMinimum, ["exclusiveMinimum": bound, "value": value]) }
                if let bound = found.exclusiveMaximum, number >= JSON.number(bound)! { report(run, at, .exclusiveMaximum, ["exclusiveMaximum": bound, "value": value]) }
                if let multiple = found.multipleOf, number.truncatingRemainder(dividingBy: JSON.number(multiple)!) != 0 {
                    report(run, at, .multipleOf, ["multipleOf": multiple, "value": value])
                }
            }
        }
    }

    /// The index of the first item that repeats an earlier one, or nil, in one pass whatever the length.
    private static func repeatedAt(_ list: [AnyValue]) -> Int? {
        var seen = Set<JSON.Scalars>()
        for (index, item) in list.enumerated() where !seen.insert(JSON.Scalars(JSON.canonicalText(item))).inserted { return index }
        return nil
    }

    private static func compileArray(_ node: Node, _ resolve: Resolver) -> Typed {
        let counts = ofRules(node) { (numberIn($0, "minItems"), numberIn($0, "maxItems")) }
        let items = node["items"].map { compileNode($0, resolve) }
        let unique = node["uniqueItems"] == .bool(true)
        return { rules in
            let (minItems, maxItems) = counts(rules)
            return { value, run, at in
                guard case .array(let list) = value else { return }
                if let minItems, Double(list.count) < JSON.number(minItems)! {
                    report(run, at, .minItems, ["minItems": minItems, "count": .int(list.count)])
                }
                if let maxItems, Double(list.count) > JSON.number(maxItems)! {
                    report(run, at, .maxItems, ["maxItems": maxItems, "count": .int(list.count)])
                }
                if unique, let repeated = repeatedAt(list) { report(run, at, .uniqueItems, ["index": .int(repeated)]) }
                for (index, item) in list.enumerated() {
                    let position = Position(under: at, .index(index), mpath: "[]", around: at.around)
                    if let items { items(item, run, position) }
                    else if case .string = item {} else {
                        // An array without `items` holds strings only.
                        report(run, position, .type, ["type": .string("string"), "received": .string(JSON.kind(item))])
                    }
                }
            }
        }
    }

    /// The keys an object requires for a value, in order, each with the key that asks for it, or nil
    /// for one `required` lists: those, then for each key of `dependentRequired` the value has, the
    /// ones it brings, by name. Each comes once, and a key whose value is absent is not there.
    static func requiredKeys(_ node: Node, _ value: AnyValue?) -> [(key: String, dependentOn: String?)] {
        var keys: [(key: String, dependentOn: String?)] = []
        var seen = Set<String>()
        for case .string(let key) in JSON.array(node["required"]) ?? [] where seen.insert(key).inserted { keys.append((key, nil)) }
        if let dependent = JSON.object(node["dependentRequired"]) {
            let object = JSON.object(value)
            // In name order, so a key two others bring names the same one in every SDK.
            for trigger in JSON.sorted(dependent.keys) {
                guard let brings = JSON.array(dependent[trigger]), object.flatMap({ JSON.entry($0, trigger) }) != nil else { continue }
                for case .string(let key) in brings where seen.insert(key).inserted { keys.append((key, trigger)) }
            }
        }
        return keys
    }

    /// The params of a missing key's issue, naming the key that asks for it when another does.
    static func missingParams(_ key: String, _ dependentOn: String?) -> [String: AnyValue] {
        dependentOn.map { ["key": .string(key), "dependentOn": .string($0)] } ?? ["key": .string(key)]
    }

    /// Whether a node, or anything inside it, can read a field beside another: through a reference, a
    /// keyword that reads or a mutation that can write one. Only then does a field need the object it sits in.
    static func mayRead(_ node: AnyValue?) -> Bool {
        guard let node = JSON.object(node) else { return false }
        if node["schema"] != nil || node["mutations"] != nil || !Keywords.names(node).isEmpty { return true }
        if mayRead(node["items"]) || mayRead(node["additionalProperties"]) { return true }
        if (JSON.object(node["properties"]) ?? [:]).values.contains(where: mayRead) { return true }
        return (JSON.array(node["oneOf"]) ?? []).contains(where: mayRead)
    }

    private static func compileObject(_ node: Node, _ resolve: Resolver) -> Validator {
        let properties = JSON.object(node["properties"])
        // Keyed by scalars, so a key written another way is no field, with no second look at the key found.
        var compiled: [JSON.Scalars: Validator] = [:]
        for (key, property) in properties ?? [:] { compiled[JSON.Scalars(key)] = compileNode(property, resolve) }
        // Without `dependentRequired`, what an object requires is the same for every value.
        let required = JSON.object(node["dependentRequired"]) == nil ? requiredKeys(node, nil) : nil
        let additional = node["additionalProperties"]
        let compiledAdditional = additional.flatMap { JSON.object($0) != nil ? compileNode($0, resolve) : nil }
        // Anything but `true` or a schema, `false` included, takes no key beyond `properties`.
        let closed = additional != nil && additional != .bool(true) && compiledAdditional == nil
        let needsAround = (properties ?? [:]).values.contains(where: mayRead) || mayRead(additional)

        return { value, run, at in
            guard case .object(let object) = value else { return }
            // Each key the object requires must be there, whatever `properties` holds.
            for (key, dependentOn) in required ?? requiredKeys(node, value) where JSON.entry(object, key) == nil {
                let field = properties?[key]
                // What does not apply is never asked for.
                if JSON.object(field)?["excluded"] == .bool(true) { continue }
                report(run, missingKey(key, in: at, field, resolve),
                       .required, missingParams(key, dependentOn))
            }
            // Keys in a stable order, since Swift's dictionaries have none.
            for key in JSON.sorted(object.keys) {
                let child = object[key]!
                if let property = compiled[JSON.Scalars(key)] {
                    property(child, run, Position(under: at, .key(key), mpath: key, around: needsAround ? value : nil))
                } else if additional == .bool(true) {
                    continue
                } else if let compiledAdditional {
                    compiledAdditional(child, run, Position(under: at, .key(key), mpath: "*", around: needsAround ? value : nil))
                } else if properties != nil || closed {
                    // An extra key has no field of its own, so the object that rejects it words its issue, without a title.
                    report(run, Position(under: at, .key(key), mpath: nil),
                           .additionalProperties, ["key": .string(key)])
                } else if !JSON.isPrimitive(child) {
                    // Without `properties` or `additionalProperties`, an object is flat.
                    report(run, Position(under: at, .key(key), mpath: nil),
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
                let level = at.depth
                // A walk only goes deeper into the value, so the same key at the same depth is the same value.
                guard run.depth < maxReferenceDepth, !run.following.contains(where: { $0.key == reference && $0.level == level }) else {
                    resolve.fail(.referenceDepth(schema: run.schema))
                    report(run, at, .refineError, [:])
                    return
                }
                // A schema with no overrides is the one compiled for its entry, kept until the datafile changes it.
                let validate: Validator
                if node[overrides] == nil, let entry = resolve.resolve(reference) { validate = entry.validate }
                else if let target = referenceOf(node, resolve) { validate = compileNode(.object(target), resolve) }
                else {
                    report(run, at, .schemaNotFound, ["schema": .string(reference)])
                    return
                }
                run.depth += 1
                run.following.append((reference, level))
                defer {
                    run.depth -= 1
                    run.following.removeLast()
                }
                if run.depth == stackHop && !run.onLargeStack {
                    run.onLargeStack = true
                    defer { run.onLargeStack = false }
                    onLargeStack { validate(value, run, at) }
                } else {
                    validate(value, run, at)
                }
            }
        }
        if JSON.array(node["oneOf"]) != nil { return compileOneOf(node, resolve) }

        let ofType = compileTyped(node, resolve)
        let own = ofType(nil)
        // A listed date, timestamp or version must still be one, so its typed rules run after the value matches.
        let typed: Validator? = node["format"] != nil ? own : nil

        if let constant = node["const"] {
            return { value, run, at in
                if !JSON.same(value, constant) { report(run, at, .const, ["const": constant]) }
                else { typed?(value, run, at) }
            }
        }

        let listed = { (options: [AnyValue], value: AnyValue, run: Run, at: Position) in
            if options.contains(where: { JSON.same(value, $0) }) {
                typed?(value, run, at)
                return
            }
            var params: [String: AnyValue] = ["options": .array(options)]
            putTitles(&params, options.map { optionEntry(node, $0) })
            report(run, at, .enum, params)
        }

        let names = Keywords.names(node)
        if !names.isEmpty {
            return { value, run, at in
                // An SDK whose evaluations read nothing for a package cannot say what a source holds,
                // while a table written in place, with a key from a field beside it, needs none of it.
                var unread = false
                let read: Reader = run.read ?? { _ in
                    unread = true
                    return nil
                }
                let found = Keywords.resolve(node, names, read, at.around)
                if unread || found.problem != nil {
                    if let problem = found.problem, !unread {
                        resolve.fail(.read(code: problem.code, schema: run.schema, keyword: problem.keyword, read: problem.read))
                    } else {
                        resolve.fail(.keyword(schema: run.schema, keyword: names[0], format: nil))
                    }
                    report(run, at, .refineError, [:])
                    return
                }
                for skipped in found.skipped { resolve.fail(.skipped(schema: run.schema, keyword: skipped.keyword, read: skipped.read)) }
                if let options = JSON.array(found.rules["enum"]) { listed(options, value, run, at) }
                else { ofType(found.rules)(value, run, at) }
            }
        }

        if let options = JSON.array(node["enum"]) {
            return { value, run, at in listed(options, value, run, at) }
        }
        return own
    }

    /// A node's rules by its type: the type itself, then the keywords that type takes.
    private static func compileTyped(_ node: Node, _ resolve: Resolver) -> Typed {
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
        return { rules in
            let string = string?(rules), number = number?(rules), array = array?(rules)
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

    // MARK: Mutations

    /// Stands for a branch of a `oneOf` in a rule's path, since a value says which one it is, and a path does not.
    private static let anyBranch: AnyValue = .int(-1)

    /// The first branch of a node's `oneOf` written in place that passes a test.
    private static func branchWith(_ node: Node, _ test: (Node) -> Bool) -> Node? {
        JSON.array(node["oneOf"])?.compactMap { JSON.object($0) }.first(where: test)
    }

    /// Where the rule an issue reports sits in a node's rules, such as `properties.taxId.pattern`, and
    /// whether the walk reached it, which it does not through a reference.
    private static func rule(of rules: Node, _ path: [PathKey], _ issue: SchemaIssue, _ resolve: Resolver) -> ([AnyValue], Bool) {
        // A missing or an extra key is a rule of the object around it.
        let parent = issue.code == .required || issue.code == .additionalProperties
        let steps = parent ? Array(path.dropLast()) : path
        var at: [AnyValue] = []
        var current: AnyValue = .object(rules)
        for step in steps {
            let node = JSON.object(current) ?? [:]
            let properties = JSON.object(node["properties"])
            if case .key(let key) = step, let property = properties?[key] {
                at += [.string("properties"), .string(key)]
                current = property
            } else if case .index = step, let items = node["items"], JSON.object(items) != nil {
                at.append(.string("items"))
                current = items
            } else if let additional = node["additionalProperties"], JSON.object(additional) != nil {
                at.append(.string("additionalProperties"))
                current = additional
            } else {
                let name = step.description
                guard let branch = branchWith(node, { JSON.object($0["properties"])?[name] != nil }) else {
                    return (at, false)
                }
                at += [.string("oneOf"), anyBranch, .string("properties"), step.value]
                current = JSON.object(branch["properties"])![name]!
            }
        }
        // A reference's rules are the schema's it leads to, where a change to this use names itself.
        if let object = JSON.object(current), JSON.string(object["schema"]) != nil { return (at, false) }
        if issue.code == .required {
            let key = JSON.string(issue.params["key"]) ?? ""
            let trigger = JSON.string(issue.params["dependentOn"])
            let list: [AnyValue] = trigger.map { [.string("dependentRequired"), .string($0)] } ?? [.string("required")]
            let asks = { (node: Node) -> Bool in
                var found: AnyValue? = .object(node)
                for part in list { found = JSON.object(found)?[part.asString()!] }
                return JSON.lists(found, key)
            }
            let node = JSON.object(current) ?? [:]
            // Which variant it is, is always asked for, and a variant can ask for its own fields.
            if Variants.of(node, resolve)?.key == key { at.append(.string("oneOf")) }
            else if !asks(node), branchWith(node, asks) != nil { at += [.string("oneOf"), anyBranch] + list }
            else { at += list }
        } else if issue.code == .additionalProperties, let last = path.last {
            at += [.string("properties"), .string(last.description)]
        } else {
            at.append(.string(issue.code.rawValue))
        }
        return (at, true)
    }

    /// Whether an operation that reaches what an object requires has to do with the key an issue is
    /// about: one that adds a key to the list, or takes one out, is about that key alone, while one that
    /// sets the list is about all of it.
    private static func asksFor(_ operation: Node, _ rule: [AnyValue], _ issue: SchemaIssue) -> Bool {
        guard issue.code == .required else { return true }
        let path = JSON.array(operation["path"]) ?? []
        if let own = JSON.array(operation["own"]) { return JSON.lists(.array(own), JSON.string(issue.params["dependentOn"] ?? issue.params["key"]) ?? "") }
        return path.count < rule.count || operation["op"] == .string("set") || operation["value"] == issue.params["key"]
    }

    /// Whether an operation's path reaches a rule, as a prefix of it or, when the rule was reached, beyond it.
    private static func reaches(_ operation: [AnyValue], _ rule: [AnyValue], whole: Bool) -> Bool {
        for (part, step) in zip(operation, rule) {
            // A selector picks an item by its fields, as any item can.
            if case .object = part { continue }
            if step == anyBranch { continue }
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

    /// The value a path of keys and indexes leads to in a node's rules, or nil.
    private static func valueAt(_ rules: AnyValue?, _ path: [AnyValue]) -> AnyValue? {
        var current = rules
        for part in path {
            switch (current, part) {
            case (.array(let items)?, .int(let index)): current = items.indices.contains(index) ? items[index] : nil
            case (.object(let object)?, .string(let key)): current = object[key]
            default: return nil
            }
        }
        return current
    }

    private static func apply(_ rules: Node, _ operations: [AnyValue]) throws -> Node {
        let data = try JSONEncoder().encode(operations)
        let decoded = try JSONDecoder().decode([VariableMutationOperation].self, from: data)
        return JSON.object(try applyVariableOperations(.object(rules), operations: decoded)) ?? [:]
    }

    /// Applies one mutation's operations, as the SDK does. A change past a reference stays with the
    /// reference instead, since the schema it leads to belongs to every other use too, and can change
    /// on its own.
    private static func applyMutation(_ rules: Node, _ mutation: Node) throws -> Node {
        let operations = JSON.array(mutation["operations"]) ?? []
        let paths = operations.map { JSON.array(JSON.object($0)?["path"]) ?? [] }
        if !paths.contains(where: { pastReference(.object(rules), $0) != nil }) { return try apply(rules, operations) }
        var rules = rules
        for (operation, path) in zip(operations, paths) {
            var applied = operation
            if let owner = pastReference(.object(rules), path) {
                var change = JSON.object(operation) ?? [:]
                change["path"] = .array(Array(path.dropFirst(owner.count)))
                var reference = JSON.object(valueAt(.object(rules), owner)) ?? [:]
                let before = JSON.array(reference[overrides]) ?? []
                reference[overrides] = .array(before + [.object([
                    "key": mutation["key"] ?? .null, "conditions": .string("*"), "operations": .array([.object(change)]),
                ])])
                if owner.isEmpty {
                    rules = reference
                    continue
                }
                applied = .object(["op": .string("set"), "path": .array(owner), "value": .object(reference)])
            }
            rules = try apply(rules, [applied])
        }
        return rules
    }

    /// A node's rules with the mutations an id names applied in order, without `mutations`.
    static func mutatedRules(_ node: Node, id: String) throws -> Node {
        let mutations = JSON.array(node["mutations"]) ?? []
        var rules = node
        rules["mutations"] = nil
        for index in matchedOf(id) { rules = try applyMutation(rules, JSON.object(mutations[index]) ?? [:]) }
        return rules
    }

    private final class Compiled: @unchecked Sendable {
        let lock = NSLock()
        var byId: [String: (validate: Validator, rules: Node, matched: [Int])?] = [:]
    }

    /// A node whose rules change under conditions: each value is validated against the node with every
    /// mutation whose conditions match applied, in order. Each combination of matches compiles once and is
    /// kept for the node. An issue whose rule a matching mutation set or changed names the last such mutation.
    private static func compileMutations(_ node: Node, _ resolve: Resolver) -> Validator {
        let mutations = (JSON.array(node["mutations"]) ?? []).map { JSON.object($0) ?? [:] }
        let compiled = Compiled()
        return { value, run, at in
            let id = matchingMutations(node, value, run.match)
            compiled.lock.lock()
            var variant = compiled.byId[id]
            compiled.lock.unlock()
            if variant == nil {
                do {
                    let rules = try mutatedRules(node, id: id)
                    variant = (compileNode(.object(rules), resolve), rules, matchedOf(id))
                } catch {
                    // Operations the interpreter refuses fail closed: no value can be shown to meet rules nobody can read.
                    resolve.fail(.mutation(schema: run.schema, error: error))
                    variant = .some(nil)
                }
                compiled.lock.lock()
                compiled.byId[id] = variant
                compiled.lock.unlock()
            }
            guard case .some(.some(let (validate, rules, matched))) = variant else {
                report(run, at, .refineError, [:])
                return
            }
            let start = run.issues.count
            validate(value, run, at)
            // Without a matching mutation, no issue names one.
            guard !matched.isEmpty else { return }
            for position in start..<run.issues.count {
                let issue = run.issues[position]
                // A mutation inside the node applies last, so its claim stands.
                if issue.mutation != nil { continue }
                let (rule, whole) = rule(of: rules, Array(issue.path.dropFirst(at.depth)), issue, resolve)
                // An issue entry's issue sits at its own path, so the mutation is one that changed `issues`.
                let sets: ([AnyValue]) -> Bool = issue.code == .refine ? { $0.contains(.string("issues")) } : { reaches($0, rule, whole: whole) }
                for index in matched.reversed() {
                    let mutation = mutations[index]
                    let changes = (JSON.array(mutation["operations"]) ?? []).contains { operation in
                        guard let operation = JSON.object(operation), let path = JSON.array(operation["path"]) else { return false }
                        return sets(path) && asksFor(operation, rule, issue)
                    }
                    if changes, let key = JSON.string(mutation["key"]) {
                        run.issues[position] = issue.with(mutation: key)
                        break
                    }
                }
            }
        }
    }

    // MARK: Conditions

    /// Conditions as a tree, since datafiles can carry them as JSON text, as features' are. As the SDK
    /// reads it, white space may come first. Nil for text that is neither a key nor JSON.
    static func conditionTree(_ conditions: AnyValue?) -> AnyValue? {
        guard case .string(let text)? = conditions else { return conditions }
        guard let first = text.unicodeScalars.first(where: { !JSON.isSpace($0) }), first == "{" || first == "[" || first == "\"" else { return conditions }
        return try? JSONDecoder().decode(AnyValue.self, from: Data(text.utf8))
    }

    /// Whether conditions read anything but the value validated: a segment, an attribute, a variable or a feature.
    static func readsOutside(_ conditions: AnyValue?, depth: Int = 0) -> Bool {
        guard depth < maxValueDepth else { return false }
        let tree = conditionTree(conditions)
        if let items = JSON.array(tree) { return items.contains { readsOutside($0, depth: depth + 1) } }
        guard let object = JSON.object(tree) else {
            if case .string(let text)? = tree { return text != "*" }
            return false
        }
        let groups = ["and", "or", "not"].filter { object[$0] != nil }
        if !groups.isEmpty { return groups.contains { readsOutside(object[$0], depth: depth + 1) } }
        return object["input"] == nil || (JSON.object(object["valueFrom"]).map { $0["input"] == nil } ?? false)
    }

    /// An entry's `params` for its message: each literal as written, and each read answered, an
    /// `{ input }` from the value at the entry's node. One with no value is left out, so the message fills it with nothing.
    private static func entryParams(_ params: Node, _ value: AnyValue, _ read: Reader?) -> [String: AnyValue] {
        var resolved: [String: AnyValue] = [:]
        for (name, param) in params where name != "refine" && name != "title" {
            let found = JSON.object(param).map { Keywords.source($0, read ?? { _ in nil }, value) } ?? param
            if let found { resolved[name] = found }
        }
        return resolved
    }

    /// Whether `inner`, a path relative to an object, is `outer` or a path inside it.
    private static func atOrInside(_ inner: ArraySlice<PathKey>, _ outer: [String]) -> Bool {
        inner.count >= outer.count && zip(inner, outer).allSatisfy { $0.description == $1 }
    }

    /// An object's `issues`: after its own rules, each entry whose conditions match reports its issue at
    /// its path, with that field's title and the messages around it. An entry waits while an issue of
    /// shape sits at or inside its path, or anywhere in the object for an entry without one, as a check
    /// in code does, or at or inside a field its conditions read.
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
            let found = run.shapes[before...].map { $0.dropFirst(min(at.depth, $0.count)) }
            let input = inputReader(value)
            for (index, entry) in entries.enumerated() {
                if found.contains(where: { path in waits[index].contains { atOrInside(path, $0) } }) { continue }
                guard run.match(entry["conditions"] ?? .null, input) else { continue }
                // The entry's own path, read once with the fields it waits for.
                let parts = waits[index][0]
                if let reading = run.reading, reading.excludes(.object(node), parts, value) { continue }
                var scopes = at.scopes
                var field: AnyValue? = .object(node)
                var held: AnyValue? = value
                for (depth, part) in parts.enumerated() {
                    field = JSON.object(resolveNode(field, resolve, held)?["properties"])?[part]
                    held = JSON.object(held)?[part]
                    ownScopes(field, base: at.messageDepth + depth + 1, resolve, into: &scopes)
                }
                let lookup = Messages.Lookup(
                    mpath: at.mpath + parts,
                    scopes: scopes,
                    title: parts.isEmpty ? at.title : title(field, resolve),
                    own: JSON.string(entry["message"])
                )
                // The entry's own params, read only now that it reports, never over `refine` or `title`.
                var params = JSON.object(entry["params"]).map { entryParams($0, value, run.read) } ?? [:]
                params["refine"] = entry["key"] ?? .null
                report(run, Position(path: at.path + parts.map { .key($0) }, lookup: lookup), .refine, params)
            }
        }
    }

    // MARK: Unknown keywords

    /// The keys a delivered node may hold in this release: the keywords this package reads, and what
    /// sits beside them. Datafiles carry no authoring keys, so any other key is a keyword from a newer release.
    private static let knownKeys: Set<String> = [
        "type", "schema", "oneOf", "format", "enum", "const", "minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum",
        "multipleOf", "minLength", "maxLength", "pattern", "items", "minItems", "maxItems", "uniqueItems", "properties",
        "required", "dependentRequired", "additionalProperties", "excluded", "blank", "trim", "messages", "annotations",
        "mutations", "issues", "hash", overrides,
    ]

    /// The keywords that hold a list, so anything else in one is from a newer release, such as a read.
    private static let listKeywords = ["required", "oneOf", "mutations", "issues"]

    /// The values each keyword that says how a field is read can hold.
    private static let readingKeywords: [String: [AnyValue]] = [
        "excluded": [.bool(true), .bool(false)], "trim": [.bool(true), .bool(false)], "blank": [.string("absent"), .string("value")],
    ]

    /// A keyword that holds a list, `dependentRequired`, whose fields each do, or one that says how a
    /// field is read, when it holds anything else.
    private static func unknownShape(_ node: Node) -> String? {
        for keyword in listKeywords where node[keyword] != nil && JSON.array(node[keyword]) == nil { return keyword }
        for keyword in readingKeywords.keys.sorted() {
            if let value = node[keyword], !readingKeywords[keyword]!.contains(where: { JSON.same($0, value) }) { return keyword }
        }
        guard let dependent = node["dependentRequired"] else { return nil }
        guard let fields = JSON.object(dependent) else { return "dependentRequired" }
        if let other = JSON.sorted(fields.keys).first(where: { JSON.array(fields[$0]) == nil }) { return "dependentRequired.\(other)" }
        return nil
    }

    /// What a node holds that this release cannot read, a key or a `format`, or nil. Keys under
    /// `annotations` and `messages` are not keywords, so a newer annotation never fails a schema.
    private static func unsupportedKeyword(_ node: Node) -> (keyword: String, format: String?)? {
        if let key = JSON.sorted(node.keys).first(where: { !knownKeys.contains($0) }) { return (key, nil) }
        if let read = unknownShape(node) ?? Keywords.unsupported(node) { return (read, nil) }
        if let format = node["format"], !Formats.names.contains(JSON.string(format) ?? "") {
            return ("format", JSON.string(format) ?? JSON.stringify(format))
        }
        return nil
    }

    /// Compiles a schema node into a validator, with its messages and title in scope.
    static func compileNode(_ value: AnyValue, _ resolve: Resolver) -> Validator {
        guard case .object(let node) = value else { return { _, _, _ in } }
        // A keyword from a newer release fails the node closed, rather than letting through what its rule would refuse.
        if let unsupported = unsupportedKeyword(node) {
            return { _, run, at in
                resolve.fail(.keyword(schema: run.schema, keyword: unsupported.keyword, format: unsupported.format))
                report(run, at, .refineError, [:])
            }
        }
        if hasMutations(node) { return compileMutations(node, resolve) }
        let own = compileRules(node, resolve)
        let rules = (JSON.array(node["issues"]) ?? []).isEmpty ? own : compileIssues(node, own, resolve)
        let messages = JSON.object(node["messages"])
        let title = ownTitle(JSON.object(node["annotations"]))
        if messages == nil && title == nil { return rules }
        return { input, run, at in
            var scopes = at.scopes
            if let messages { scopes.append(Messages.Scope(messages: messages, base: at.messageDepth)) }
            // A reference's own title wins over the title of the schema it references.
            rules(input, run, Position(at, scopes: scopes, title: at.title ?? title))
        }
    }
}
