import Featurevisor
import Foundation

/// A schema's handle, or a field's.
///
/// Everything it does reads the current datafile when it is used, so one handle
/// stays right for the life of an application, and handles are safe to share
/// between threads and tasks.
///
/// ```swift
/// let signUp = schemas.get("signUp")
/// let result = signUp.validate(request)
/// let email = signUp.field("email").constraints
/// ```
public final class SchemaHandle: @unchecked Sendable {
    private enum CheckKind { case refine, lookup }

    /// A check in code, with its path read once, relative to the handle that runs it.
    private struct Check {
        let key: String
        /// The path as written, which a `schema_check_error` diagnostic gives.
        let path: String
        let message: String?
        let kind: CheckKind
        let steps: [Paths.Step]
        let reads: [[Paths.Step]]
        let run: CheckRunner
    }

    /// A check's paths as `dependents` and `reads` compare them.
    private struct CheckPaths {
        let steps: [Paths.Step]
        let reads: [[Paths.Step]]
        /// The reads as `readsOf` writes them.
        let readNames: [String]
        /// The steps as they are written.
        let field: String

        init(_ path: String, _ reads: [String]) {
            steps = Paths.parse(path)
            self.reads = reads.map(Paths.parse)
            readNames = self.reads.map(Views.canonicalRead)
            field = Paths.format(steps)
        }
    }

    /// The paths of the checks in code and option sources, read once for every handle made from one.
    private final class ParsedChecks: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [CheckPaths]?

        func of(_ options: HandleOptions) -> [CheckPaths] {
            lock.locked {
                if let kept { return kept }
                let made = options.optionSources.map { CheckPaths($0.path, $0.reads) }
                    + options.refine.map { CheckPaths($0.path, $0.reads) }
                kept = made
                return made
            }
        }
    }

    private enum CheckRunner {
        case refine(Refinement.Check)
        case lookup(OptionSource.Lookup)
    }

    /// A view's input and context, and the depth of the handle `withInput` was called on, where the input sits.
    /// Every handle made from a view shares it, and with it what the rules read of the input.
    private final class View: @unchecked Sendable {
        let values: AnyValue?
        let context: Context?
        let from: Int
        private let lock = NSLock()
        private var shared: (version: AnyValue?, generation: Int, context: Int, read: AnyValue??)?

        /// What validating the view's fields needs of its own values, worked out once while each field is
        /// validated with the value the view holds for it, as a form's are, and kept while the datafile and
        /// the context the rules were answered with stay.
        final class Judged: @unchecked Sendable {
            let generation: Int
            let changes: Int
            let context: Context
            /// The values as validating reads them.
            let values: AnyValue?
            private let lock = NSLock()
            private var found: Paths.Tree?

            init(generation: Int, changes: Int, context: Context, values: AnyValue?) {
                self.generation = generation
                self.changes = changes
                self.context = context
                self.values = values
            }

            /// Where the issue entries report in them, worked out when a field first asks. The tree is
            /// only read once made.
            func entries(_ make: () -> Paths.Tree) -> Paths.Tree {
                if let found = lock.locked({ found }) { return found }
                let made = make()
                lock.locked { found = made }
                return made
            }
        }

        private var judging: Judged?

        func judged(_ generation: Int, _ changes: Int, _ context: Context, _ read: () -> AnyValue?) -> Judged {
            if let judging = lock.locked({ judging }), judging.generation == generation,
               judging.changes == changes, judging.context == context { return judging }
            let made = Judged(generation: generation, changes: changes, context: context, values: read())
            lock.locked { judging = made }
            return made
        }

        init(values: AnyValue?, context: Context?, from: Int) {
            self.values = values
            self.context = context
            self.from = from
        }

        /// The values as the rules read them, read once for every handle of the view, until the datafile or the context changes.
        func read(_ version: AnyValue?, _ generation: Int, _ context: Int, _ make: () -> AnyValue?) -> AnyValue? {
            let known = lock.locked { () -> AnyValue?? in
                guard let shared, shared.version == version, shared.generation == generation, shared.context == context else { return nil }
                return shared.read
            }
            if let known { return known }
            let made = make()
            lock.locked { shared = (version, generation, context, .some(made)) }
            return made
        }
    }

    /// Where a field sits, and how its value is read there.
    private struct Located {
        let validate: Validator
        let node: AnyValue
        let lookup: Messages.Lookup
        let required: Bool
        let dependentOn: String?
        let around: AnyValue?
        /// Whether the field, or one it sits in, is excluded, so nothing about it is judged.
        let excluded: Bool
        /// The value as the rules read it, or nil for a field that is not there.
        let value: AnyValue?
        /// The whole input as the rules read it, in a view from the schema's root, or the value.
        let input: AnyValue?
        /// For a field of a view, the view's whole input, whose objects' entries about the field it runs.
        var whole: Whole?
        /// For a list's item, the title it takes when it has none of its own.
        var listTitle: String?

        /// The same place, for the value read there.
        func reading(_ value: AnyValue?) -> Located {
            Located(validate: validate, node: node, lookup: lookup, required: required, dependentOn: dependentOn, around: around,
                    excluded: excluded, value: value, input: value, listTitle: listTitle)
        }
    }

    /// A view's whole input, with a field's value in its place, and where the field sits in it.
    private struct Whole {
        let validate: Validator
        let value: AnyValue
        let at: Messages.Lookup
        /// The field's path from the view's root.
        let inside: [PathKey]
        /// What is kept of the input, where the field's value is the one the view holds.
        let judged: View.Judged?
    }

    /// What a handle describes: its node, in a view resolved, and where its field stands.
    private struct Described {
        let node: AnyValue?
        let required: Bool
        let excluded: Bool
        /// The field's value in a view, as the rules read it.
        let value: AnyValue?
        /// Whether an object the field sits in is read only.
        var readOnly = false
    }

    /// How often defaults are read again under what they gave. Two that depend on each other never settle.
    private static let maxStartingRounds = 10

    /// How many field handles a handle keeps for the paths asked of it.
    private static let maxFieldHandles = 4096

    private let store: Store
    private let instanceOptions: SchemasOptions
    /// The schema's key, such as `signUp`.
    public let key: String
    private let steps: [Paths.Step]
    /// The field's path in its schema, such as `address.city` or `items[].name`, or empty for the schema.
    public var path: String {
        // Built when first read, since a view's field handles are made again for every input.
        if let text = lock.locked({ pathText }) { return text }
        let text = Paths.format(steps)
        lock.locked { pathText = text }
        return text
    }
    private var pathText: String?
    private let handleOptions: HandleOptions?
    private let parsedChecks: ParsedChecks
    private let formMessages: [String: [IssueCode: Message]]
    private let view: View?
    private let lock = NSLock()
    private var handles: [String: SchemaHandle] = [:]
    /// The handle the fields are asked from, or nil for that handle itself. It holds them, so they do not hold it.
    private weak var base: SchemaHandle?
    private var memo: (version: AnyValue?, generation: Int, context: Int?, described: Described??, made: [String: Any])?
    private var compiled: (version: AnyValue?, generation: Int, located: Located)?

    init(store: Store, instanceOptions: SchemasOptions, key: String, options: HandleOptions?,
         steps: [Paths.Step] = [], formMessages: [String: [IssueCode: Message]]? = nil) {
        self.store = store
        self.instanceOptions = instanceOptions
        self.key = key
        self.handleOptions = options
        parsedChecks = ParsedChecks()
        self.steps = steps
        self.formMessages = formMessages ?? Messages.formMessages(options?.messages ?? [:], nested: options?.nestedMessages ?? [:])
        self.view = nil
    }

    private init(_ parent: SchemaHandle, steps: [Paths.Step], view: View?, base: SchemaHandle? = nil) {
        self.base = base
        store = parent.store
        instanceOptions = parent.instanceOptions
        key = parent.key
        handleOptions = parent.handleOptions
        parsedChecks = parent.parsedChecks
        formMessages = parent.formMessages
        self.steps = steps
        self.view = view
    }

    /// Its own key in the object it sits in, such as `city`, or empty for the schema itself.
    public var name: String { steps.last?.part ?? "" }

    // MARK: Validation

    /// Validates a value with the rules and the checks in code that answer at once. A check that
    /// answers later reports `refineError` here, so validate with `await` where the handle has one.
    public func validate(_ value: AnyValue, context: Context? = nil) -> SchemaResult {
        validated(value, context)
    }

    /// Validates a field that is absent, as form libraries' field validators do: it fails only if the
    /// object around it requires it.
    public func validate(_ value: AnyValue?, context: Context? = nil) -> SchemaResult {
        validated(value, context)
    }

    /// Validates a value, waiting for every check in code. Cancelling the task cancels the checks.
    public func validate(_ value: AnyValue, context: Context? = nil) async throws -> SchemaResult {
        try await validatedLater(value, context)
    }

    /// Validates a field that is absent, waiting for every check in code.
    public func validate(_ value: AnyValue?, context: Context? = nil) async throws -> SchemaResult {
        try await validatedLater(value, context)
    }

    /// Validates anything `Encodable`, such as a request's `Codable` struct. Optional
    /// properties that are nil are left out, so they count as absent.
    public func validate<T: Encodable>(_ value: T, context: Context? = nil) -> SchemaResult {
        validated(encoded(value), context)
    }

    /// Validates anything `Encodable`, waiting for every check in code.
    public func validate<T: Encodable>(_ value: T, context: Context? = nil) async throws -> SchemaResult {
        try await validatedLater(encoded(value), context)
    }

    /// Whether a value passes the rules and the checks in code that answer at once.
    public func isValid(_ value: AnyValue, context: Context? = nil) -> Bool {
        validated(value, context).isValid
    }

    /// Whether a field that can be absent passes, as `validate` judges it.
    public func isValid(_ value: AnyValue?, context: Context? = nil) -> Bool {
        validated(value, context).isValid
    }

    /// Whether anything `Encodable` passes, as `validate` judges it.
    public func isValid<T: Encodable>(_ value: T, context: Context? = nil) -> Bool {
        validated(encoded(value), context).isValid
    }

    /// Whether a value passes, waiting for every check in code, as the asynchronous `validate` does.
    public func isValid(_ value: AnyValue, context: Context? = nil) async throws -> Bool {
        try await validatedLater(value, context).isValid
    }

    /// Whether a field that can be absent passes, waiting for every check in code.
    public func isValid(_ value: AnyValue?, context: Context? = nil) async throws -> Bool {
        try await validatedLater(value, context).isValid
    }

    /// Whether anything `Encodable` passes, waiting for every check in code.
    public func isValid<T: Encodable>(_ value: T, context: Context? = nil) async throws -> Bool {
        try await validatedLater(encoded(value), context).isValid
    }

    /// Parses, waiting for every check in code, as the asynchronous `validate` does.
    @discardableResult
    public func parse(_ value: AnyValue, context: Context? = nil) async throws -> AnyValue? {
        try await parsedLater(value, context)
    }

    /// Parses anything `Encodable`, waiting for every check in code.
    @discardableResult
    public func parse<T: Encodable>(_ value: T, context: Context? = nil) async throws -> AnyValue? {
        try await parsedLater(encoded(value), context)
    }

    /// Validates, waiting for every check in code, then decodes the value the rules read into a type of your own.
    public func parse<Input: Encodable, Output: Decodable>(_ value: Input, as type: Output.Type, context: Context? = nil) async throws -> Output {
        let read = try await parsedLater(encoded(value), context) ?? .null
        return try JSONDecoder().decode(Output.self, from: JSONEncoder().encode(read))
    }

    /// What `validate` answers with, or a `SchemaError` with the issues found: the value as
    /// the rules read it, which is nothing for a field that is not there.
    @discardableResult
    public func parse(_ value: AnyValue, context: Context? = nil) throws -> AnyValue? {
        try parsed(value, context)
    }

    /// Parses anything `Encodable`, as `validate` judges it.
    @discardableResult
    public func parse<T: Encodable>(_ value: T, context: Context? = nil) throws -> AnyValue? {
        try parsed(encoded(value), context)
    }

    /// Validates, then decodes the value the rules read, never the one given, into a type of your own:
    /// a field left blank is not in it, and trimmed text is trimmed. Throws a `SchemaError`
    /// with the issues, or a `DecodingError` when the value does not fit the type.
    public func parse<Input: Encodable, Output: Decodable>(_ value: Input, as type: Output.Type, context: Context? = nil) throws -> Output {
        let read = try parsed(encoded(value), context) ?? .null
        return try JSONDecoder().decode(Output.self, from: JSONEncoder().encode(read))
    }

    private func validated(_ value: AnyValue?, _ context: Context?) -> SchemaResult {
        // The rules run in the schema's evaluation, and checks in code after it.
        let (run, located, read) = answered(context, value)
        guard let located else { return SchemaResult(value: value, issues: run.issues) }
        let checks = self.checks()
        if checks.isEmpty { return SchemaResult(value: run.issues.isEmpty ? read : value, issues: run.issues) }
        return runChecks(read, given: context, run: run, located: located, checks: checks)
    }

    private func validatedLater(_ value: AnyValue?, _ context: Context?) async throws -> SchemaResult {
        let (run, located, read) = answered(context, value)
        guard let located else { return SchemaResult(value: value, issues: run.issues) }
        let checks = self.checks()
        if checks.isEmpty { return SchemaResult(value: run.issues.isEmpty ? read : value, issues: run.issues) }
        return try await runChecksAsync(read, given: context, run: run, located: located, checks: checks)
    }

    private func parsedLater(_ value: AnyValue?, _ context: Context?) async throws -> AnyValue? {
        let result = try await validatedLater(value, context)
        if !result.isValid { throw SchemaError(schema: key, issues: result.issues) }
        return result.value
    }

    private func parsed(_ value: AnyValue?, _ context: Context?) throws -> AnyValue? {
        let result = validated(value, context)
        if !result.isValid { throw SchemaError(schema: key, issues: result.issues) }
        return result.value
    }

    private func encoded<T: Encodable>(_ value: T) -> AnyValue {
        // A value JSON cannot hold fails as a value of no type, as JavaScript names a class instance.
        (try? JSON.encode(value)) ?? .null
    }

    /// The context a call evaluates with: a view's, with one given to the call merged over it.
    private func contextFor(_ given: Context?) -> Context? {
        guard let own = view?.context else { return given }
        return own.merging(given ?? [:]) { _, new in new }
    }

    private func newRun(_ context: Context, _ match: @escaping Matcher, _ read: @escaping Reader, halt: Halt? = nil, readsInput: Bool? = nil) -> Run {
        newRun(MessageInfo { context }, match, read, halt: halt, readsInput: readsInput)
    }

    private func newRun(_ info: MessageInfo, _ match: @escaping Matcher, _ read: @escaping Reader, halt: Halt? = nil, readsInput: Bool? = nil) -> Run {
        let memo = MatchMemo()
        let reading = readsInput ?? store.readsInput(key) ? Reading(Adjust(match: match, memo: memo), store) : nil
        let run = Run(schema: key, sources: Messages.Sources(form: formMessages, app: instanceOptions.messages, info: info),
                      translate: instanceOptions.translate, match: match, read: read, halt: halt, reading: reading, matches: memo)
        let api = store.api
        run.unsupported = { api.findUnsupportedCondition($0, readers: ["input": { _ in nil }]) }
        return run
    }

    /// Runs the body with a run in a read of the schema, so modules' `beforeEvaluation` sees it
    /// and its conditions read the context they leave, for what answers nothing on its own.
    private func evaluated<T>(_ given: Context?, _ body: (Run) -> T) -> T {
        store.read(key, context: contextFor(given)) { context, match, read in body(newRun(context, match, read)) }
    }

    /// Validates a value against the schema's rules in the schema's evaluation, as an answer, so
    /// modules see the validation through every phase and observers count it, and answers from
    /// what comes back: `valid` drops the rules' issues, and an evaluation that failed, or
    /// `invalid` with no issue to show, fails the value closed with one `refineError` at the
    /// root, worded through the application's translate, since no value can be shown to meet
    /// rules that could not be read. `read` is the value as the rules judged it, which is what a
    /// valid one answers with: a field that does not apply is never judged, so it is never handed on either.
    private func answered(_ given: Context?, _ value: AnyValue?) -> (run: Run, located: Located?, read: AnyValue?) {
        var run: Run?
        var located: Located?
        var read = value
        // The schema is resolved once per validation, and its hash taken from it.
        let root = store.root(key)
        let evaluation = store.evaluate(key, context: contextFor(given), reads: root?.reads ?? false) { info, match, reader, halt in
            let current = newRun(info, match, reader, halt: halt, readsInput: root?.readsInput ?? false)
            run = current
            if root?.refers == true, Engine.needsLargeStack(value) || Engine.needsLargeStack(view?.values) {
                var made: (Located?, AnyValue?) = (nil, value)
                Engine.onLargeStack { made = self.judge(value, current, root) }
                (located, read) = made
            } else {
                (located, read) = judge(value, current, root)
            }
            return Self.answer(current, root)
        }
        switch evaluation.reason.rawValue {
        case "valid":
            run?.issues.removeAll()
        case "error":
            return (closedRun(given, run), nil, value)
        default:
            if run?.issues.isEmpty != false { return (closedRun(given, run), nil, value) }
        }
        return (run!, located, read)
    }

    /// Applies the rules, and answers where the field sits and the value as they judged it.
    private func judge(_ value: AnyValue?, _ run: Run, _ root: Store.Root?) -> (Located?, AnyValue?) {
        guard let located = applyRules(value, run, root) else { return (nil, value) }
        var read = located.value
        if let reading = run.reading, let found = located.value { read = reading.settled(located.node, found) ?? found }
        return (located, read)
    }

    /// A run with one `refineError` at the root, for a value failed closed, worded as any other issue.
    private func closedRun(_ given: Context?, _ failed: Run?) -> Run {
        let run = failed.map { Run(schema: key, sources: $0.sources, translate: $0.translate, match: $0.match) }
            ?? newRun(contextFor(given) ?? [:], { _, _ in false }, { _ in nil })
        Engine.report(run, Position(path: [], lookup: Messages.Lookup(mpath: [], scopes: [])), .refineError, [:])
        Engine.translate(run)
        return run
    }

    /// What a validation of the schema's rules answers for modules: its reason, and each issue by
    /// its path, its code, the key of the `issues` entry that reported it and its mutation, never a
    /// value or a message. A valid answer is shared.
    private static func answer(_ run: Run, _ root: Store.Root?) -> PackageAnswer {
        guard let root else {
            return PackageAnswer(reason: "schema_not_found", details: details(run, hash: nil))
        }
        if run.issues.isEmpty { return PackageAnswer(reason: "valid", details: root.valid) }
        return PackageAnswer(reason: "invalid", details: details(run, hash: JSON.string(root.node["hash"])))
    }

    private static func details(_ run: Run, hash: String?) -> AnyValue {
        var issues: [AnyValue] = []
        issues.reserveCapacity(run.issues.count)
        for issue in run.issues {
            var item: Node = ["path": .array(issue.path.map(\.value)), "code": .string(issue.code.rawValue)]
            // An entry's key tells apart entries that report at one path. It is authored text, never a value.
            if issue.code == .refine, case .string(let refine)? = issue.params["refine"] { item["refine"] = .string(refine) }
            if let mutation = issue.mutation { item["mutation"] = .string(mutation) }
            issues.append(.object(item))
        }
        var details: Node = ["valid": .bool(issues.isEmpty), "issues": .array(issues)]
        if let hash { details["hash"] = .string(hash) }
        return .object(details)
    }

    /// A value read outside a view: as a field, which can be absent, or as a schema's own value or a list's item.
    private func readAlone(_ node: AnyValue, _ value: AnyValue?, _ reading: Reading) -> AnyValue? {
        guard let value else { return nil }
        let last = steps.last
        if last != nil, !(last == .items), !isIndex(last!) {
            let wrapped = reading.read(.object(["properties": .object(["field": node])]), .object(["field": value]))
            return wrapped.map { JSON.object($0)?["field"] } ?? value
        }
        return reading.read(node, value) ?? value
    }

    private func isIndex(_ step: Paths.Step) -> Bool {
        if case .index = step { return true }
        return false
    }

    /// A view's values as the rules read them, from the handle `withInput` was called on.
    private func readView(_ root: AnyValue, _ values: AnyValue?, _ reading: Reading) -> AnyValue? {
        guard let values, let view else { return values }
        let start = view.from == 0 ? root : Store.locate(store, root, Array(steps[..<view.from]))?.node
        return start.flatMap { reading.read($0, values) } ?? values
    }

    /// A view's values as its rules read them, once for all its handles. With `own`, for this call alone.
    private func valuesOf(_ view: View, _ root: AnyValue, _ adjust: Adjust, own: Bool = false) -> AnyValue? {
        guard store.readsInput(key) else { return view.values }
        let make = { [self] in readView(root, view.values, Reading(adjust, store)) }
        if own { return make() }
        return view.read(store.stamp(key), store.generation, store.changes, make)
    }

    /// How a handle outside a view walks: with the mutations that always apply, for a schema that has any.
    private func plainWalk(_ match: Matcher? = nil) -> Store.Walk? {
        // The mutations whose conditions read no input, answered by the schema's evaluation, or those that
        // always apply where nothing answers.
        if let match, store.contextMutates(key) {
            return Store.Walk(value: nil, from: 0, adjust: Adjust(match: Views.contextOnly(match)), open: true)
        }
        return store.alwaysChanges(key) ? Store.Walk(value: nil, from: 0, adjust: .always, open: true) : nil
    }

    /// Where this handle's field sits in its schema, or nil when the datafile lacks it. In a view, the
    /// fields around it read the view's values, with the value being validated in the field's place.
    private func locate(_ value: AnyValue?, _ run: Run, _ root: Store.Root?) -> Located? {
        guard let root else { return nil }
        if steps.isEmpty, view == nil {
            let read = run.reading.map { readAlone(root.entry, value, $0) } ?? value
            return Located(validate: root.validate, node: root.entry, lookup: Messages.Lookup(mpath: [], scopes: []), required: false,
                           dependentOn: nil, around: nil, excluded: false, value: read, input: read)
        }
        guard let view else {
            // A field's node is kept until its schema, or the datafile, changes, unless a mutation reads the
            // context, which each validation can be given its own.
            let kept = !store.contextMutates(key)
            let version = root.version
            let generation = store.generation
            // Outside a view the value is read alone, as a field when it is one.
            let read = { (located: Located) in located.reading(run.reading.map { self.readAlone(located.node, value, $0) } ?? value) }
            if kept, let compiled = lock.locked({ compiled }), compiled.version == version, compiled.generation == generation {
                return read(compiled.located)
            }
            let walk = plainWalk(run.match)
            guard let field = Store.locate(store, root.entry, steps, walk: walk) else { return nil }
            var located = Located(
                validate: steps.isEmpty ? root.validate : store.validator(field.node),
                node: field.node, lookup: Messages.Lookup(mpath: field.mpath, scopes: field.scopes), required: field.required,
                dependentOn: field.dependentOn, around: field.around, excluded: field.excluded, value: nil, input: nil
            )
            located.listTitle = listTitle(root.entry, steps, walk: walk)
            if kept { lock.locked { compiled = (version, generation, located) } }
            return read(located)
        }
        let reading = run.reading
        let inside = Array(steps[view.from...])
        let placeable = Views.canPlace(view.values, steps[view.from...])
        // A path longer than any form's is not written into the values, so the field is judged beside them.
        let place = placeable ? Views.place(view.values, steps[view.from...], value) : view.values
        // A path that names one place in a view has been read there. Any other is read alone.
        let placed = placeable && inside.allSatisfy { if case .key = $0 { return true } else if case .index = $0 { return true } else { return false } }
        let holdsEntries = placed && !inside.isEmpty && store.holdsEntries(key)
        // Reading the input and judging its entries cost as much as the whole form, so the fields that hold the
        // view's values share them. A field's own list or object is handed on to the caller, so it is read for itself.
        var judged: View.Judged?
        if reading != nil || holdsEntries, Views.unchanged(view.values, place), value.map(JSON.isPrimitive) ?? true {
            judged = view.judged(store.generation, store.changes, run.sources.info.context) {
                reading.map { readView(root.entry, place, $0) ?? place } ?? place
            }
        }
        let values = judged.map(\.values) ?? reading.map { readView(root.entry, place, $0) ?? place } ?? place
        let walk = Store.Walk(value: values, from: view.from, adjust: Adjust(match: run.match))
        guard let field = Store.locate(store, root.entry, steps, walk: walk) else { return nil }
        var read = value
        if let reading, let value { read = placed ? field.value : readAlone(field.node, value, reading) }
        else if reading != nil { read = placed ? field.value : nil }
        // An optional object the input does not hold, or that holds no values once read, asks for none of
        // its fields, as validating the whole input does not.
        let required = field.required && !(placed && inside.count > 1 && field.around == nil)
        var located = Located(validate: store.validator(field.node), node: field.node,
                              lookup: Messages.Lookup(mpath: field.mpath, scopes: field.scopes), required: required,
                              dependentOn: field.dependentOn, around: field.around, excluded: field.excluded, value: read,
                              input: inRootView ? values : read)
        located.listTitle = listTitle(root.entry, steps, walk: walk)
        // The entries of the objects around a field judge the view's whole input, as validating it would.
        if holdsEntries {
            typealias Start = (validate: Validator, mpath: [String], scopes: [Messages.Scope])
            let start: Start? = view.from == 0 ? (root.validate, [], [])
                : Store.locate(store, root.entry, Array(steps[..<view.from])).map { (store.validator($0.node), $0.mpath, $0.scopes) }
            if let start {
                let path = inside.map { step -> PathKey in
                    if case .index(let index) = step { return .index(index) }
                    return .key(step.part)
                }
                located.whole = Whole(validate: start.validate, value: values ?? .null,
                                      at: Messages.Lookup(mpath: start.mpath, scopes: start.scopes), inside: path, judged: judged)
            }
        }
        return located
    }

    /// The title an item without one of its own takes: its list's, or the nearest list's with one where
    /// lists nest.
    private func listTitle(_ node: AnyValue, _ steps: [Paths.Step], mpath: [String] = [], scopes: [Messages.Scope] = [], walk: Store.Walk?) -> String? {
        if steps.count > Paths.maxSteps { return nil }
        for end in stride(from: steps.count - 1, through: 0, by: -1) {
            switch steps[end] {
            case .index, .items: break
            default: return nil
            }
            let list = Store.locate(store, node, Array(steps[..<end]), mpath: mpath, scopes: scopes, walk: walk)
            if let title = list.flatMap({ Engine.title($0.node, store) }) { return title }
        }
        return nil
    }

    /// The key of the open object's value that steps lead to, which its issues carry, and nil elsewhere.
    private static func openKey(_ steps: [Paths.Step], _ mpath: [String]) -> String? {
        if case .key(let key)? = steps.last, mpath.last == "*" { return key }
        return nil
    }

    private func applyRules(_ value: AnyValue?, _ run: Run, _ root: Store.Root?) -> Located? {
        guard let located = locate(value, run, root) else {
            // A field the schema lacks is not a schema the datafile lacks.
            if root == nil { store.reportMissing(key) }
            var params: [String: AnyValue] = ["schema": .string(key)]
            if !steps.isEmpty { params["field"] = .string(path) }
            Engine.report(run, Position(path: [], lookup: Messages.Lookup(mpath: [], scopes: [])), .schemaNotFound, params)
            Engine.translate(run)
            return nil
        }
        if located.excluded {
            // Whatever it holds, what does not apply is not judged.
        } else if located.value == nil && !steps.isEmpty {
            // A field validated alone, as form libraries' field validators do, is absent, and fails only if required.
            if located.required {
                // A key an open object requires is worded by its own key, as validating the whole value words
                // it, while its value's rules are worded by `*`.
                let at = Self.openKey(steps, located.lookup.mpath) != nil
                    ? Engine.missingField([], Array(located.lookup.mpath.dropLast()) + [name], located.lookup.scopes, nil, store)
                    : Engine.missingField([], located.lookup.mpath, located.lookup.scopes, located.node, store)
                Engine.report(run, at, .required, Engine.missingParams(name, located.dependentOn))
            }
        } else if let read = located.value {
            // A value of an open object carries its key in its issues, as validating the whole value does.
            let position = Position(path: [], lookup: located.lookup, around: located.around)
            position.openKey = Self.openKey(steps, located.lookup.mpath)
            position.listTitle = located.listTitle
            located.validate(read, run, position)
        }
        if !located.excluded, let whole = located.whole { entriesAround(whole, run) }
        // Last, once mutations have named their issues.
        Engine.translate(run)
        return located
    }

    /// The issues a field's own node cannot report: those the entries of the objects around it report about
    /// the field, or a field inside it, judged on the view's whole input. Their paths start at the field.
    private func entriesAround(_ whole: Whole, _ run: Run) {
        // Every field of a form asks for the same input, so where its entries report is found once, and
        // only the fields they report about word them.
        if let judged = whole.judged {
            let entries = judged.entries {
                let found = Paths.Tree()
                let collect = run.entriesRun()
                collect.collected = found
                whole.validate(whole.value, collect, Position(path: [], lookup: whole.at))
                return found
            }
            guard entries.reaches(whole.inside) else { return }
        }
        let around = run.entriesRun()
        around.entriesAbove = whole.inside.count
        whole.validate(whole.value, around, Position(path: [], lookup: whole.at))
        for issue in around.issues where issue.code == .refine && Paths.isAtOrInside(issue.path, whole.inside) {
            run.issues.append(SchemaIssue(message: issue.message, path: Array(issue.path.dropFirst(whole.inside.count)), code: issue.code,
                                          params: issue.params, schema: issue.schema, mutation: issue.mutation))
            run.failed = true
        }
    }

    /// Whether a source's step reaches a handle's: `[]` every index, `*` every key.
    private static func reaches(_ step: Paths.Step, _ own: Paths.Step) -> Bool {
        switch (step, own) {
        case (.items, .items), (.items, .index): return true
        case (.values, .values), (.values, .key): return true
        case (.key(let a), .key(let b)): return a == b
        case (.index(let a), .index(let b)): return a == b
        default: return false
        }
    }

    /// Whether steps lead to, around or inside what others do, where `[]` is every index and `*` every key.
    private static func meets(_ steps: [Paths.Step], _ others: [Paths.Step]) -> Bool {
        zip(steps, others).allSatisfy { reaches($0, $1) || reaches($1, $0) }
    }

    /// Whether this is a field's handle in a view taken at the schema's root, whose values are the whole input.
    private var inRootView: Bool { !steps.isEmpty && view?.from == 0 }

    /// The checks in code this handle runs, its sources' lookups first, then its refinements, its own or a field's share.
    private func checks() -> [Check] {
        guard let options = handleOptions else { return [] }
        var checks: [Check] = []
        func add(_ key: String, _ message: String?, _ kind: CheckKind, _ path: String, _ reads: [String], _ run: CheckRunner) {
            let ownerSteps = Paths.parse(path)
            let parsedReads = reads.map(Paths.parse)
            if steps.isEmpty {
                checks.append(Check(key: key, path: path, message: message, kind: kind, steps: ownerSteps, reads: parsedReads, run: run))
                return
            }
            // A field's handle carries the checks at or inside it. One that reads other fields needs the
            // whole input, which only a view from the schema's root holds, unless it reads only inside
            // the field, where the issues it is matched against are.
            let whole = inRootView
            if ownerSteps.count < steps.count { return }
            if !whole && !parsedReads.allSatisfy({ $0.starts(with: steps) }) { return }
            guard zip(ownerSteps, steps).allSatisfy({ Self.reaches($0, $1) }) else { return }
            let relative = whole ? parsedReads : parsedReads.map { Array($0.dropFirst(steps.count)) }
            checks.append(Check(key: key, path: path, message: message, kind: kind, steps: Array(ownerSteps.dropFirst(steps.count)), reads: relative, run: run))
        }
        for source in options.optionSources {
            if let lookup = source.lookup { add(source.key, source.message, .lookup, source.path, source.reads, .lookup(lookup)) }
        }
        for refinement in options.refine {
            add(refinement.key, refinement.message, .refine, refinement.path, refinement.reads, .refine(refinement.check))
        }
        return checks
    }

    /// Whether a field is one the value's rules have now, under the mutations that match, so none of a variant
    /// the context does not offer asks an API, as none behind a rule issue does.
    private func applies(_ located: Located, _ run: Run) -> ([PathKey]) -> Bool {
        let walk = Store.Walk(value: located.value, from: 0, adjust: Adjust(match: run.match, memo: run.matches))
        return { [store] path in
            if path.isEmpty { return true }
            guard let field = Store.locate(store, located.node, Paths.steps(path), mpath: located.lookup.mpath, scopes: located.lookup.scopes, walk: walk) else { return false }
            return !field.excluded
        }
    }

    /// The concrete paths a check's steps reach in a value, with the value at each.
    private static func expand(_ value: AnyValue?, _ steps: ArraySlice<Paths.Step>, _ path: [PathKey], into found: inout [([PathKey], AnyValue)]) {
        guard let value else { return }
        guard let step = steps.first else {
            found.append((path, value))
            return
        }
        let rest = steps.dropFirst()
        switch step {
        case .items:
            for (index, item) in (JSON.array(value) ?? []).enumerated() { expand(item, rest, path + [.index(index)], into: &found) }
        case .values:
            let object = JSON.object(value) ?? [:]
            for key in JSON.sorted(object.keys) { expand(object[key], rest, path + [.key(key)], into: &found) }
        case .index(let index):
            if let list = JSON.array(value), index < list.count { expand(list[index], rest, path + [.index(index)], into: &found) }
        case .key(let key):
            if let child = JSON.object(value)?[key] { expand(child, rest, path + [.key(key)], into: &found) }
        }
    }

    /// Whether a lookup found a choice: anything but nil, `null` and `false`.
    private static func found(_ answer: AnyValue?) -> Bool {
        guard let answer else { return false }
        return answer != .null && answer != .bool(false)
    }

    /// Runs the checks that answer at once, and reports the ones that answer later as unanswered.
    private func runChecks(_ read: AnyValue?, given: Context?, run: Run, located: Located, checks: [Check]) -> SchemaResult {
        let ruleIssues = run.issues
        let (info, readIssues) = checkInput(located, given: given, run: run, checks: checks)
        let refused = Self.tree(ruleIssues)
        var slots: [[SchemaIssue]] = []
        // Checks on one place run in the order given, lookups first, and stop at the first that fails.
        var failed = Set<String>()
        let applies = applies(located, run)
        for check in checks {
            // An issue in a field the check reads holds back every target.
            if check.reads.contains(where: { read in readIssues.contains { Paths.matches($0.path, read) } }) { continue }
            var targets: [([PathKey], AnyValue)] = []
            // A check sees what the rules do, so none runs for a field that is excluded or blank.
            if !located.excluded { Self.expand(located.value, check.steps[...], [], into: &targets) }
            for target in targets where !refused.reaches(target.0) && applies(target.0) {
                let place = Self.place(target.0)
                if failed.contains(place) { continue }
                slots.append([])
                let slot = slots.count - 1
                switch check.run {
                case .refine(.sync(let test)):
                    let answer: CheckAnswer?
                    do { answer = try test(target.1, info) } catch { answer = nil; store.checkFailed(key, check: check.key, path: check.path, error) }
                    switch answer {
                    case .pass?: break
                    case .fail(let params)?:
                        failed.insert(place)
                        if params.values.allSatisfy(Self.isJSON) {
                            slots[slot] = report(run, located, .refine, check, target.0, given: params)
                        } else {
                            store.checkFailed(key, check: check.key, path: check.path, CheckFailure("A check's params hold a value that is not JSON."))
                            slots[slot] = report(run, located, .refineError, check, target.0)
                        }
                    case nil:
                        failed.insert(place)
                        slots[slot] = report(run, located, .refineError, check, target.0)
                    }
                case .lookup(.sync(let lookup)):
                    let answer: AnyValue??
                    do { answer = .some(try lookup(target.1, info)) } catch { answer = nil; store.checkFailed(key, check: check.key, path: check.path, error) }
                    if let answer {
                        if !Self.found(answer) {
                            failed.insert(place)
                            slots[slot] = report(run, located, .enum, check, target.0)
                        }
                    } else {
                        failed.insert(place)
                        slots[slot] = report(run, located, .refineError, check, target.0)
                    }
                case .refine(.async), .lookup(.async):
                    // A check that answers later cannot be waited for here.
                    failed.insert(place)
                    slots[slot] = report(run, located, .refineError, check, target.0)
                }
            }
        }
        let issues = ruleIssues + slots.flatMap { $0 }
        return SchemaResult(value: issues.isEmpty ? read : located.value, issues: issues)
    }

    private func runChecksAsync(_ read: AnyValue?, given: Context?, run: Run, located: Located, checks: [Check]) async throws -> SchemaResult {
        // An already cancelled task calls no check that can answer later.
        try Task.checkCancellation()
        let ruleIssues = run.issues
        let (info, readIssues) = checkInput(located, given: given, run: run, checks: checks)
        let refused = Self.tree(ruleIssues)
        // Each check's issues keep their place, whatever order answers arrive in.
        var jobs: [(Check, ([PathKey], AnyValue))] = []
        let applies = applies(located, run)
        for check in checks {
            if check.reads.contains(where: { read in readIssues.contains { Paths.matches($0.path, read) } }) { continue }
            var targets: [([PathKey], AnyValue)] = []
            if !located.excluded { Self.expand(located.value, check.steps[...], [], into: &targets) }
            for target in targets where !refused.reaches(target.0) && applies(target.0) { jobs.append((check, target)) }
        }
        typealias Outcome = CheckOutcome
        // The places the jobs reach, each with its jobs in the order given: a place runs them one after
        // another and stops at the first that fails, and places run side by side.
        var places: [String: [Int]] = [:]
        var order: [String] = []
        for (index, job) in jobs.enumerated() {
            let place = Self.place(job.1.0)
            if places[place] == nil { order.append(place) }
            places[place, default: []].append(index)
        }
        let outcomes = try await withThrowingTaskGroup(of: [(Int, Outcome)].self) { group -> [Outcome] in
            for place in order {
                let indexes = places[place] ?? []
                // What each job runs, copied so the task holds no variable.
                let work = indexes.map { (index: $0, check: jobs[$0].0, target: jobs[$0].1) }
                group.addTask {
                    var done: [(Int, Outcome)] = []
                    for (index, check, target) in work {
                        let runner = check.run
                        let outcome: Outcome
                        do {
                            switch runner {
                            case .refine(.sync(let test)): outcome = try Self.settled(try test(target.1, info))
                            case .refine(.async(let test)): outcome = try Self.settled(try await test(target.1, info))
                            case .lookup(.sync(let lookup)): outcome = Self.found(try lookup(target.1, info)) ? .passed : .failed([:])
                            case .lookup(.async(let lookup)): outcome = Self.found(try await lookup(target.1, info)) ? .passed : .failed([:])
                            }
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            outcome = .error(String(describing: error))
                        }
                        done.append((index, outcome))
                        if case .passed = outcome { continue }
                        break
                    }
                    return done
                }
            }
            var outcomes = [Outcome](repeating: .skipped, count: jobs.count)
            for try await done in group { for (index, outcome) in done { outcomes[index] = outcome } }
            return outcomes
        }
        try Task.checkCancellation()
        var issues = ruleIssues
        for (index, outcome) in outcomes.enumerated() {
            let (check, target) = jobs[index]
            let code: IssueCode
            var given: [String: AnyValue] = [:]
            switch outcome {
            case .passed, .skipped: continue
            case .failed(let params):
                code = check.kind == .refine ? .refine : .enum
                given = params
            case .error(let text):
                // Said once per schema and check, in the order of the checks, whichever answered first.
                store.checkFailed(key, check: check.key, path: check.path, CheckFailure(text))
                code = .refineError
            }
            issues += report(run, located, code, check, target.0, given: given)
        }
        return SchemaResult(value: issues.isEmpty ? read : located.value, issues: issues)
    }

    /// What a check answered, in the terms the issues are made from.
    private enum CheckOutcome: Sendable { case passed, failed([String: AnyValue]), error(String), skipped }

    private static func settled(_ answer: CheckAnswer) throws -> CheckOutcome {
        switch answer {
        case .pass: return .passed
        case .fail(let params):
            // Params are held to JSON values, so a number JSON cannot hold fails the check closed.
            guard params.values.allSatisfy(isJSON) else { throw CheckFailure("A check's params hold a value that is not JSON.") }
            return .failed(params)
        }
    }

    private static func isJSON(_ value: AnyValue) -> Bool {
        switch value {
        case .double(let number): return number.isFinite
        case .array(let items): return items.allSatisfy(isJSON)
        case .object(let object): return object.values.allSatisfy(isJSON)
        default: return true
        }
    }

    /// Where a check's target sits, so the checks on one place run in order.
    private static func place(_ path: [PathKey]) -> String {
        path.map { step -> String in
            switch step {
            case .key(let key): return "k" + key
            case .index(let index): return "i\(index)"
            }
        }.joined(separator: "\u{0}")
    }

    /// What checks see: in a view from the root, a field's checks see the whole input with the value in
    /// its place, as they would validating the schema, and the issues of the fields they read hold them back.
    private func checkInput(_ located: Located, given: Context?, run: Run, checks: [Check]) -> (CheckInfo, [SchemaIssue]) {
        let context = run.sources.info.context
        let info = CheckInfo(input: located.input, context: context)
        // Judging the whole input is only for the checks that read other fields.
        guard inRootView, checks.contains(where: { !$0.reads.isEmpty }) else { return (info, run.issues) }
        return (info, rootRuleIssues(located.input, given))
    }

    /// The paths of the rules' issues, since one at or inside a check's target holds it back.
    private static func tree(_ ruleIssues: [SchemaIssue]) -> Paths.Tree {
        let tree = Paths.Tree()
        for issue in ruleIssues { tree.add(issue.path) }
        return tree
    }

    /// The schema's own rules on a whole input, untranslated, for knowing which fields have issues.
    private func rootRuleIssues(_ input: AnyValue?, _ given: Context?) -> [SchemaIssue] {
        guard let root = store.root(key), let input else { return [] }
        return evaluated(given) { base in
            let run = base.untranslated()
            let walk = { root.validate(input, run, Position(path: [], lookup: Messages.Lookup(mpath: [], scopes: []))) }
            if root.refers, Engine.needsLargeStack(input) { Engine.onLargeStack(walk) } else { walk() }
            return run.issues
        }
    }

    private func report(_ run: Run, _ located: Located, _ code: IssueCode, _ check: Check, _ path: [PathKey], given: [String: AnyValue] = [:]) -> [SchemaIssue] {
        // The field as the value's mutations leave it, as the rules' issues name it, so one a mutation adds has its title.
        let walk = Store.Walk(value: located.value, from: 0, adjust: Adjust(match: run.match, memo: run.matches))
        let checked = Paths.steps(path)
        let field = Store.locate(store, located.node, checked, mpath: located.lookup.mpath, scopes: located.lookup.scopes, walk: walk)
        var lookup = field.map { Messages.Lookup(mpath: $0.mpath, scopes: $0.scopes, title: Engine.title($0.node, store)) }
            ?? Messages.Lookup(mpath: located.lookup.mpath + path.map(\.description), scopes: located.lookup.scopes)
        // What is all indexes, or the whole value, sits in the lists the handle's own field is an item of.
        let inherited = path.allSatisfy { if case .index = $0 { return true } else { return false } } ? located.listTitle : nil
        let listTitle = self.listTitle(located.node, checked, mpath: located.lookup.mpath, scopes: located.lookup.scopes, walk: walk) ?? inherited
        if lookup.title == nil { lookup.title = listTitle }
        var params: [String: AnyValue] = [:]
        // A failure's own params fill its message, never over `refine` or `title`.
        for (name, value) in given where name != "refine" && name != "title" { params[name] = value }
        if check.kind == .refine { params["refine"] = .string(check.key) } else { params = ["optionSource": .string(check.key)] }
        let reporting = Run(schema: run.schema, sources: run.sources, translate: run.translate, match: run.match)
        let position = Position(path: path, lookup: lookup)
        if let field { position.openKey = Self.openKey(steps + checked, field.mpath) }
        Engine.report(reporting, position, code, params, own: code == .refineError ? nil : check.message)
        Engine.translate(reporting)
        return reporting.issues
    }

    // MARK: Fields

    /// The handle for one key of an object, whatever it holds, such as `a.b` or `2024`, which a path would read otherwise.
    /// For the CLI beside this library, and no public API.
    package func fieldNamed(_ key: String) -> SchemaHandle { child(key) }

    /// A key as a path writes it: as it is where a path reads it so, and quoted in brackets where not.
    /// For the CLI beside this library, and no public API.
    package static func path(forKey key: String) -> String { Paths.joinKey("", key) }

    /// The handle for a row of a list by its index, such as `field(1)`.
    public func field(_ index: Int) -> SchemaHandle {
        field(String(index))
    }

    /// The handle for a field at a path, such as `address.city`, `items[].name` or `labels.*`.
    public func field(_ path: String) -> SchemaHandle {
        handle(path) { Paths.parse(path) }
    }

    /// The handle for one of an object's fields by its key, the same handle `field`
    /// gives when the key reads as itself, and its own for a key such as `a.b`,
    /// `*` or `2024`, which a path would read otherwise.
    func child(_ key: String) -> SchemaHandle {
        if Paths.readsAsKey(key) { return field(key) }
        return handle("\u{0}" + key) { [.key(key)] }
    }

    private func handle(_ id: String, _ more: () -> [Paths.Step]) -> SchemaHandle {
        if let existing = lock.locked({ handles[id] }) { return existing }
        let next = steps + more()
        // The handle the fields are asked from keeps each by its path, so `field("rows").field(1)` is the
        // one `field("rows.1")` gives. A path too long to hold anything is not written out.
        // Asked of that handle itself, without brackets, the path is as it keeps it.
        if base == nil, !id.utf8.contains(0x5B) { return keep(id, SchemaHandle(self, steps: next, view: view, base: self)) }
        let owner = base ?? self
        let path = next.count > Paths.maxSteps ? nil : Paths.format(Array(next.dropFirst(owner.steps.count)))
        var field = path.flatMap { path in owner.lock.locked { owner.handles[path] } }
            ?? SchemaHandle(self, steps: next, view: view, base: owner)
        if let path { field = owner.keep(path, field) }
        return keep(id, field)
    }

    /// Keeps a field's handle, and answers the one kept. A long lived handle can be asked for any row a
    /// request names, so what it keeps is bounded.
    private func keep(_ id: String, _ field: SchemaHandle) -> SchemaHandle {
        if id.utf8.count > Paths.maxKeptLength { return field }
        return lock.locked {
            if let existing = handles[id] { return existing }
            if handles.count >= Self.maxFieldHandles { handles.removeAll() }
            handles[id] = field
            return field
        }
    }

    /// The same handle with an input, such as the values a form has so far: its members describe
    /// the rules with every mutation whose conditions match that input, and the context, applied
    /// at every depth. It answers for the input as it is now, so make another when a value changes
    /// rather than reusing it. One made from a view keeps that view's context, under the one given.
    public func withInput(_ input: AnyValue, context: Context? = nil) -> SchemaHandle {
        made(input, context)
    }

    /// `withInput` for anything `Encodable`, such as a request's `Codable` struct.
    public func withInput<T: Encodable>(_ input: T, context: Context? = nil) -> SchemaHandle {
        made(encoded(input), context)
    }

    private func made(_ input: AnyValue?, _ context: Context?) -> SchemaHandle {
        let own = view?.context.map { $0.merging(context ?? [:]) { _, new in new } } ?? context
        // A field of a view keeps the view's whole input, with this field's value replaced, so the mutations
        // around it still see the rest. One that names no single place starts at itself.
        if let view {
            let inside = steps[view.from...]
            let single = inside.allSatisfy { if case .key = $0 { return true } else if case .index = $0 { return true } else { return false } }
            if single, Views.canPlace(view.values, inside) {
                return SchemaHandle(self, steps: steps, view: View(values: Views.place(view.values, inside, input), context: own, from: view.from))
            }
        }
        return SchemaHandle(self, steps: steps, view: View(values: input, context: own, from: steps.count))
    }

    // MARK: What the rules describe

    /// The node this handle describes, in a view with the matching mutations applied at every depth,
    /// and whether the object it sits in requires it. With `open`, it keeps every variant, whichever
    /// one the view's values say.
    private func describe(reads: Bool, open: Bool = false) -> Described? {
        guard let root = store.resolve(key) else { return nil }
        guard let view else {
            let described = { [self, store] (match: Matcher?, read: Reader?) -> Described? in
                let walk = plainWalk(match)
                guard let field = Store.locate(store, .object(root.node), steps, walk: walk) else { return nil }
                guard reads || walk != nil else { return Described(node: field.node, required: field.required, excluded: field.excluded, value: nil, readOnly: field.readOnly) }
                return Described(node: Views.resolveTree(field.node, nil, walk?.adjust ?? .unchanged, store, read: reads ? read : nil, open: true),
                                 required: field.required, excluded: field.excluded, value: nil, readOnly: field.readOnly)
            }
            // What its keywords read, and the mutations that read the context alone, follow the context
            // around it, with no condition that reads the input matched.
            return reads || store.contextMutates(key) ? store.read(key, context: nil) { _, match, read in described(match, read) } : described(nil, nil)
        }
        // A view's mutations match in a read of the schema, with the view's context.
        return store.read(key, context: view.context) { _, match, read in
            let adjust = Adjust(match: match)
            let walk = Store.Walk(value: valuesOf(view, .object(root.node), adjust), from: view.from, adjust: adjust)
            guard let field = Store.locate(store, .object(root.node), steps, walk: walk) else { return nil }
            return Described(
                node: Views.resolveTree(field.node, field.value, adjust, store, read: reads ? read : nil, around: field.around, open: open || field.open),
                required: field.required, excluded: field.excluded, value: field.value, readOnly: field.readOnly
            )
        }
    }

    /// What a member derives from the node, kept until the datafile changes, since a field's can come from
    /// a referenced schema. A view's is kept until the context or sticky values change too, since its
    /// mutations' conditions read them, and so is that of a schema whose keywords do. `make` gets the node
    /// as the view describes it, which is worked out once and only for what reads it, so `reads`,
    /// `dependents` and `progress`, which read the schema as written, never pay for it.
    private func derive<T>(_ kind: String, otherwise: T, describes: Bool = true, _ make: (Described?) -> T) -> T {
        guard store.entry(key) != nil else { return otherwise }
        let version = store.stamp(key)
        // A datafile with the same revision still counts, so what is kept follows the store's own counter.
        let generation = store.generation
        let reads = store.readsValues(key)
        // A handle outside a view follows the context too where mutations read it alone.
        let context = view != nil || reads || store.contextMutates(key) ? store.changes : nil
        let known = lock.locked { () -> (stored: Any?, described: Described??) in
            guard let memo, memo.version == version, memo.generation == generation, memo.context == context else { return (nil, nil) }
            return (memo.made[kind], memo.described)
        }
        // Read the stored value first: a missing key cast to an optional type would succeed as nil.
        if let stored = known.stored, let made = stored as? T { return made }
        var described: Described?
        if describes {
            described = known.described ?? describe(reads: reads)
        }
        let made = make(described)
        lock.locked {
            if memo == nil || memo!.version != version || memo!.generation != generation || memo!.context != context {
                memo = (version, generation, context, nil, [:])
            }
            if describes { memo!.described = .some(described) }
            memo!.made[kind] = made
        }
        return made
    }

    /// The node as the datafile holds it, whose every mutation and issue says what its rules read.
    private func written() -> AnyValue? {
        guard let root = store.resolve(key) else { return nil }
        return Store.locate(store, .object(root.node), steps)?.node
    }

    /// The fields, relative to this handle, that its mutations' and issues' conditions read, and on the
    /// schema's handle what its checks in code and option sources say they read.
    public var reads: [String] {
        let own = derive("reads", otherwise: [], describes: false) { _ in Views.readsOf(written(), store) }
        var extra: [String] = []
        var listed = Set(own)
        for check in checkPaths() {
            for read in check.readNames where listed.insert(read).inserted { extra.append(read) }
        }
        return own + extra
    }

    /// The field each check of the schema's handle is on, and what it says it reads.
    private func checkPaths() -> [CheckPaths] {
        guard steps.isEmpty, let options = handleOptions else { return [] }
        return parsedChecks.of(options)
    }

    /// The hash the build wrote for the schema, which names the rules that answer, or nil when the
    /// datafile has no such schema. A field's handle gives its schema's.
    public var hash: String? {
        JSON.string(store.entry(key)?["hash"])
    }

    /// Text that changes whenever the same value could validate otherwise: with a datafile that changes
    /// the schema, and with the context or the sticky values its rules read. A form that validates again
    /// when it does refuses an amount typed before its limit arrived.
    public var version: String {
        guard case .string(let version)? = store.contextualVersion(key, context: view?.context) else { return store.api.getRevision() }
        return version
    }

    /// The fields, relative to this handle, whose rules read the field at `path`, so a form validates
    /// them again when it changes: where a mutation's or an issue entry's conditions read it, the fields
    /// that mutation changes and the field that entry reports at, matching now or not. A field told of
    /// what is inside it, such as a list whose items may not repeat, is one of what is inside. A row's
    /// path, such as `items.2.room`, gives that row's fields, `items.2.price`, and a key of an open
    /// object that key's.
    public func dependents(_ path: String) -> [String] {
        // No form holds a field so deep, so a path a request makes up costs nothing.
        let own = Paths.parse(path)
        if own.count > Paths.maxSteps { return [] }
        let known = derive("dependents", otherwise: Views.Dependents(), describes: false) { _ in Views.dependentsOf(written(), store) }
        let general = written().map { Store.withOpenKeys(own, $0, store) } ?? own
        let read = Views.canonicalRead(general)
        let canonical = Paths.parse(read)
        let within: (String) -> Bool = { inner in
            guard inner.hasPrefix(read), let next = inner.dropFirst(read.count).first else { return false }
            return (next == "." || next == "[") && Paths.parse(inner).starts(with: canonical)
        }
        let outside: (String) -> Bool = { !Paths.parse($0).starts(with: own) }
        let changedPath = Paths.format(own)
        func named<Targets: Collection>(_ index: [String: Targets]) -> [String] where Targets.Element == String {
            func placed(_ key: String) -> [String] {
                index[key]?.map { Views.placeDependent($0, key, own) } ?? []
            }
            var found: [String] = []
            var listed: Set<String> = []
            func append(_ list: [String], where keep: (String) -> Bool) {
                for dependent in list where keep(dependent) && listed.insert(dependent).inserted { found.append(dependent) }
            }
            append(placed(read), where: { $0 != changedPath })
            // A change inside what a rule reads changes what it reads, so what reads around this field
            // is a dependent too, the nearest first and never the whole value.
            var length = own.count - 1
            while length > 0 {
                append(placed(Views.canonicalRead(Array(general.prefix(length)))), where: outside)
                length -= 1
            }
            // A change here changes everything inside it, so what reads a field inside is a dependent
            // too, except the fields at or inside this one, which validating it covers.
            for key in JSON.sorted(index.keys.filter(within)) { append(placed(key), where: outside) }
            return found
        }
        var list = named(known.index)
        // What a check in code or an option source reads makes its field one to validate again,
        // named as the check names it. One that reads its own field across rows or keys, such as a
        // unique email, makes the fields of the others dependents. A check can name any one row or
        // key, which a schema's rules cannot, so its paths are compared by step.
        let checks = checkPaths()
        if checks.isEmpty { return list }
        let changed = list.map(Paths.parse)
        let reached = named(known.reaching).map(Paths.parse)
        // A check also waits while a field it reads, or its own, is malformed, so what changes the
        // rules there changes its answer.
        func waitsFor(_ steps: [Paths.Step]) -> Bool {
            changed.contains { $0.count >= steps.count && Self.meets(steps, $0) }
                || reached.contains { Self.meets(steps, $0) }
        }
        // Asked for every row or key at once, the field of the others is the field itself.
        let others = own.contains { $0 == .items || $0 == .values }
        var listed = Set(list)
        for check in checks {
            if listed.contains(check.field) || !(!check.steps.starts(with: own) || (others && check.field == read)) { continue }
            if check.reads.contains(where: { Self.meets($0, own) || waitsFor($0) })
                || (check.steps.count < own.count && Self.meets(check.steps, own))
                || waitsFor(check.steps) {
                listed.insert(check.field)
                list.append(check.field)
            }
        }
        return list
    }

    /// Every field required now, relative to this handle, under the mutations that match its input and
    /// context, inside the objects and rows the input holds, by dots with each row's index, and those of
    /// them without a value. It describes, and validates nothing. Without an input, the fields the value
    /// itself requires, all missing.
    public var progress: SchemaProgress {
        derive("progress", otherwise: SchemaProgress(required: [], missing: []), describes: false) { _ in
            guard let root = store.resolve(key) else { return SchemaProgress(required: [], missing: []) }
            return store.read(key, context: view?.context) { _, match, read in
                let adjust = Adjust(match: match)
                let walk = view.map { Store.Walk(value: valuesOf($0, .object(root.node), adjust), from: $0.from, adjust: adjust) }
                guard let field = Store.locate(store, .object(root.node), steps, walk: walk) else { return SchemaProgress(required: [], missing: []) }
                let value: AnyValue? = view == nil ? .object([:]) : field.value
                var progress = SchemaProgress(required: [], missing: [])
                let count = { [store = self.store] in progress = Views.progressOf(field.node, value, adjust, store, read: read) }
                // Each level of a tree takes a few frames, more than a small thread has for a deep value.
                if self.store.root(self.key)?.refers == true, Engine.needsLargeStack(value) { Engine.onLargeStack(count) } else { count() }
                return progress
            }
        }
    }

    /// Whether the field does not apply now, itself or with one it sits in: not judged, and not sent.
    public var excluded: Bool {
        derive("excluded", otherwise: false) { $0?.excluded ?? false }
    }

    /// In a view, its input as the rules read it, before validating: without fields that are excluded or
    /// blank, and with text trimmed where the schema says, such as for a draft. Nothing else changes, and
    /// the input itself never does. What `validate` answers with is this, judged too. Nothing outside a
    /// view, or for a field that is not there.
    public var payload: AnyValue? {
        derive("payload", otherwise: nil) { $0?.value }
    }

    /// The values a form starts with: each field's `default`, under what `saved` holds, such as a record
    /// someone is editing. A key the schema does not have is left out, such as the record's `id`, which
    /// would fail the form. A field saved as `null` starts empty rather than from its default. A default
    /// can follow what another field starts with, as its mutation says, so they are read again under
    /// the values they gave until they give the same. Changes nothing it is given, and checks nothing.
    public func startingValues(_ saved: AnyValue? = nil, context: Context? = nil) -> AnyValue? {
        // Nothing says which of a record's keys are the schema's before a datafile has it.
        guard store.entry(key) != nil else { return .object([:]) }
        // A record saved as null is no record, as languages without an absent value read it.
        let saved = saved == .null ? nil : saved
        let above = steps.isEmpty ? [key] : []
        func start(_ values: AnyValue?) -> AnyValue? { made(values, context).start(saved, above) }
        var values: AnyValue?
        let fill = {
            values = start(saved)
            for _ in 1..<Self.maxStartingRounds {
                let next = start(values)
                if JSON.same(next, values) { break }
                values = next
            }
        }
        // Each level of a tree takes a few frames, more than a small thread has for a deep saved record.
        if store.root(key)?.refers == true, Engine.needsLargeStack(saved) { Engine.onLargeStack(fill) } else { fill() }
        return values == nil && renderAs == .object ? .object([:]) : values
    }

    /// Whether nothing in the schema can make a field's rules depend on the value: no mutation or variant,
    /// no keyword that is read and no key that requires another.
    private var rowsAlike: Bool {
        derive("rowsAlike", otherwise: false, describes: false) { _ in
            !store.readsFormAgain(key) && !store.readsValues(key)
                && !Views.requiresByKey(store.entry(key).map { .object($0) }, store)
        }
    }

    /// What this field starts with, from its saved value or its default, or nil for neither. `above`
    /// holds the schemas it sits in, by key. One that comes back to itself, such as a tree, starts one
    /// level deep where nothing is saved, with what a default `written` in it holds left as it is, and
    /// goes no deeper than validating does where it is saved.
    private func start(_ saved: AnyValue?, _ above: [String], written: Bool = false, optional: Bool = false) -> AnyValue? {
        let references = derive("references", otherwise: []) { Views.referencesOf($0?.node, store) }
        if written || saved == nil, references.contains(where: above.contains) { return saved }
        if above.count >= Engine.maxReferenceDepth { return saved }
        let above = above + references
        let given = saved ?? annotations["default"]
        let written = written || saved == nil
        // Saved as nothing, which a form shows as an empty input, and never as the default.
        if given == .null { return nil }
        let renderAs = self.renderAs
        if renderAs == .list, case .array(let rows)? = given {
            // Where no row's rules can differ from another's, one handle describes them all.
            let alike = rowsAlike
            return .array(rows.enumerated().map { index, row in row == .null ? row : field(alike ? "0" : String(index)).start(row, above, written: written) ?? row })
        }
        if renderAs != .object || (given != nil && JSON.object(given) == nil) { return given }

        var values: Node = [:]
        // An object nothing was saved for starts only where the object around it requires it.
        let constraints = self.fieldConstraints
        func keep(_ key: String, _ value: AnyValue?, listed: Bool = true) {
            let optional = listed && !(constraints[key]?.required ?? false)
            let handle = child(key)
            // An optional object saved with no value, as a form keeps an untouched group, starts as one nothing
            // was saved for, as validating reads it as absent.
            let saved = optional && handle.readsAsNothing(value) ? nil : value
            if saved != .null, let own = handle.start(saved, above, written: written, optional: optional) { values[key] = own }
        }
        let keys = fieldKeys
        let object = JSON.object(given)
        for key in keys { keep(key, object?[key]) }
        // Any other key is one the schema allows, or one it would refuse the whole form for. Somebody added
        // it, so it stays whatever it holds.
        if let object, derive("open", otherwise: false, { Derived.allowsOtherKeys($0?.node, store) }) {
            for key in JSON.sorted(object.keys) where !keys.contains(key) { keep(key, object[key], listed: false) }
        }
        return given != nil || (!optional && !values.isEmpty) ? .object(values) : nil
    }

    /// Whether a saved value is an object that holds no value, as an untouched group does: empty, or with
    /// every value blank as reading reads it. An excluded field's value is a value, since it starts with it
    /// for when it applies.
    private func readsAsNothing(_ saved: AnyValue?) -> Bool {
        guard case .object(let object)? = saved else { return false }
        if object.isEmpty { return true }
        guard store.readsInput(key) else { return false }
        let node: AnyValue? = derive("node", otherwise: nil, describes: true) { $0?.node }
        let read = Reading(.unchanged, store, keepExcluded: true).read(node, saved!)
        if case .object(let left)? = read ?? saved { return left.isEmpty }
        return false
    }

    /// Its annotations, over those of a schema its field references.
    public var annotations: [String: AnyValue] {
        derive("annotations", otherwise: [:]) { described in
            var annotations = Derived.annotations(described?.node, store)
            // An object that is read only makes its fields read only.
            if described?.readOnly == true { annotations["readOnly"] = .bool(true) }
            return annotations
        }
    }

    /// The keys of an object's fields, in its `order`.
    var fieldKeys: [String] {
        derive("fieldKeys", otherwise: []) { Derived.fieldKeys($0?.node, store) }
    }

    /// An object's fields' handles, in its `order`, or none for any other value.
    public var fields: [SchemaHandle] { fieldKeys.map(child) }

    /// The HTML validation attributes its rules imply, with `required` from the object it sits in.
    public var constraints: FieldConstraints {
        derive("constraints", otherwise: FieldConstraints()) { Derived.constraints($0?.node, required: $0?.required ?? false, store) }
    }

    /// The schema's key when this handle is the schema itself, whose node a walk meets again by reference.
    private var top: String? { steps.isEmpty && view == nil ? key : nil }

    /// An object's fields' constraints by dot path, such as `address.city`, or none for any other value.
    public var fieldConstraints: [String: FieldConstraints] {
        derive("fieldConstraints", otherwise: [:]) { Derived.fieldConstraints($0?.node, store, top: top) }
    }

    /// The choices the field allows, in the order its rules list them, empty when it lists none.
    public var options: [SchemaOption] {
        derive("options", otherwise: []) { Derived.options($0?.node, store, top: top) }
    }

    /// An object's fields' choices by dot path, for the fields that list some.
    public var fieldOptions: [String: [SchemaOption]] {
        derive("fieldOptions", otherwise: [:]) { Derived.fieldOptions($0?.node, store, top: top) }
    }

    /// The schema's own choice for a value, or nil.
    public func option(_ value: AnyValue) -> SchemaOption? {
        options.first { JSON.same($0.value, value) }
    }

    /// What the rules say the field renders as, for choosing an input, or nil for a `oneOf` of shapes.
    public var renderAs: RenderAs? {
        derive("renderAs", otherwise: nil) { Derived.renderAs($0?.node, store, top: top) }
    }

    /// Reads names and texts in the order a browser posts them, such as the query items a server gets
    /// from a form's body, by the type of the field each name leads to, under the mutations that match
    /// in a view. A name is a path as `field` takes one, `address.city` or `items[0].name`, and `tags[]`
    /// adds an item. A name given again adds an item to a list, and takes the place of the value before
    /// for any other field. A name the schema has no field for is left out.
    public func fromFormData(_ data: [URLQueryItem], context: Context? = nil) -> AnyValue {
        // It starts from no input at its own place, whatever a view holds there, so a body reads the same
        // however it is reached. Around a field of a view, the view's input stays.
        var reading = made(nil, context).readForm(data, rows: nil)
        // Mutations can bring fields a form posts, and the variant a value chooses says how a field several
        // share reads, so it is read again under a view of what it read, until a reading comes back.
        guard store.readsFormAgain(key) else { return reading.value }
        var seen = [JSON.canonicalText(reading.value)]
        for _ in 1..<Self.maxStartingRounds {
            reading = made(reading.value, context).readForm(data, rows: reading.rows)
            let text = JSON.canonicalText(reading.value)
            if seen.contains(text) { break }
            seen.append(text)
        }
        return reading.value
    }

    /// What a form posted, read in this handle's view, whose input is the last reading: each name is found
    /// as validating walks to it, under the mutations that match the last reading and the context, in the
    /// variant it chooses. `rows` says where the last reading's rows sit.
    private func readForm(_ data: [URLQueryItem], rows: FormData.RowPlaces?) -> FormData.Reading {
        guard let view, let root = store.resolve(key) else { return FormData.Reading(value: .object([:])) }
        return store.read(key, context: view.context) { _, match, read in
            let adjust = Adjust(match: match)
            let walk = Store.Walk(value: valuesOf(view, .object(root.node), adjust), from: view.from, adjust: adjust)
            guard let field = Store.locate(store, .object(root.node), steps, walk: walk) else { return FormData.Reading(value: .object([:])) }
            return FormData.read(field.node, data, store, FormData.Walk(value: field.value, adjust: adjust, rows: rows, read: store.readsValues(key) ? read : nil))
        }
    }

    /// Reads names and texts given as pairs in the order they were posted.
    public func fromFormData(_ pairs: [(String, String)], context: Context? = nil) -> AnyValue {
        fromFormData(pairs.map { URLQueryItem(name: $0.0, value: $0.1) }, context: context)
    }

    /// Reads the raw body of a form, `application/x-www-form-urlencoded`, in the order it was posted:
    /// `+` is a space, `%41` is a byte, and text that is not UTF-8 is read as replacement characters,
    /// never an error.
    public func fromFormData(_ body: String, context: Context? = nil) -> AnyValue {
        fromFormData(FormData.pairs(body), context: context)
    }

    // MARK: Option sources

    /// The option source for this handle's field, the first whose path names it, or names the items of the list it is.
    private func source(search: Bool) -> OptionSource? {
        for source in handleOptions?.optionSources ?? [] {
            if search ? source.search == nil : source.lookup == nil { continue }
            let sourceSteps = Paths.parse(source.path)
            let exact = sourceSteps.count == steps.count
            let holder = sourceSteps.count == steps.count + 1 && sourceSteps[steps.count] == .items
            if (exact || holder) && zip(sourceSteps, steps).allSatisfy({ Self.reaches($0, $1) }) { return source }
        }
        return nil
    }

    /// Whether an option source suggests choices for this field.
    public var canSearch: Bool { source(search: true) != nil }

    /// Suggestions from the field's option source for a query, empty without a source that searches.
    public func search(_ query: String, context: Context? = nil) async throws -> [SchemaOption] {
        guard let source = source(search: true), let search = source.search else { return [] }
        let answer = try await search(query, sourceInfo(context))
        return try answer.map { item in
            guard case .object(let fields) = item else { return SchemaOption(value: item, entry: nil) }
            // An object without a `value`, such as `{ id, name }`, would vanish from the list unseen.
            guard let value = fields["value"] else {
                throw SchemaOptionSourceError(message: "The search of option source `\(source.key)` must return values, or objects with a `value`.")
            }
            return SchemaOption(value: value, entry: fields)
        }
    }

    /// The choice for a value: the schema's own, or else the one the field's option source finds, or nil.
    public func lookup(_ value: AnyValue, context: Context? = nil) async throws -> SchemaOption? {
        if let own = option(value) { return own }
        guard let source = source(search: false), let lookup = source.lookup else { return nil }
        let info = sourceInfo(context)
        let answer: AnyValue?
        switch lookup {
        case .sync(let find): answer = try find(value, info)
        case .async(let find): answer = try await find(value, info)
        }
        guard Self.found(answer) else { return nil }
        return SchemaOption(value: value, entry: JSON.object(answer))
    }

    private func sourceInfo(_ given: Context?) -> CheckInfo {
        let root = store.resolve(key)
        return store.read(key, context: contextFor(given)) { context, match, _ in
            // A context of this call's own reads the input for this call alone.
            let input = view.flatMap { view in root.flatMap { valuesOf(view, .object($0.node), Adjust(match: match), own: given != nil) } }
            return CheckInfo(input: input, context: context)
        }
    }

    // MARK: Changes

    /// Calls back when the datafile changes this handle's schema, until unsubscribed.
    public func subscribe(_ listener: @escaping @Sendable () -> Void) -> FeaturevisorUnsubscribe {
        let store = self.store
        let version = VersionBox(.string(self.version))
        // The store is the handle's own, so this works for as long as the handle lives. It calls back when
        // `version` changes: a datafile that changes the schema, or a context or sticky change its rules read.
        return store.listen { [self] in
            guard !version.update(.string(self.version)) else { return }
            listener()
        }
    }

    private final class VersionBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: AnyValue?
        init(_ value: AnyValue?) { self.value = value }
        /// Whether the version stayed, keeping the new one.
        func update(_ next: AnyValue?) -> Bool {
            lock.locked {
                defer { value = next }
                return value == next
            }
        }
    }
}

/// What a check threw, as text, since the task that ran it cannot hand the error itself on.
private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// An option source answered in a way the package cannot read, such as a search result without a `value`.
public struct SchemaOptionSourceError: Error, Sendable, CustomStringConvertible {
    public let message: String
    public var description: String { message }
}
