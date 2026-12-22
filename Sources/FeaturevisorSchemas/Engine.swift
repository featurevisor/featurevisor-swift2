import Featurevisor
import Foundation

/// Set once a condition fails a schema's evaluation, which then answers `.error`, so the walk words
/// no more issues: the caller never gets them, and nothing of the application's runs on them.
final class Halt {
    var conditionFailed = false
}

/// What the branches of a `oneOf` tried in one validation said of the objects and lists they judged, so a
/// schema whose branches lead back to it judges each value once by each branch, not twice as often per level.
final class Trials {
    /// One compiled branch.
    final class Branch: Sendable {}

    struct Key: Hashable {
        let branch: ObjectIdentifier
        /// One place in one validation holds one value, unless it is read, which each entry checks.
        let path: [PathKey]
        let depth: Int
        let following: [String]
        /// Whether the branch is given the object around the value, which the place fixes too.
        let surrounded: Bool
    }

    struct Entry {
        let value: AnyValue
        let around: AnyValue?
        let failed: Bool
    }

    var known: [Key: [Entry]] = [:]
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
    /// Which mutations matched which value at which node, shared by reading the value and judging it.
    let matches: MatchMemo
    /// The first construct in conditions the SDK does not know, which fails a node closed.
    var unsupported: (@Sendable (AnyValue) -> String?)?
    /// Shared by a validation's run and the runs its branches are tried in, and made when the first is.
    var trials: Trials?
    /// Reports only the issue entries of the objects above this depth, for a field of a view, which judges
    /// the entries around it on the whole input and its own below it.
    var entriesAbove: Int?
    /// Takes where the issue entries report, instead of wording any issue.
    var collected: Paths.Tree?

    init(schema: String, sources: Messages.Sources, translate: (@Sendable (SchemaIssue, MessageInfo) -> String?)?,
         match: @escaping Matcher, read: Reader? = nil, trial: Bool = false, halt: Halt? = nil, reading: Reading? = nil,
         matches: MatchMemo = MatchMemo()) {
        self.matches = matches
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
        let run = Run(schema: schema, sources: sources, translate: translate, match: match, read: read, trial: true, halt: halt, reading: reading, matches: matches)
        run.depth = depth
        run.following = following
        run.onLargeStack = onLargeStack
        run.unsupported = unsupported
        run.trials = trials
        return run
    }

    /// A run for the entries of the objects around a field, judged on the input the field sits in.
    func entriesRun() -> Run {
        let run = Run(schema: schema, sources: sources, translate: translate, match: match, read: read, halt: halt, reading: reading, matches: matches)
        run.unsupported = unsupported
        return run
    }

    func untranslated() -> Run {
        let run = Run(schema: schema, sources: sources, translate: nil, match: match, read: read, halt: halt, reading: reading, matches: matches)
        run.unsupported = unsupported
        return run
    }
}

/// What one validation asked the SDK about mutations: for a node and a value, which matched. Reading a
/// value and judging it ask about the same node and value, so the second asks nothing. A few entries are
/// kept, and the oldest dropped. Nodes and values have no identity, so one is the same when it is the
/// same storage, which is also the same content.
final class MatchMemo {
    private struct Entry {
        let node: Node
        let value: AnyValue
        let id: String
    }

    private var entries: [Entry] = []
    private static let capacity = 32

    func lookup(_ node: Node, _ value: AnyValue) -> String? {
        for entry in entries where JSON.sameStorage(entry.node, node) && JSON.sameStorage(entry.value, value) { return entry.id }
        return nil
    }

    func keep(_ node: Node, _ value: AnyValue, _ id: String) {
        if entries.count >= Self.capacity { entries.removeFirst() }
        entries.append(Entry(node: node, value: value, id: id))
    }
}

/// Answers a schema's conditions in its package evaluation, with `input` leaves reading the value at the node.
typealias Matcher = (_ conditions: AnyValue, _ input: @escaping ConditionReader) -> Bool

/// Where validation is in a value: its path, its message path and the schema messages around it. A
/// value that passes reports nothing, so a position keeps its parent and its own step, and builds the
/// paths only when an issue asks for them. One belongs to one validation, a thread at a time.
final class Position {
    /// Not kept: a position is used while the one above it is, and the one above keeps its own spare below.
    private unowned(unsafe) let parent: Position?
    /// The position a walk below this one moves from field to field, kept so the next walk through here makes none.
    private var spare: Position?
    private var step: PathKey?
    /// The step in the message path, or nil for one that adds none.
    private var messageStep: String?
    private var builtPath: [PathKey]?
    private var builtMessagePath: [String]?
    /// How many steps the path and the message path have.
    let depth: Int
    private(set) var messageDepth: Int
    var scopes: [Messages.Scope]
    /// The field's `title` annotation, which every issue about the field carries in its params.
    var title: String?
    /// For a list's item without a title of its own, the list's, which its issues carry instead.
    var listTitle: String?
    /// For a position made from a lookup at a value of an open object, its key, which no step says.
    var openKey: String?

    /// For a value of an open object, its key, which every issue about the value carries in its params.
    var valueKey: String? {
        if let openKey { return openKey }
        if messageStep == "*", case .key(let key)? = step { return key }
        return nil
    }
    /// An issue entry's `message`, the field's own, which the schema's scopes can replace.
    var own: String?
    /// The object the field sits in, whose fields a lookup's key can read.
    private(set) var around: AnyValue?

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

    /// The position of a walk below this one, at its first field or item. The walk moves it from one to the next.
    func child(_ step: PathKey, mpath: String?, around: AnyValue?) -> Position {
        guard let spare else {
            let made = Position(under: self, step, mpath: mpath, around: around)
            spare = made
            return made
        }
        // This position may have other messages around it than at the last walk.
        spare.scopes = scopes
        spare.title = nil
        spare.listTitle = nil
        spare.openKey = nil
        spare.own = nil
        spare.move(step, mpath: mpath, around: around)
        return spare
    }

    /// Moves a position made under a parent to the next field or item under it, as a walk does, so a
    /// walk makes one position for all its fields. Nothing keeps a position after the walk below it
    /// returns: an issue takes its path and words as it is reported.
    func move(_ step: PathKey, mpath: String?, around: AnyValue?) {
        self.step = step
        messageStep = mpath
        builtPath = nil
        builtMessagePath = nil
        messageDepth = parent!.messageDepth + (mpath == nil ? 0 : 1)
        // The messages and title are as the position was made, since a node that sets them puts them back.
        self.around = around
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
    case keyword(schema: String, keyword: String, format: String?, construct: String? = nil)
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
    /// A number that changes when any schema does, for what is worked out from the schemas a node references.
    var generation: Int { get }
    /// What is kept of a node's variants.
    func variants(_ node: Node) -> Variants.Kept
    /// The node a reference with `overrides` leads to, made once by `make`.
    func use(_ reference: Node, _ make: () -> Node?) -> Node?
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

    /// Whether this thread has room for the deepest walk as it is, as a process's first thread has.
    static var hasRoom: Bool {
        #if canImport(Darwin)
            return pthread_get_stacksize_np(pthread_self()) >= 4 << 20
        #else
            return false
        #endif
    }

    /// Whether a walk of a value can go past `stackHop` references on a small thread, so the whole of it
    /// takes one large thread, rather than every object at that depth starting one of its own.
    static func needsLargeStack(_ value: AnyValue?) -> Bool {
        guard let value, nests(value, deeperThan: stackHop) else { return false }
        return !hasRoom
    }

    private static func nests(_ value: AnyValue, deeperThan levels: Int) -> Bool {
        switch value {
        case .array(let items): return levels == 0 || items.contains { nests($0, deeperThan: levels - 1) }
        case .object(let object): return levels == 0 || object.values.contains { nests($0, deeperThan: levels - 1) }
        default: return false
        }
    }

    /// Whether anything in a node names another schema.
    static func refers(_ value: AnyValue, depth: Int = 0) -> Bool {
        guard depth < maxValueDepth else { return true }
        switch value {
        case .array(let items): return items.contains { refers($0, depth: depth + 1) }
        case .object(let object):
            if case .string? = object["schema"] { return true }
            return object.values.contains { refers($0, depth: depth + 1) }
        default: return false
        }
    }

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

    /// Marks the node of an open object's values where it allows any, which no rule judges.
    static let anyValueKey = "\u{0}any"
    static let anyValue: AnyValue = .object([anyValueKey: .bool(true)])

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
        if let collected = run.collected {
            if code == .refine { collected.add(at.path) }
            return
        }
        var params = params
        // The field's title, so a message can say `{title} is required`.
        if let title = at.title ?? at.listTitle { params["title"] = .string(title) }
        // An open object's value's key, so a message can name which, never over a key of the issue's own.
        if let key = at.valueKey, params["key"] == nil { params["key"] = .string(key) }
        let message = Messages.choose(code, params, at.path, at.lookup, run.sources, own: own)
        run.issues.append(SchemaIssue(message: message, path: at.path, code: code, params: params, schema: run.schema, mutation: nil))
    }

    /// Hands each issue from an index on to the instance's `message`, the last step of its wording,
    /// once mutations have named theirs, so a translate sees `mutation` too.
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
        guard let name = JSON.string(node["schema"]) else { return nil }
        guard case .array(let changes)? = node[overrides] else { return resolve.node(name) }
        return resolve.use(node) {
            guard var target = resolve.node(name) else { return nil }
            target["mutations"] = .array((JSON.array(target["mutations"]) ?? []) + changes)
            return target
        }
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

    /// What a `oneOf` works out from the schemas its branches reference, kept until any schema changes.
    private final class OneOfKnown: @unchecked Sendable {
        struct Facts {
            let generation: Int
            /// The node's variants as the store keeps them, which `settled` validators are compiled from.
            let variants: Variants.Kept?
            let select: [String: Int]?
        }

        private let lock = NSLock()
        private var facts: Facts?
        private var settled: [Int: Validator] = [:]

        func facts(_ generation: Int, _ make: () -> (Variants.Kept?, [String: Int]?)) -> Facts {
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
        // A nullable branch leads to what it wraps, which can be a reference too.
        let inPlace = (JSON.array(node["oneOf"]) ?? []).allSatisfy { JSON.object($0)?["schema"] == nil && JSON.object($0)?["oneOf"] == nil }
        if inPlace { return isConstList(node, resolve) ? compileConstList(node, resolve) : compileBranches(node, resolve) }
        // Whether branches that lead to other schemas are all constants is what those schemas say now.
        let constants = compileConstList(node, resolve)
        let branches = compileBranches(node, resolve)
        return { value, run, at in (isConstList(node, resolve) ? constants : branches)(value, run, at) }
    }

    private static func compileBranches(_ node: Node, _ resolve: Resolver) -> Validator {
        let branchNodes = JSON.array(node["oneOf"]) ?? []
        let branches = branchNodes.map { compileNode($0, resolve) }
        let tried = branchNodes.map { _ in Trials.Branch() }
        let known = OneOfKnown()
        return { value, run, at in
            let facts = known.facts(resolve.generation) {
                let kept = resolve.variants(node)
                return (kept.found == nil ? nil : kept, kindSelection(branchNodes, resolve))
            }
            // Objects told apart by a field: the one the value names judges it, with the shared fields.
            if let kept = facts.variants, let variants = kept.found {
                let index = variants.chosen(value)
                let validate = known.validator(index) { compileNode(.object(kept.settled(index, resolve)), resolve) }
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
                // Each branch can exclude, trim or leave blank other fields than the next.
                let read = run.reading?.read(branchNodes[index], value, at: at.path)
                if !failsIn(tried[index], branch, read ?? value, run, at) {
                    matches += 1
                    taken = (branchNodes[index], read)
                }
            }
            if matches != 1 { report(run, at, .oneOf, ["matches": .int(matches)]) }
            else if let reading = run.reading, let taken { reading.took(node, value, at: at.path, branch: taken.branch, read: taken.read) }
        }
    }

    /// Whether a branch refuses a value. Outside a branch being tried a walk comes to each value once, so
    /// only inside one is what it said of an object or a list remembered.
    private static func failsIn(_ branch: Trials.Branch, _ validate: Validator, _ value: AnyValue, _ run: Run, _ at: Position) -> Bool {
        var key: Trials.Key?
        if run.trial, !JSON.isPrimitive(value) {
            let made = Trials.Key(branch: ObjectIdentifier(branch), path: at.path, depth: run.depth,
                                  following: run.following.filter { $0.level == at.depth }.map(\.key), surrounded: at.around != nil)
            for entry in run.trials?.known[made] ?? [] {
                // A value read by the branches around it can differ from one of them to the next, as can what is beside it.
                if run.reading == nil || (JSON.same(entry.value, value) && JSON.same(entry.around, at.around)) { return entry.failed }
            }
            key = made
        }
        if run.trials == nil { run.trials = Trials() }
        let trial = run.trialRun()
        validate(value, trial, at)
        if let key { run.trials?.known[key, default: []].append(Trials.Entry(value: value, around: at.around, failed: trial.failed)) }
        return trial.failed
    }

    // MARK: Typed rules

    /// A keyword that holds a number, or nil without one.
    private static func numberIn(_ node: Node, _ keyword: String) -> AnyValue? {
        JSON.number(node[keyword]) == nil ? nil : node[keyword]
    }

    /// Rules after the kind has been checked: a string's, or nil for a node with none.
    typealias StringRules = (_ text: String, _ run: Run, _ at: Position) -> Void

    private static func compileString(_ node: Node, _ resolve: Resolver) -> (Node?) -> StringRules? {
        let format = JSON.string(node["format"])
        let source = JSON.string(node["pattern"])
        let pattern = source.flatMap(Patterns.compile)
        let make = { (rules: Node) -> StringRules? in
            let minLength = numberIn(rules, "minLength"), maxLength = numberIn(rules, "maxLength")
            if format == nil, source == nil, minLength == nil, maxLength == nil { return nil }
            let least = minLength.flatMap { JSON.number($0) }, most = maxLength.flatMap { JSON.number($0) }
            return { text, run, at in
                if let format, !Formats.matches(format, text) { report(run, at, .format, ["format": .string(format)]) }
                if least != nil || most != nil {
                    // The count in code points lies between a quarter of the bytes and all of them, so it is taken only when that does not settle the bounds.
                    let bytes = text.utf8.count
                    let settled = (least.map { $0 <= Double((bytes + 3) / 4) } ?? true) && (most.map { $0 >= Double(bytes) } ?? true)
                    if !settled {
                        let length = JSON.codePointLength(text)
                        if let minLength, let least, Double(length) < least {
                            report(run, at, .minLength, ["minLength": minLength, "length": .int(length)])
                        }
                        if let maxLength, let most, Double(length) > most {
                            report(run, at, .maxLength, ["maxLength": maxLength, "length": .int(length)])
                        }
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
        let own = make(node)
        return { rules in rules.map(make) ?? own }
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

    /// A number's rules after the kind has been checked, or nil for a node with none.
    typealias NumberRules = (_ number: Double, _ value: AnyValue, _ run: Run, _ at: Position) -> Void

    private static func compileNumber(_ node: Node) -> (Node?) -> NumberRules? {
        let make = { (rules: Node) -> NumberRules? in
            let found = Numbers(rules)
            if found.minimum == nil, found.maximum == nil, found.exclusiveMinimum == nil, found.exclusiveMaximum == nil, found.multipleOf == nil { return nil }
            let minimum = found.minimum.flatMap { JSON.number($0) }, maximum = found.maximum.flatMap { JSON.number($0) }
            let above = found.exclusiveMinimum.flatMap { JSON.number($0) }, below = found.exclusiveMaximum.flatMap { JSON.number($0) }
            let step = found.multipleOf.flatMap { JSON.number($0) }
            return { number, value, run, at in
                if let minimum, number < minimum { report(run, at, .minimum, ["minimum": found.minimum!, "value": value]) }
                if let maximum, number > maximum { report(run, at, .maximum, ["maximum": found.maximum!, "value": value]) }
                if let above, number <= above { report(run, at, .exclusiveMinimum, ["exclusiveMinimum": found.exclusiveMinimum!, "value": value]) }
                if let below, number >= below { report(run, at, .exclusiveMaximum, ["exclusiveMaximum": found.exclusiveMaximum!, "value": value]) }
                if let step, number.truncatingRemainder(dividingBy: step) != 0 {
                    report(run, at, .multipleOf, ["multipleOf": found.multipleOf!, "value": value])
                }
            }
        }
        let own = make(node)
        return { rules in rules.map(make) ?? own }
    }

    /// The index of the first item that repeats an earlier one, or nil, in one pass whatever the length.
    private static func repeatedAt(_ list: [AnyValue]) -> Int? {
        var seen = Set<JSON.Scalars>()
        for (index, item) in list.enumerated() where !seen.insert(JSON.Scalars(JSON.canonicalText(item))).inserted { return index }
        return nil
    }

    /// A list's rules after the kind has been checked.
    typealias ArrayRules = (_ list: [AnyValue], _ run: Run, _ at: Position) -> Void

    private static func compileArray(_ node: Node, _ resolve: Resolver) -> (Node?) -> ArrayRules {
        let items = node["items"].map { compileNode($0, resolve) }
        let unique = node["uniqueItems"] == .bool(true)
        let make = { (rules: Node) -> ArrayRules in
            let minItems = numberIn(rules, "minItems"), maxItems = numberIn(rules, "maxItems")
            let least = minItems.flatMap { JSON.number($0) }, most = maxItems.flatMap { JSON.number($0) }
            return { list, run, at in
                if let minItems, let least, Double(list.count) < least {
                    report(run, at, .minItems, ["minItems": minItems, "count": .int(list.count)])
                }
                if let maxItems, let most, Double(list.count) > most {
                    report(run, at, .maxItems, ["maxItems": maxItems, "count": .int(list.count)])
                }
                if unique, let repeated = repeatedAt(list) { report(run, at, .uniqueItems, ["index": .int(repeated)]) }
                // One position for every item, moved from one to the next.
                var position: Position?
                for (index, item) in list.enumerated() {
                    if let moving = position { moving.move(.index(index), mpath: "[]", around: at.around) }
                    else {
                        position = at.child(.index(index), mpath: "[]", around: at.around)
                        // An item without a title of its own is about the list, so it takes the list's.
                        position!.listTitle = at.title ?? at.listTitle
                    }
                    let here = position!
                    if let items { items(item, run, here) }
                    else if case .string = item {} else {
                        // An array without `items` holds strings only.
                        report(run, here, .type, ["type": .string("string"), "received": .string(JSON.kind(item))])
                    }
                }
            }
        }
        let own = make(node)
        return { rules in rules.map(make) ?? own }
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
        // The fields in scalar order, which is the order they are walked in: a key written another way is no field.
        let fields: [(key: String, ascii: Bool, size: Int, validate: Validator)] = JSON.sorted((properties ?? [:]).keys).map {
            ($0, $0.utf8.allSatisfy { $0 < 0x80 }, $0.utf8.count, compileNode(properties![$0]!, resolve))
        }
        var known = Set<JSON.Scalars>()
        for field in fields { known.insert(JSON.Scalars(field.key)) }
        // Without `dependentRequired`, what an object requires is the same for every value, less the fields that do not apply.
        let required = JSON.object(node["dependentRequired"]) == nil
            ? requiredKeys(node, nil).filter { JSON.object(properties?[$0.key])?["excluded"] != .bool(true) }
            : nil
        let additional = node["additionalProperties"]
        let compiledAdditional = additional.flatMap { JSON.object($0) != nil ? compileNode($0, resolve) : nil }
        // Anything but `true` or a schema, `false` included, takes no key beyond `properties`.
        let closed = additional != nil && additional != .bool(true) && compiledAdditional == nil
        let needsAround = (properties ?? [:]).values.contains(where: mayRead) || mayRead(additional)

        return { value, run, at in
            guard case .object(let object) = value else { return }
            // Each key the object requires must be there, whatever `properties` holds.
            if let required {
                for (key, dependentOn) in required where JSON.entry(object, key) == nil {
                    report(run, missingKey(key, in: at, properties?[key], resolve), .required, missingParams(key, dependentOn))
                }
            } else {
                for (key, dependentOn) in requiredKeys(node, value) where JSON.entry(object, key) == nil {
                    // What does not apply is never asked for.
                    if JSON.object(properties?[key])?["excluded"] == .bool(true) { continue }
                    report(run, missingKey(key, in: at, properties?[key], resolve), .required, missingParams(key, dependentOn))
                }
            }
            // The fields in a stable order, since Swift's dictionaries have none, with one position moved from one to the next.
            var position: Position?
            var matched = 0
            for field in fields {
                // An ASCII name is the same as another text only when their bytes are, which their count settles.
                guard let found = object.index(forKey: field.key) else { continue }
                let (stored, child) = object[found]
                guard field.ascii ? stored.utf8.count == field.size : stored.utf8.elementsEqual(field.key.utf8) else { continue }
                matched += 1
                if let moving = position { moving.move(.key(field.key), mpath: field.key, around: needsAround ? value : nil) }
                else { position = at.child(.key(field.key), mpath: field.key, around: needsAround ? value : nil) }
                field.validate(child, run, position!)
            }
            // Nothing else to judge when every key is a field's, or extra keys are allowed as they are.
            if matched == object.count || additional == .bool(true) { return }
            for key in JSON.sorted(object.keys) where !known.contains(JSON.Scalars(key)) {
                let child = object[key]!
                if let compiledAdditional {
                    let extra = Position(under: at, .key(key), mpath: "*", around: needsAround ? value : nil)
                    compiledAdditional(child, run, extra)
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

    private final class ChangedUse: @unchecked Sendable {
        private let lock = NSLock()
        private var made: (generation: Int, validate: Validator)?

        func validator(_ generation: Int, _ make: () -> Validator) -> Validator {
            if let found = lock.locked({ made }), found.generation == generation { return found.validate }
            let validate = make()
            lock.locked { made = (generation, validate) }
            return validate
        }
    }

    private static func compileRules(_ node: Node, _ resolve: Resolver) -> Validator {
        if let reference = JSON.string(node["schema"]) {
            // What a use of a schema changes is compiled once until a schema changes, so its branches are the same ones each time.
            let changed = ChangedUse()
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
                else if let target = referenceOf(node, resolve) { validate = changed.validator(resolve.generation) { compileNode(.object(target), resolve) } }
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
                if run.depth == stackHop && !run.onLargeStack && !hasRoom {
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

        let listed = { (options: [AnyValue], found: Set<Plain>?, value: AnyValue, run: Run, at: Position) in
            // A value of plain kinds is looked up in a set, and only one not found is compared deeply, to word the issue.
            if let found, let plain = Plain(value), found.contains(plain) {
                typed?(value, run, at)
                return
            }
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
                if let options = JSON.array(found.rules["enum"]) { listed(options, nil, value, run, at) }
                else { ofType(found.rules)(value, run, at) }
            }
        }

        if let options = JSON.array(node["enum"]) {
            let set = Plain.set(options)
            return { value, run, at in listed(options, set, value, run, at) }
        }
        return own
    }

    /// A value of a plain kind as a set holds it: text by its scalars, a number by its double, a boolean or null.
    enum Plain: Hashable {
        case text(JSON.Scalars)
        case number(Double)
        case bool(Bool)
        case null

        init?(_ value: AnyValue) {
            switch value {
            case .string(let text): self = .text(JSON.Scalars(text))
            case .int(let int): self = .number(Double(int))
            case .double(let double): self = .number(double)
            case .bool(let bool): self = .bool(bool)
            case .null: self = .null
            default: return nil
            }
        }

        /// The set of a list of choices, or nil when one of them is a list or an object.
        static func set(_ options: [AnyValue]) -> Set<Plain>? {
            var set = Set<Plain>()
            for option in options {
                guard let plain = Plain(option) else { return nil }
                set.insert(plain)
            }
            return set
        }
    }

    /// A node's rules by its type: the type itself, then the keywords that type takes.
    private static func compileTyped(_ node: Node, _ resolve: Resolver) -> Typed {
        let rawType = node["type"]
        let type = JSON.string(rawType)
        let known = type.map { ["string", "integer", "number", "boolean", "array", "object"].contains($0) } ?? false
        // A type this package does not know, such as `null`, fails every value.
        if rawType != nil && !known, let rawType {
            return { _ in { value, run, at in report(run, at, .type, ["type": rawType, "received": .string(JSON.kind(value))]) } }
        }
        func wrongType(_ type: String, _ value: AnyValue, _ run: Run, _ at: Position) {
            report(run, at, .type, ["type": .string(type), "received": .string(JSON.kind(value))])
        }
        // A known type checks the kind once, then runs only the keywords that type takes.
        switch type {
        case "string"?:
            let make = compileString(node, resolve)
            let own = make(nil)
            return { rules in
                let inner = rules == nil ? own : make(rules)
                guard let inner else {
                    return { value, run, at in if case .string = value {} else { wrongType("string", value, run, at) } }
                }
                return { value, run, at in
                    guard case .string(let text) = value else { return wrongType("string", value, run, at) }
                    inner(text, run, at)
                }
            }
        case "integer"?, "number"?:
            let integer = type == "integer"
            let make = compileNumber(node)
            let own = make(nil)
            return { rules in
                let inner = rules == nil ? own : make(rules)
                return { value, run, at in
                    guard let number = JSON.number(value), number.isFinite, !integer || number.rounded() == number else {
                        return wrongType(type!, value, run, at)
                    }
                    inner?(number, value, run, at)
                }
            }
        case "boolean"?:
            return { _ in { value, run, at in if case .bool = value {} else { wrongType("boolean", value, run, at) } } }
        case "array"?:
            let make = compileArray(node, resolve)
            let own = make(nil)
            return { rules in
                let inner = rules == nil ? own : make(rules)
                return { value, run, at in
                    guard case .array(let list) = value else { return wrongType("array", value, run, at) }
                    inner(list, run, at)
                }
            }
        case "object"?:
            let object = compileObject(node, resolve)
            return { _ in { value, run, at in
                guard case .object = value else { return wrongType("object", value, run, at) }
                object(value, run, at)
            } }
        default:
            // Without a type, whichever keywords the value's own kind takes apply.
            let string = compileString(node, resolve), number = compileNumber(node), array = compileArray(node, resolve)
            let object = compileObject(node, resolve)
            return { rules in
                let string = string(rules), number = number(rules), array = array(rules)
                return { value, run, at in
                    switch value {
                    case .string(let text): string?(text, run, at)
                    case .int, .double: if let found = JSON.number(value) { number?(found, value, run, at) }
                    case .array(let list): array(list, run, at)
                    case .object: object(value, run, at)
                    default: break
                    }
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
        // One name is the common path, and splitting it makes a list for nothing.
        if case .object(let object) = value, !path.utf8.contains(0x2E) { return object[path] }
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
            // Which variant it is, is always asked for while there are variants, so only a change to which branches
            // there are is about it, never one inside a branch. A variant can ask for its own fields.
            if Variants.of(node, resolve)?.key == key { return (at + [.string("oneOf"), anyBranch], false) }
            if !asks(node), branchWith(node, asks) != nil { at += [.string("oneOf"), anyBranch] + list }
            else { at += list }
        } else if issue.code == .additionalProperties, let last = path.last {
            at += [.string("properties"), .string(last.description)]
        } else if issue.code == .enum, let object = JSON.object(current), isConstList(object, resolve) {
            // A list of consts reports `enum` for itself, so its rule is its `oneOf`, branches and all.
            at.append(.string("oneOf"))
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
        // A change to which branches there are is about the field that tells them apart, whatever it does.
        if rule.last == anyBranch { return true }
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
    static func matchingMutations(_ node: Node, _ value: AnyValue, _ match: Matcher, _ memo: MatchMemo? = nil) -> String {
        if let known = memo?.lookup(node, value) { return known }
        let mutations = JSON.array(node["mutations"]) ?? []
        // `input` reads the value at this node, so a mutation in `address` reads the address's own fields.
        let input = inputReader(value)
        var id = ""
        for (index, mutation) in mutations.enumerated() {
            if match(JSON.object(mutation)?["conditions"] ?? .null, input) {
                id += "\(index),"
            }
        }
        memo?.keep(node, value, id)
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

    /// The operations the SDK knows, whose paths must reach what they change. The SDK refuses any other.
    private static let knownOperations: Set<String> = ["set", "append", "appendUnique", "removeValue", "prepend", "before", "after", "remove"]

    /// What one part of an operation's path reaches in a node's rules, or nil when it reaches nothing.
    private static func reachedBy(_ current: AnyValue?, _ part: AnyValue) -> AnyValue? {
        switch current {
        case .array(let list)?:
            if case .int(let index) = part { return list.indices.contains(index) ? list[index] : nil }
            guard let select = JSON.object(JSON.object(part)?["select"]), let property = JSON.string(select["property"]),
                  let values = JSON.array(select["values"]) else { return nil }
            // An item a selector picks, as the SDK picks it.
            for item in list {
                if let found = JSON.object(item)?[property], values.contains(where: { JSON.same($0, found) }) { return item }
            }
            return nil
        case .object(let object)?:
            guard case .string(let key) = part else { return nil }
            return object[key]
        default:
            return nil
        }
    }

    /// Whether an operation's path reaches what it changes, as lint requires: every part must be there,
    /// but for a `set` that adds a key to an object, or an item at a list's end. A schema's mutation that
    /// reaches nothing is from a datafile lint never checked, which fails closed.
    private static func operationReaches(_ rules: Node, _ operation: Node) -> Bool {
        guard case .string(let op)? = operation["op"], knownOperations.contains(op), let path = JSON.array(operation["path"]) else { return true }
        var current: AnyValue? = .object(rules)
        for (index, part) in path.enumerated() {
            guard let next = reachedBy(current, part) else {
                guard index == path.count - 1, op == "set" else { return false }
                if case .array(let list)? = current, case .int(let at) = part { return at == list.count }
                if case .object? = current, case .string = part { return true }
                return false
            }
            current = next
        }
        return true
    }

    private struct UnreachableMutation: Error {}

    /// Applies one mutation's operations in order, as the SDK does, each of which must reach what it
    /// changes. A change past a reference stays with the reference instead, since the schema it leads to
    /// belongs to every other use too, and can change on its own.
    private static func applyMutation(_ rules: Node, _ mutation: Node) throws -> Node {
        let operations = JSON.array(mutation["operations"]) ?? []
        var rules = rules
        for operation in operations {
            var applied = operation
            let path = JSON.array(JSON.object(operation)?["path"]) ?? []
            let owner = pastReference(.object(rules), path)
            if owner == nil, !operationReaches(rules, JSON.object(operation) ?? [:]) { throw UnreachableMutation() }
            if let owner {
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
        if let kept = mutated.find(node, id) { return try kept.get() }
        let made = Result { try mutatedRulesMade(node, id: id) }
        mutated.keep(node, id, made)
        return try made.get()
    }

    /// What applying a node's mutations gave, kept by the node, which is the same storage on every call within a datafile.
    private final class MutatedRules: @unchecked Sendable {
        private struct Entry {
            let node: Node
            let id: String
            let result: Result<Node, Error>
        }

        private let lock = NSLock()
        private var entries: [Int: [Entry]] = [:]
        private var count = 0
        private static let capacity = 512

        func find(_ node: Node, _ id: String) -> Result<Node, Error>? {
            let at = JSON.storageNumber(node)
            lock.lock()
            defer { lock.unlock() }
            return entries[at]?.first { JSON.sameStorage($0.node, node) && $0.id == id }?.result
        }

        func keep(_ node: Node, _ id: String, _ result: Result<Node, Error>) {
            let at = JSON.storageNumber(node)
            lock.lock()
            defer { lock.unlock() }
            if count >= Self.capacity { entries = [:]; count = 0 }
            entries[at, default: []].append(Entry(node: node, id: id, result: result))
            count += 1
        }
    }

    private static let mutated = MutatedRules()

    private static func mutatedRulesMade(_ node: Node, id: String) throws -> Node {
        let mutations = JSON.array(node["mutations"]) ?? []
        var rules = node
        rules["mutations"] = nil
        for index in matchedOf(id) { rules = try applyMutation(rules, JSON.object(mutations[index]) ?? [:]) }
        return rules
    }

    private final class Compiled: @unchecked Sendable {
        let lock = NSLock()
        var byId: [String: Result<(validate: Validator, rules: Node, matched: [Int]), Error>] = [:]
    }

    /// A node whose rules change under conditions: each value is validated against the node with every
    /// mutation whose conditions match applied, in order. Each combination of matches compiles once and is
    /// kept for the node. An issue whose rule a matching mutation set or changed names the last such mutation.
    /// How many sets of matching mutations a node keeps rules for, which a value chooses among.
    static let maxCombinations = 256

    private static func compileMutations(_ node: Node, _ resolve: Resolver) -> Validator {
        let mutations = (JSON.array(node["mutations"]) ?? []).map { JSON.object($0) ?? [:] }
        let compiled = Compiled()
        return { value, run, at in
            let id = matchingMutations(node, value, run.match, run.matches)
            compiled.lock.lock()
            var variant = compiled.byId[id]
            compiled.lock.unlock()
            if variant == nil {
                do {
                    let rules = try mutatedRules(node, id: id)
                    variant = .success((compileNode(.object(rules), resolve), rules, matchedOf(id)))
                } catch {
                    variant = .failure(error)
                }
                compiled.lock.lock()
                if compiled.byId.count >= maxCombinations { compiled.byId.removeAll() }
                compiled.byId[id] = variant
                compiled.lock.unlock()
            }
            let validate: Validator, rules: Node, matched: [Int]
            switch variant! {
            case .success(let made): (validate, rules, matched) = made
            case .failure(let error):
                // Operations the interpreter refuses fail closed: no value can be shown to meet rules nobody can read.
                // Told each time, and reported once for each datafile, which can leave the compiled rules as they were.
                resolve.fail(.mutation(schema: run.schema, error: error))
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
            if let above = run.entriesAbove, at.depth >= above { return }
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
                let position = Position(path: at.path + parts.map { .key($0) }, lookup: lookup)
                // An entry about the node itself takes its list's title and names its key, as the node's rules do.
                if parts.isEmpty {
                    position.listTitle = at.listTitle
                    position.openKey = at.valueKey
                }
                report(run, position, .refine, params)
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
        "mutations", "issues", "hash", overrides, anyValueKey,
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

    /// What each node's mutations and issue entries hold that the SDK does not know, once asked.
    private static let unknownConditions = JSON.NodeMemo<String?>()

    /// The first construct in a node's mutations' and issue entries' conditions that the SDK does not
    /// know, or nil. Such conditions would not match, so a rule that tightens what the node accepts would
    /// let through what it refuses: the node fails closed instead.
    private static func unsupportedConditions(_ node: Node, _ run: Run) -> String? {
        guard let unsupported = run.unsupported else { return nil }
        return unknownConditions.value(node) {
            for list in [node["mutations"], node["issues"]] {
                for entry in JSON.array(list) ?? [] {
                    if let conditions = JSON.object(entry)?["conditions"], let construct = unsupported(conditions) { return construct }
                }
            }
            return nil
        }
    }

    /// Compiles a schema node into a validator, with its messages and title in scope.
    static func compileNode(_ value: AnyValue, _ resolve: Resolver) -> Validator {
        let validate = compileKnownNode(value, resolve)
        guard case .object(let node) = value, hasMutations(node) || !(JSON.array(node["issues"]) ?? []).isEmpty else { return validate }
        return { input, run, at in
            guard let construct = unsupportedConditions(node, run) else { return validate(input, run, at) }
            resolve.fail(.keyword(schema: run.schema, keyword: "conditions", format: nil, construct: construct))
            report(run, at, .refineError, [:])
        }
    }

    private static func compileKnownNode(_ value: AnyValue, _ resolve: Resolver) -> Validator {
        guard case .object(let node) = value else { return { _, _, _ in } }
        if node[anyValueKey] != nil { return { _, _, _ in } }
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
            // The messages and title are on the position while the rules run, and the ones before go back after.
            let savedScopes = at.scopes, savedTitle = at.title
            if let messages { at.scopes.append(Messages.Scope(messages: messages, base: at.messageDepth)) }
            // A reference's own title wins over the title of the schema it references.
            at.title = savedTitle ?? title
            rules(input, run, at)
            at.scopes = savedScopes
            at.title = savedTitle
        }
    }
}
