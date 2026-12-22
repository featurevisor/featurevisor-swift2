import Featurevisor
import Foundation

/// What a `Schemas` instance reads through its Featurevisor instance: the
/// module API, and schemas compiled by the entry the datafile holds, so a
/// datafile that changes one compiles it again and references resolve at call time.
final class Store: Resolver, @unchecked Sendable {
    static let section = "schemas"
    private static let name = "@featurevisor/schemas"

    let f: Featurevisor
    let api: FeaturevisorModuleApi
    private let removeModule: FeaturevisorUnsubscribe?
    private let lock = NSLock()
    private var compiled: [String: Root] = [:]
    private let madeNodes = Variants.Cache()
    /// What was reported for the datafile counted as `reportedFor`, dropped when another datafile is set, whatever its revision.
    private var reported = Set<String>()
    private static let maxReported = 1024
    private var reportedFor: Int?
    private var closed = false
    /// Subscriptions to datafile changes, kept here so a handle's `subscribe` outlives the `Schemas` that made it.
    private var listeners: [UUID: FeaturevisorUnsubscribe] = [:]
    /// Counts the datafiles the instance accepts, for what is reported once for each.
    private var datafiles = 0
    private var datafileWatch: FeaturevisorUnsubscribe?

    func variants(_ node: Node) -> Variants.Kept {
        madeNodes.kept(node, Int(truncatingIfNeeded: api.getDatafileGeneration()), self)
    }

    func use(_ reference: Node, _ make: () -> Node?) -> Node? {
        madeNodes.use(reference, Int(truncatingIfNeeded: api.getDatafileGeneration()), make)
    }

    /// The validator of a node a field is at, compiled once for the node while the datafile stays.
    func validator(_ node: AnyValue) -> Validator {
        guard case .object(let object) = node else { return Engine.compileNode(node, self) }
        return madeNodes.validator(object, Int(truncatingIfNeeded: api.getDatafileGeneration())) { Engine.compileNode(node, self) }
    }

    /// What a schema's rules say of it, worked out once per datafile and kept by what it is, then the
    /// schema's key, so nothing on the validation path makes text to look one up.
    private enum Fact: Int, CaseIterable { case values, input, always, context, contextMutates, mutations, entries, formAgain }
    private var editions: (generation: Int, number: Int, entries: [String: Node]) = (Int.min, 0, [:])
    private var facts: (generation: Int, answers: [Fact: [String: Bool]]) = (0, [:])

    /// Featurevisor instances whose schemas module holds the package's name, which only one module on an instance can.
    nonisolated(unsafe) private static var named: [ObjectIdentifier: Int] = [:]
    private static let namedLock = NSLock()
    private let holdsName: Bool

    init(_ f: Featurevisor) {
        self.f = f
        let captured = Captured()
        let identifier = ObjectIdentifier(f)
        let takesName = Store.namedLock.locked { () -> Bool in
            if Store.named[identifier] != nil { return false }
            Store.named[identifier] = 1
            return true
        }
        // A module without evaluation hooks costs evaluations nothing.
        var remove = f.addModule(FeaturevisorModule(name: takesName ? Store.name : nil, setup: { captured.api = $0 }))
        var holds = takesName
        if remove == nil && takesName {
            // A module of the same name was added by hand.
            Store.namedLock.locked { _ = Store.named.removeValue(forKey: identifier) }
            holds = false
            remove = f.addModule(FeaturevisorModule(setup: { captured.api = $0 }))
        }
        self.holdsName = holds
        self.removeModule = remove
        self.api = captured.api ?? FeaturevisorModuleApi(getRevision: { "unknown" }, onDiagnostic: { _, _ in {} }, reportDiagnostic: { _ in })
        datafileWatch = f.on(.datafileSet) { [weak self] _ in
            guard let self else { return }
            self.lock.locked { self.datafiles += 1 }
            // What was made of the datafile before holds its schemas, so it is let go of at once.
            self.madeNodes.moved(to: Int(truncatingIfNeeded: self.api.getDatafileGeneration()))
        }
    }

    /// The SDK's count of changes to the datafile, the context, sticky values and modules, which a view's
    /// conditions read. It grows before a listener hears of one, so what is kept against it is never read
    /// as current by a listener registered ahead of this package's.
    var changes: Int { Int(truncatingIfNeeded: api.getGeneration()) }

    /// What anything worked out from schemas is kept against, which a change of the context leaves alone.
    var generation: Int { edition() }

    /// A number that changes when any schema does, whatever revision the datafile gives, since what is kept of
    /// one schema can rest on those it references. The entries are compared only once another datafile is set,
    /// and one the datafile kept compares without being read through.
    func edition() -> Int {
        let current = Int(truncatingIfNeeded: api.getDatafileGeneration())
        let seen = lock.locked { editions }
        if seen.generation >= current { return seen.number }
        var entries: [String: Node] = [:]
        for key in api.getEntryKeys(Store.section) { entries[key] = entry(key) }
        let same = entries == seen.entries
        return lock.locked {
            if editions.generation < current {
                editions = (current, same ? editions.number : editions.number + 1, entries)
            }
            return editions.number
        }
    }

    private func fact(_ fact: Fact, _ key: String, _ work: (AnyValue?, Resolver) -> Bool) -> Bool {
        let current = generation
        if let found = lock.locked({ facts.generation == current ? facts.answers[fact]?[key] : nil }) { return found }
        let node = entry(key)
        let found = work(node.map { .object($0) }, self)
        // A key the datafile lacks leaves nothing behind, since a request can name any key.
        if node == nil { return found }
        lock.locked {
            // An answer worked out for an older datafile than the one kept is dropped.
            if facts.generation < current { facts = (current, [:]) }
            if facts.generation == current { facts.answers[fact, default: [:]][key] = found }
        }
        return found
    }

    /// Whether a schema's keywords read values, at any node and through references, so its description follows the context.
    func readsValues(_ key: String) -> Bool { fact(.values, key, Views.readsValues) }

    /// Whether a schema can read a value otherwise than as given: an excluded field, a blank one or trimmed text.
    func readsInput(_ key: String) -> Bool { fact(.input, key, Reading.readsInput) }

    /// Whether a schema has mutations that always apply, which a handle outside a view describes it with.
    func alwaysChanges(_ key: String) -> Bool { fact(.always, key, Views.alwaysChanges) }

    /// Whether a schema has mutations that read the context alone, which a handle outside a view applies.
    func contextMutates(_ key: String) -> Bool { fact(.contextMutates, key, Views.contextMutates) }

    /// Whether a schema has `issues` entries, which a view's field judges on the whole input.
    func holdsEntries(_ key: String) -> Bool { fact(.entries, key, Views.holdsEntries) }

    /// Whether a schema has mutations or variants, so how its form data reads depends on what was read.
    func readsFormAgain(_ key: String) -> Bool { fact(.formAgain, key, Views.readsFormAgain) }

    /// Whether a schema has mutations, so its form data is read again under what it read.
    func holdsMutations(_ key: String) -> Bool { fact(.mutations, key, Views.holdsMutations) }

    /// Whether what a schema says or accepts follows the context, through what its rules read.
    func followsContext(_ key: String) -> Bool { fact(.context, key, Views.followsContext) }

    private final class Captured: @unchecked Sendable {
        var api: FeaturevisorModuleApi?
    }

    /// Stops every subscription and removes the module from the instance. Safe to call again.
    /// Dropping the last reference to the store does the same, so `close()` is for stopping early.
    func close() {
        let (stops, first) = lock.locked { () -> ([FeaturevisorUnsubscribe], Bool) in
            let stops = Array(listeners.values) + (datafileWatch.map { [$0] } ?? [])
            listeners.removeAll()
            datafileWatch = nil
            // What was compiled holds this store, so letting it go ends the cycle.
            compiled.removeAll()
            facts = (0, [:])
            editions = (Int.min, 0, [:])
            madeNodes.drop()
            defer { closed = true }
            return (stops, !closed)
        }
        for stop in stops { stop() }
        guard first else { return }
        removeModule?()
        if holdsName {
            let identifier = ObjectIdentifier(f)
            Store.namedLock.locked { _ = Store.named.removeValue(forKey: identifier) }
        }
    }

    deinit {
        close()
    }

    /// Calls back on every datafile the Featurevisor instance accepts, until the returned function
    /// or `close()` stops it. It belongs to the store, which a handle holds, so it works for as long as the handle lives.
    func listen(_ callback: @escaping @Sendable () -> Void) -> FeaturevisorUnsubscribe {
        let id = UUID()
        // A datafile, a context or a sticky value can each change what a schema's version holds.
        let stops = [EventName.datafileSet, .contextSet, .stickyFeaturesSet, .stickyVariablesSet].map { event in f.on(event) { _ in callback() } }
        let stop: FeaturevisorUnsubscribe = { for stop in stops { stop() } }
        lock.locked { listeners[id] = stop }
        return { [weak self] in
            let stop = self?.lock.locked { self?.listeners.removeValue(forKey: id) } ?? nil
            stop?()
        }
    }

    /// The entry as the datafile holds it, or nil.
    func entry(_ key: String) -> Node? {
        JSON.object(api.getEntry(Store.section, key))
    }

    func keys() -> [String] {
        JSON.sorted(api.getEntryKeys(Store.section))
    }

    /// What changes when the schema does, through the schemas it references too, since its hash covers them.
    func version(_ key: String) -> AnyValue? {
        guard let node = entry(key) else { return nil }
        return node["hash"] ?? .object(node)
    }

    /// What a memo of the schema is kept against: its hash, or without one the datafile it was made for,
    /// since an entry that has none cannot say what its references hold, and comparing it whole would cost
    /// as much as what the memo saves.
    func stamp(_ key: String) -> AnyValue? {
        guard let node = entry(key) else { return nil }
        return node["hash"] ?? .string("\u{0}\(generation)")
    }

    /// The same, and for a schema whose rules read the context, a digest of what they read, in a context
    /// merged over the instance's, so a change to an attribute nothing reads changes nothing, and no
    /// context is held in clear. A schema that also reads a segment, a feature or a variable follows every
    /// change of the context and the sticky values.
    func contextualVersion(_ key: String, context: Context? = nil) -> AnyValue? {
        guard let version = version(key) else { return nil }
        guard case .string(let text) = version, followsContext(key) else { return version }
        let reads = Views.outsideReads(entry(key).map { .object($0) }, self)
        // What each leaf and source answers in the context, never the context itself.
        let answers: [AnyValue] = read(key, context: context) { _, match, read in
            reads.conditions.map { .bool(match($0, { _ in nil })) }
                + reads.sources.map { source in JSON.object(source).flatMap { read($0) } ?? .string("none") }
        }
        return .string("\(text) \(Store.digest(JSON.canonicalText(.array(answers))))")
    }

    /// A short digest of text, FNV-1a in base 36, so a version holds what was read without showing it.
    private static func digest(_ text: String) -> String {
        var hash: UInt32 = 0x811c9dc5
        for byte in text.utf8 { hash = (hash ^ UInt32(byte)) &* 0x01000193 }
        return String(hash, radix: 36)
    }

    func node(_ key: String) -> Node? {
        entry(key)
    }

    /// A schema as a validation reads it: its node, its validator, and what modules are told
    /// of a value that meets its rules, which never changes for the entry, so it is built once.
    final class Root: @unchecked Sendable {
        let entry: AnyValue
        let node: Node
        let validate: Validator
        /// The details of a valid answer: `valid`, the schema's `hash`, and no issues.
        let valid: AnyValue
        /// Whether a value can be read otherwise than as given anywhere in the schema, worked out once for the entry.
        let readsInput: Bool
        /// Whether anything in the schema can read an attribute or a variable, so validating needs the reader.
        let reads: Bool
        /// Whether the schema names another anywhere, so a walk of a deep value can go deep in references.
        let refers: Bool
        /// The edition of the schemas it was worked out for.
        let edition: Int

        init(entry: AnyValue, node: Node, validate: @escaping Validator, valid: AnyValue, readsInput: Bool, reads: Bool, refers: Bool, edition: Int) {
            self.entry = entry
            self.node = node
            self.validate = validate
            self.valid = valid
            self.readsInput = readsInput
            self.reads = reads
            self.refers = refers
            self.edition = edition
        }

        /// What changes when the schema does, as `version(_:)` reads it.
        var version: AnyValue { node["hash"] ?? entry }
    }

    /// The schema's node and validator, compiled once per entry. Compiling reads only the nodes
    /// of the schemas it references, so a schema that references itself compiles.
    func resolve(_ key: String) -> (node: Node, validate: Validator)? {
        root(key).map { ($0.node, $0.validate) }
    }

    /// The schema, compiled once per entry, for a validation to resolve once.
    func root(_ key: String) -> Root? {
        // While no schema changes, the compiled schema is the schema, so there is no entry to read and compare.
        // The edition is read before the entry, so what is kept is never taken for newer than it is.
        let edition = edition()
        let cached = lock.locked({ compiled[key] })
        if let cached, cached.edition == edition { return cached }
        guard let node = entry(key) else { return nil }
        let entry = AnyValue.object(node)
        var valid: Node = ["valid": .bool(true), "issues": .array([])]
        if let hash = JSON.string(node["hash"]) { valid["hash"] = .string(hash) }
        // A validator resolves references when called, so it is compiled again only for its own entry.
        // What is worked out from the schemas it references is worked out again.
        let root = Root(entry: entry, node: node, validate: cached?.node == node ? cached!.validate : Engine.compileNode(entry, self),
                        valid: .object(valid), readsInput: Reading.readsInput(entry, self),
                        reads: Engine.mayRead(entry) || !(JSON.array(node["issues"]) ?? []).isEmpty,
                        refers: Engine.refers(entry), edition: edition)
        lock.locked { if (compiled[key]?.edition ?? 0) <= edition { compiled[key] = root } }
        return root
    }

    /// Runs the body in a read of the schema, as a getter runs a flag's: modules'
    /// `beforeEvaluation` sees it, and its conditions read the context they leave. Conditions
    /// read through the SDK, so a segment means in a schema what it means in a flag. Nothing
    /// is observed, for what answers nothing on its own, such as a field's description.
    func read<T>(_ key: String, context: Context?, _ body: (_ context: Context, _ match: @escaping Matcher, _ read: @escaping Reader) -> T) -> T {
        api.read(PackageEvaluationRequest(type: "schema", key: key, context: context ?? [:])) { scope in
            body(scope.context, { conditions, input in scope.matchConditions(conditions, readers: ["input": input]) }, { source in scope.read(.object(source)) })
        }
    }

    /// Runs the body in the schema's evaluation, through every module phase, as `read` does and
    /// then `afterEvaluation` and `observeEvaluation`, so modules see the validation. The body
    /// answers the reason and details. A condition or a read that fails, such as one reading a
    /// dependency cycle, makes the answer `.error`: its matcher answers false from then on, and `halt`
    /// says so, so nothing of the application's words issues the caller never gets.
    func evaluate(_ key: String, context: Context?, reads: Bool, _ body: (_ info: MessageInfo, _ match: @escaping Matcher, _ read: @escaping Reader, _ halt: Halt) -> PackageAnswer) -> Evaluation {
        api.evaluate(PackageEvaluationRequest(type: "schema", key: key, context: context ?? [:])) { (scope: PackageAnswerScope) -> PackageAnswer in
            let halt = Halt()
            let match: Matcher = { conditions, input in
                do {
                    return try scope.matchConditions(conditions, readers: ["input": input])
                } catch {
                    halt.conditionFailed = true
                    return false
                }
            }
            // A schema that reads nothing is given a reader that builds no closure.
            var read: Reader = { _ in nil }
            if reads {
                read = { source in
                    do {
                        return try scope.read(.object(source))
                    } catch {
                        halt.conditionFailed = true
                        return nil
                    }
                }
            }
            // The context is read only when a message or a check asks, which most validations never do.
            let held = HeldScope(scope)
            return body(MessageInfo { held.scope.context }, match, read, halt)
        }
    }

    /// A scope kept for a message's context, read from the thread that validates.
    private final class HeldScope: @unchecked Sendable {
        let scope: PackageAnswerScope
        init(_ scope: PackageAnswerScope) { self.scope = scope }
    }

    /// Reports a diagnostic once per `id` for the datafile it concerns: what was reported is
    /// forgotten when the revision changes, since a new datafile may fail again, or no longer.
    private func once(_ id: String, _ diagnostic: @autoclosure () -> FeaturevisorDiagnostic) {
        let first = lock.locked { () -> Bool in
            let current = datafiles
            if current != reportedFor {
                reportedFor = current
                reported.removeAll()
            }
            // A key a request names can be anything, so what is remembered is bounded, and told again past it.
            if reported.count >= Store.maxReported { reported.removeAll() }
            return reported.insert(id).inserted
        }
        if first { api.reportDiagnostic(diagnostic()) }
    }

    /// Says why a schema fails values closed, once per datafile, as an error.
    func fail(_ failure: Failure) {
        let max = Engine.maxReferenceDepth
        switch failure {
        case .pattern(let pattern):
            once("pattern " + pattern, FeaturevisorDiagnostic(
                level: .error,
                code: "schema_pattern_unsupported",
                message: "Pattern \(JSON.quote(pattern)) does not compile in Swift, so it fails every value.",
                details: ["pattern": .string(pattern)]
            ))
        case .mutation(let schema, let error):
            once("mutation " + schema, FeaturevisorDiagnostic(
                level: .error,
                code: "schema_mutation_error",
                message: "A mutation of schema \(JSON.quote(schema)) cannot be applied, so the rules it changes fail every value.",
                originalError: String(describing: error),
                details: ["schemaKey": .string(schema)]
            ))
        case .referenceDepth(let schema):
            once("depth " + schema, FeaturevisorDiagnostic(
                level: .error,
                code: "schema_reference_depth",
                message: "Schema \(JSON.quote(schema)) fails the value closed, since its references nest more than \(max) deep in the value, or come back to it at the same value.",
                details: ["schemaKey": .string(schema)]
            ))
        case .keyword(let schema, let keyword, let format, let construct):
            let what = format.map { "format \(JSON.quote($0))" } ?? "keyword \(JSON.quote(keyword))"
            var details: [String: AnyValue] = ["schemaKey": .string(schema), "keyword": .string(keyword)]
            if let format { details["format"] = .string(format) }
            if let construct { details["construct"] = .string(construct) }
            let message = construct.map {
                "Schema \(JSON.quote(schema)) has conditions with \($0), which this release of the SDK does not read, so the values they apply to fail closed rather than pass a rule that would refuse them. Upgrade the SDK, or keep the conditions out of what this application's target delivers."
            } ?? "Schema \(JSON.quote(schema)) uses \(what), which this release of FeaturevisorSchemas does not read, so the values it applies to fail closed. Upgrade the package, or keep the keyword out of what this application's target delivers."
            once("keyword \(schema)\u{0}\(keyword)\u{0}\(format ?? "")\u{0}\(construct ?? "")", FeaturevisorDiagnostic(
                level: .error,
                code: "schema_keyword_unsupported",
                message: message,
                details: details
            ))
        case .read(let code, let schema, let keyword, let read):
            let message = code == "schema_read_missing"
                ? "Keyword \(keyword) of schema \(JSON.quote(schema)) reads \(read), which has no value, so the values it applies to fail closed. Give it one, or say what the keyword does without it with ifMissing."
                : "Keyword \(keyword) of schema \(JSON.quote(schema)) reads \(read), whose value it cannot use, so the values it applies to fail closed."
            once("\(code) \(schema)\u{0}\(keyword)\u{0}\(read)", FeaturevisorDiagnostic(
                level: .error, code: code, message: message,
                details: ["schemaKey": .string(schema), "keyword": .string(keyword), "read": .string(read)]
            ))
        case .skipped(let schema, let keyword, let read):
            // Every validation that runs without a limit says so, for telemetry that counts them.
            api.reportDiagnostic(FeaturevisorDiagnostic(
                level: .debug,
                code: "schema_read_skipped",
                message: "Schema \(JSON.quote(schema)) validated without \(keyword), since \(read) has no value.",
                details: ["schemaKey": .string(schema), "keyword": .string(keyword), "read": .string(read)]
            ))
        }
    }

    /// Reports, once per schema and check, a check in code or an option source's lookup that threw, which fails the value closed.
    func checkFailed(_ schema: String, check: String, path: String, _ error: Error) {
        once("check " + schema + "\u{0}" + check, FeaturevisorDiagnostic(
            level: .error,
            code: "schema_check_error",
            message: "Check \(JSON.quote(check)) of schema \(JSON.quote(schema)) threw or rejected, so the value it checks fails closed.",
            originalError: String(describing: error),
            details: ["schemaKey": .string(schema), "check": .string(check), "path": .string(path)]
        ))
    }

    /// Reports `schema_not_found` once per key and datafile.
    func reportMissing(_ key: String) {
        once("missing " + key, FeaturevisorDiagnostic(
            level: .warn,
            code: "schema_not_found",
            message: "Schema \"\(key)\" is not in the datafile. Check that a target delivers it.",
            details: ["schemaKey": .string(key)]
        ))
    }

    /// A field inside a schema: its node, and the message path and messages around it.
    struct Location {
        var node: AnyValue
        var mpath: [String]
        /// Schema messages of the nodes on the way, not the field's own, which validating it adds.
        var scopes: [Messages.Scope]
        /// The field's value in a view's values.
        var value: AnyValue?
        /// Whether the object the field sits in requires it, after that object's mutations in a view.
        var required: Bool
        /// The key beside the field, in a view's values, that brings it along through `dependentRequired`.
        var dependentOn: String?
        /// The object the field sits in, in a view's values.
        var around: AnyValue?
        /// Whether the field, or one it sits in, is excluded.
        var excluded: Bool
        /// Whether an object the field sits in is read only, which makes the field read only too.
        var readOnly = false
        /// Whether the path names no one value, outside a view or past `[]` or `*`, so any variant can be there.
        var open: Bool
    }

    /// The node of an array's items when it has no `items`, which holds strings only. One value, as in JavaScript.
    private static let stringItems = AnyValue.object(["type": .string("string")])

    /// How a view walks: its values, from which step they apply, and what applies a node's matching mutations.
    struct Walk {
        var value: AnyValue?
        var from: Int
        var adjust: Adjust
        /// Whether it has no values, and only applies the mutations that always do.
        var open = false
    }

    /// The node of an open object's values: its `additionalProperties` schema, or any value where it is
    /// `true`, though not in variants no value has chosen, whose `true` only says nobody can tell an extra key yet.
    private static func valuesNode(_ node: Node) -> AnyValue? {
        let additional = node["additionalProperties"]
        if JSON.object(additional) != nil { return additional }
        return additional == .bool(true) && !Variants.isUnchosen(node) ? Engine.anyValue : nil
    }

    private static func hasField(_ node: Node, _ key: String) -> Bool {
        JSON.object(node["properties"])?[key] != nil
    }

    /// Follows a path from a node, through references, `properties`, array items and the values an open
    /// object allows. It stops at `oneOf`, and gives nil for a path the schema does not describe. In a
    /// view, each node on the way, and each schema it references, has its matching mutations applied
    /// for the value there.
    static func locate(_ resolve: Resolver, _ root: AnyValue, _ steps: [Paths.Step], mpath start: [String] = [],
                       scopes startScopes: [Messages.Scope] = [], walk: Walk? = nil) -> Location? {
        var node: AnyValue = root
        var value = walk?.value
        var required = false
        var dependentOn: String?
        var around: AnyValue?
        var excluded = false
        var readOnly = false
        var open = walk?.open ?? true
        var mpath = start
        var scopes = startScopes

        for (index, step) in steps.enumerated() {
            let inView = walk.map { index >= $0.from } ?? false
            let adjust = inView ? walk?.adjust : nil
            required = false
            dependentOn = nil
            // The node's messages, then those of each schema it references, at the same depth.
            var seen = Set<String>()
            var resolved: AnyValue? = adjust.map { $0(node, value) } ?? node
            // An object that is read only makes every field inside it read only, as `excluded` reaches them.
            readOnly = readOnly || JSON.object(Engine.annotations(node, resolve).map { .object($0) })?["readOnly"] == .bool(true)
                || JSON.object(JSON.object(resolved)?["annotations"])?["readOnly"] == .bool(true)
            var current: Node = [:]
            // A nullable branch or a variant can lead back to the node it is in, which no path goes through.
            var turns = 0
            while true {
                turns += 1
                guard turns <= 4 * Engine.maxReferenceDepth, let map = JSON.object(resolved) else { return nil }
                current = map
                if let messages = JSON.object(map["messages"]) { scopes.append(Messages.Scope(messages: messages, base: mpath.count)) }
                let key = JSON.string(map["schema"])
                var variant = key == nil ? Variants.variantFor(map, value, resolve) : nil
                if let found = variant, case .key(let name) = step, !hasField(found, name),
                   let other = Variants.variantWith(map, name, resolve), hasField(other, name) {
                    variant = other
                    // In a view, a field of a variant the value does not say it is does not apply.
                    excluded = excluded || (inView && !open)
                }
                // An object that can be null has the fields of its other branch.
                if let inner = variant ?? (key == nil ? Derived.nullableOf(map, resolve, value) : nil) {
                    resolved = adjust.map { $0(.object(inner), value) } ?? .object(inner)
                    continue
                }
                if JSON.array(map["oneOf"]) != nil { return nil }
                guard let key else { break }
                guard seen.insert(key).inserted else { return nil }
                let target: AnyValue? = referenceOrNil(map, resolve)
                resolved = adjust.map { $0(target, value) } ?? target
            }

            switch step {
            case .key(let key):
                // A key `required` lists is required whatever `properties` holds.
                required = JSON.lists(current["required"], key)
                if !required, JSON.object(current["dependentRequired"]) != nil,
                   let found = Engine.requiredKeys(current, value).first(where: { $0.key == key }) {
                    required = true
                    dependentOn = found.dependentOn
                }
                if let property = JSON.object(current["properties"]).flatMap({ JSON.entry($0, key) }) {
                    node = property
                    // A view that starts at a field has no input for what is around it, so only what is inside it
                    // can say the field does not apply, and it is judged rather than let through.
                    excluded = excluded || (JSON.object(property)?["excluded"] == .bool(true) && (walk == nil || index >= walk!.from))
                    mpath.append(key)
                } else if let values = valuesNode(current) {
                    node = values
                    mpath.append("*")
                } else {
                    return nil
                }
                if inView {
                    around = value
                    value = JSON.object(value)?[key]
                }
            case .values:
                guard let values = valuesNode(current) else { return nil }
                node = values
                mpath.append("*")
                // `*` names no one value.
                open = true
                if inView {
                    around = value
                    value = nil
                }
            case .index, .items:
                guard JSON.string(current["type"]) == "array" else { return nil }
                node = current["items"] ?? stringItems
                mpath.append("[]")
                if case .items = step { open = true }
                if inView {
                    if case .index(let at) = step { value = JSON.array(value).flatMap { at < $0.count ? $0[at] : nil } } else { value = nil }
                }
            }
        }
        return Location(node: node, mpath: mpath, scopes: scopes, value: value, required: required, dependentOn: dependentOn,
                        around: around, excluded: excluded, readOnly: readOnly, open: open)
    }

    /// A path's steps with `*` for each key an open object does not list, as the paths of what rules
    /// read name one. A path the schema does not describe is as it was.
    static func withOpenKeys(_ steps: [Paths.Step], _ root: AnyValue, _ resolve: Resolver) -> [Paths.Step] {
        guard let found = locate(resolve, root, steps), found.mpath.contains("*") else { return steps }
        return zip(steps, found.mpath).map { step, name in
            if name == "*", case .key(let key) = step, key != "*" { return .values }
            return step
        }
    }

    private static func referenceOrNil(_ map: Node, _ resolve: Resolver) -> AnyValue? {
        Engine.referenceOf(map, resolve).map { .object($0) }
    }
}

extension NSLock {
    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
