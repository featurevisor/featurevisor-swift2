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

        /// The same place, for the value read there.
        func reading(_ value: AnyValue?) -> Located {
            Located(validate: validate, node: node, lookup: lookup, required: required, dependentOn: dependentOn, around: around,
                    excluded: excluded, value: value, input: value)
        }
    }

    /// What a handle describes: its node, in a view resolved, and where its field stands.
    private struct Described {
        let node: AnyValue?
        let required: Bool
        let excluded: Bool
        /// The field's value in a view, as the rules read it.
        let value: AnyValue?
    }

    /// How often defaults are read again under what they gave. Two that depend on each other never settle.
    private static let maxStartingRounds = 10

    /// How many field handles a handle keeps for the paths asked of it.
    private static let maxFieldHandles = 1024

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
    private let formMessages: [String: [IssueCode: SchemaMessage]]
    private let view: View?
    private let lock = NSLock()
    private var handles: [String: SchemaHandle] = [:]
    private var memo: (version: AnyValue?, generation: Int, context: Int?, described: Described??, made: [String: Any])?
    private var compiled: (version: AnyValue?, generation: Int, located: Located)?

    init(store: Store, instanceOptions: SchemasOptions, key: String, options: HandleOptions?,
         steps: [Paths.Step] = [], formMessages: [String: [IssueCode: SchemaMessage]]? = nil) {
        self.store = store
        self.instanceOptions = instanceOptions
        self.key = key
        self.handleOptions = options
        self.steps = steps
        self.formMessages = formMessages ?? Messages.formMessages(options?.messages ?? [:], nested: options?.nestedMessages ?? [:])
        self.view = nil
    }

    private init(_ parent: SchemaHandle, steps: [Paths.Step], view: View?) {
        store = parent.store
        instanceOptions = parent.instanceOptions
        key = parent.key
        handleOptions = parent.handleOptions
        formMessages = parent.formMessages
        self.steps = steps
        self.view = view
    }

    /// Its own key in the object it sits in, such as `city`, or empty for the schema itself.
    public var name: String { steps.last?.part ?? "" }

    // MARK: Validation

    /// Validates a value with the rules and the checks in code that answer at once. A check that
    /// answers later reports `refineError` here, so validate with `await` where the handle has one.
    public func validate(_ value: AnyValue, context: Context? = nil) -> ValidationResult {
        validated(value, context)
    }

    /// Validates a field that is absent, as form libraries' field validators do: it fails only if the
    /// object around it requires it.
    public func validate(_ value: AnyValue?, context: Context? = nil) -> ValidationResult {
        validated(value, context)
    }

    /// Validates a value, waiting for every check in code. Cancelling the task cancels the checks.
    public func validate(_ value: AnyValue, context: Context? = nil) async throws -> ValidationResult {
        try await validatedLater(value, context)
    }

    public func validate(_ value: AnyValue?, context: Context? = nil) async throws -> ValidationResult {
        try await validatedLater(value, context)
    }

    /// Validates anything `Encodable`, such as a request's `Codable` struct. Optional
    /// properties that are nil are left out, so they count as absent.
    public func validate<T: Encodable>(_ value: T, context: Context? = nil) -> ValidationResult {
        validated(encoded(value), context)
    }

    public func validate<T: Encodable>(_ value: T, context: Context? = nil) async throws -> ValidationResult {
        try await validatedLater(encoded(value), context)
    }

    public func isValid(_ value: AnyValue, context: Context? = nil) -> Bool {
        validated(value, context).isValid
    }

    public func isValid(_ value: AnyValue?, context: Context? = nil) -> Bool {
        validated(value, context).isValid
    }

    public func isValid<T: Encodable>(_ value: T, context: Context? = nil) -> Bool {
        validated(encoded(value), context).isValid
    }

    /// Whether a value passes, waiting for every check in code, as the asynchronous `validate` does.
    public func isValid(_ value: AnyValue, context: Context? = nil) async throws -> Bool {
        try await validatedLater(value, context).isValid
    }

    public func isValid(_ value: AnyValue?, context: Context? = nil) async throws -> Bool {
        try await validatedLater(value, context).isValid
    }

    public func isValid<T: Encodable>(_ value: T, context: Context? = nil) async throws -> Bool {
        try await validatedLater(encoded(value), context).isValid
    }

    /// Parses, waiting for every check in code, as the asynchronous `validate` does.
    @discardableResult
    public func parse(_ value: AnyValue, context: Context? = nil) async throws -> AnyValue? {
        try await parsedLater(value, context)
    }

    @discardableResult
    public func parse<T: Encodable>(_ value: T, context: Context? = nil) async throws -> AnyValue? {
        try await parsedLater(encoded(value), context)
    }

    public func parse<Input: Encodable, Output: Decodable>(_ value: Input, as type: Output.Type, context: Context? = nil) async throws -> Output {
        let read = try await parsedLater(encoded(value), context) ?? .null
        return try JSONDecoder().decode(Output.self, from: JSONEncoder().encode(read))
    }

    /// What `validate` answers with, or a `SchemaValidationError` with the issues found: the value as
    /// the rules read it, which is nothing for a field that is not there.
    @discardableResult
    public func parse(_ value: AnyValue, context: Context? = nil) throws -> AnyValue? {
        try parsed(value, context)
    }

    @discardableResult
    public func parse<T: Encodable>(_ value: T, context: Context? = nil) throws -> AnyValue? {
        try parsed(encoded(value), context)
    }

    /// Validates, then decodes the value the rules read, never the one given, into a type of your own:
    /// a field left blank is not in it, and trimmed text is trimmed. Throws a `SchemaValidationError`
    /// with the issues, or a `DecodingError` when the value does not fit the type.
    public func parse<Input: Encodable, Output: Decodable>(_ value: Input, as type: Output.Type, context: Context? = nil) throws -> Output {
        let read = try parsed(encoded(value), context) ?? .null
        return try JSONDecoder().decode(Output.self, from: JSONEncoder().encode(read))
    }

    private func validated(_ value: AnyValue?, _ context: Context?) -> ValidationResult {
        // The rules run in the schema's evaluation, and checks in code after it.
        let (run, located, read) = answered(context, value)
        guard let located else { return ValidationResult(value: value, issues: run.issues) }
        let checks = self.checks()
        if checks.isEmpty { return ValidationResult(value: run.issues.isEmpty ? read : value, issues: run.issues) }
        return runChecks(read, given: context, run: run, located: located, checks: checks)
    }

    private func validatedLater(_ value: AnyValue?, _ context: Context?) async throws -> ValidationResult {
        let (run, located, read) = answered(context, value)
        guard let located else { return ValidationResult(value: value, issues: run.issues) }
        let checks = self.checks()
        if checks.isEmpty { return ValidationResult(value: run.issues.isEmpty ? read : value, issues: run.issues) }
        return try await runChecksAsync(read, given: context, run: run, located: located, checks: checks)
    }

    private func parsedLater(_ value: AnyValue?, _ context: Context?) async throws -> AnyValue? {
        let result = try await validatedLater(value, context)
        if !result.isValid { throw SchemaValidationError(schema: key, issues: result.issues) }
        return result.value
    }

    private func parsed(_ value: AnyValue?, _ context: Context?) throws -> AnyValue? {
        let result = validated(value, context)
        if !result.isValid { throw SchemaValidationError(schema: key, issues: result.issues) }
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
        return Run(schema: key, sources: Messages.Sources(form: formMessages, app: instanceOptions.messages, info: info),
                   translate: instanceOptions.translator, match: match, read: read, halt: halt, reading: reading, matches: memo)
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
    /// root, worded through the application's translator, since no value can be shown to meet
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
            located = applyRules(value, current, root)
            if let located {
                read = located.value
                if let reading = current.reading, let found = located.value { read = reading.settled(located.node, found) ?? found }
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
        return view.read(store.stamp(key), store.generation, store.contextVersion(), make)
    }

    /// How a handle outside a view walks: with the mutations that always apply, for a schema that has any.
    private func plainWalk() -> Store.Walk? {
        store.alwaysChanges(key) ? Store.Walk(value: nil, from: 0, adjust: .always, open: true) : nil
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
            // A field's node is kept until its schema, or the datafile, changes.
            let version = root.version
            let generation = store.generation
            // Outside a view the value is read alone, as a field when it is one.
            let read = { (located: Located) in located.reading(run.reading.map { self.readAlone(located.node, value, $0) } ?? value) }
            if let compiled = lock.locked({ compiled }), compiled.version == version, compiled.generation == generation {
                return read(compiled.located)
            }
            guard let field = Store.locate(store, root.entry, steps, walk: plainWalk()) else { return nil }
            let located = Located(
                validate: steps.isEmpty ? root.validate : Engine.compileNode(field.node, store),
                node: field.node, lookup: Messages.Lookup(mpath: field.mpath, scopes: field.scopes), required: field.required,
                dependentOn: field.dependentOn, around: field.around, excluded: field.excluded, value: nil, input: nil
            )
            lock.locked { compiled = (version, generation, located) }
            return read(located)
        }
        let reading = run.reading
        let inside = Array(steps[view.from...])
        let place = Views.place(view.values, steps[view.from...], value)
        let values = reading.map { readView(root.entry, place, $0) ?? place } ?? place
        let walk = Store.Walk(value: values, from: view.from, adjust: Adjust(match: run.match))
        guard let field = Store.locate(store, root.entry, steps, walk: walk) else { return nil }
        // A path that names one place in a view has been read there. Any other is read alone.
        let placed = Views.canPlace(view.values, steps[view.from...]) && inside.allSatisfy { if case .key = $0 { return true } else if case .index = $0 { return true } else { return false } }
        var read = value
        if let reading, let value { read = placed ? field.value : readAlone(field.node, value, reading) }
        else if reading != nil { read = placed ? field.value : nil }
        return Located(validate: Engine.compileNode(field.node, store), node: field.node,
                       lookup: Messages.Lookup(mpath: field.mpath, scopes: field.scopes), required: field.required,
                       dependentOn: field.dependentOn, around: field.around, excluded: field.excluded, value: read,
                       input: inRootView ? values : read)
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
                Engine.report(run, Engine.missingField([], located.lookup.mpath, located.lookup.scopes, located.node, store),
                              .required, Engine.missingParams(name, located.dependentOn))
            }
        } else if let read = located.value {
            located.validate(read, run, Position(path: [], lookup: located.lookup, around: located.around))
        }
        // Last, once mutations have named their issues.
        Engine.translate(run)
        return located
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
            // A field's handle carries the checks at or inside it. One that reads other
            // fields needs the whole input, which only a view from the schema's root holds.
            if (!parsedReads.isEmpty && !inRootView) || ownerSteps.count < steps.count { return }
            guard zip(ownerSteps, steps).allSatisfy({ Self.reaches($0, $1) }) else { return }
            checks.append(Check(key: key, path: path, message: message, kind: kind, steps: Array(ownerSteps.dropFirst(steps.count)), reads: parsedReads, run: run))
        }
        for source in options.optionSources {
            if let lookup = source.lookup { add(source.key, source.message, .lookup, source.path, source.reads, .lookup(lookup)) }
        }
        for refinement in options.refine {
            add(refinement.key, refinement.message, .refine, refinement.path, refinement.reads, .refine(refinement.check))
        }
        return checks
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
    private func runChecks(_ read: AnyValue?, given: Context?, run: Run, located: Located, checks: [Check]) -> ValidationResult {
        let ruleIssues = run.issues
        let (info, readIssues) = checkInput(located, given: given, run: run)
        var slots: [[SchemaIssue]] = []
        for check in checks {
            // An issue in a field the check reads holds back every target.
            if check.reads.contains(where: { read in readIssues.contains { Paths.matches($0.path, read) } }) { continue }
            var targets: [([PathKey], AnyValue)] = []
            // A check sees what the rules do, so none runs for a field that is excluded or blank.
            if !located.excluded { Self.expand(located.value, check.steps[...], [], into: &targets) }
            for target in targets where !Self.blocked(target.0, ruleIssues) {
                slots.append([])
                let slot = slots.count - 1
                switch check.run {
                case .refine(.sync(let test)):
                    let answer: Bool?
                    do { answer = try test(target.1, info) } catch { answer = nil; store.checkFailed(key, check: check.key, path: check.path, error) }
                    if answer != true { slots[slot] = report(run, located, answer == nil ? .refineError : .refine, check, target.0) }
                case .lookup(.sync(let lookup)):
                    let answer: AnyValue??
                    do { answer = .some(try lookup(target.1, info)) } catch { answer = nil; store.checkFailed(key, check: check.key, path: check.path, error) }
                    if let answer {
                        if !Self.found(answer) { slots[slot] = report(run, located, .enum, check, target.0) }
                    } else {
                        slots[slot] = report(run, located, .refineError, check, target.0)
                    }
                case .refine(.async), .lookup(.async):
                    // A check that answers later cannot be waited for here.
                    slots[slot] = report(run, located, .refineError, check, target.0)
                }
            }
        }
        let issues = ruleIssues + slots.flatMap { $0 }
        return ValidationResult(value: issues.isEmpty ? read : located.value, issues: issues)
    }

    private func runChecksAsync(_ read: AnyValue?, given: Context?, run: Run, located: Located, checks: [Check]) async throws -> ValidationResult {
        let ruleIssues = run.issues
        let (info, readIssues) = checkInput(located, given: given, run: run)
        // Each check's issues keep their place, whatever order answers arrive in.
        var jobs: [(Check, ([PathKey], AnyValue))] = []
        for check in checks {
            if check.reads.contains(where: { read in readIssues.contains { Paths.matches($0.path, read) } }) { continue }
            var targets: [([PathKey], AnyValue)] = []
            if !located.excluded { Self.expand(located.value, check.steps[...], [], into: &targets) }
            for target in targets where !Self.blocked(target.0, ruleIssues) { jobs.append((check, target)) }
        }
        enum Outcome: Sendable { case passed, failed, error(String) }
        let outcomes = try await withThrowingTaskGroup(of: (Int, Outcome).self) { group -> [Outcome] in
            for (index, job) in jobs.enumerated() {
                let (check, target) = job
                let runner = check.run
                group.addTask {
                    do {
                        switch runner {
                        case .refine(.sync(let test)): return (index, try test(target.1, info) ? .passed : .failed)
                        case .refine(.async(let test)): return (index, try await test(target.1, info) ? .passed : .failed)
                        case .lookup(.sync(let lookup)): return (index, Self.found(try lookup(target.1, info)) ? .passed : .failed)
                        case .lookup(.async(let lookup)): return (index, Self.found(try await lookup(target.1, info)) ? .passed : .failed)
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        return (index, .error(String(describing: error)))
                    }
                }
            }
            var outcomes = [Outcome](repeating: .passed, count: jobs.count)
            for try await (index, outcome) in group { outcomes[index] = outcome }
            return outcomes
        }
        try Task.checkCancellation()
        var issues = ruleIssues
        for (index, outcome) in outcomes.enumerated() {
            let (check, target) = jobs[index]
            let code: IssueCode
            switch outcome {
            case .passed: continue
            case .failed: code = check.kind == .refine ? .refine : .enum
            case .error(let text):
                // Said once per schema and check, in the order of the checks, whichever answered first.
                store.checkFailed(key, check: check.key, path: check.path, CheckFailure(text))
                code = .refineError
            }
            issues += report(run, located, code, check, target.0)
        }
        return ValidationResult(value: issues.isEmpty ? read : located.value, issues: issues)
    }

    /// What checks see: in a view from the root, a field's checks see the whole input with the value in
    /// its place, as they would validating the schema, and the issues of the fields they read hold them back.
    private func checkInput(_ located: Located, given: Context?, run: Run) -> (CheckInfo, [SchemaIssue]) {
        let context = run.sources.info.context
        let info = CheckInfo(input: located.input, context: context)
        guard inRootView else { return (info, run.issues) }
        return (info, rootRuleIssues(located.input, given))
    }

    /// Whether an issue of the rules holds a check back at its target: at or inside the target's path.
    private static func blocked(_ path: [PathKey], _ ruleIssues: [SchemaIssue]) -> Bool {
        ruleIssues.contains(where: { Paths.isAtOrInside($0.path, path) })
    }

    /// The schema's own rules on a whole input, untranslated, for knowing which fields have issues.
    private func rootRuleIssues(_ input: AnyValue?, _ given: Context?) -> [SchemaIssue] {
        guard let root = store.resolve(key), let input else { return [] }
        return evaluated(given) { base in
            let run = base.untranslated()
            root.validate(input, run, Position(path: [], lookup: Messages.Lookup(mpath: [], scopes: [])))
            return run.issues
        }
    }

    private func report(_ run: Run, _ located: Located, _ code: IssueCode, _ check: Check, _ path: [PathKey]) -> [SchemaIssue] {
        let lookup: Messages.Lookup
        if let field = Store.locate(store, located.node, Paths.steps(path), mpath: located.lookup.mpath, scopes: located.lookup.scopes) {
            lookup = Messages.Lookup(mpath: field.mpath, scopes: field.scopes, title: Engine.title(field.node, store))
        } else {
            lookup = Messages.Lookup(mpath: located.lookup.mpath + path.map(\.description), scopes: located.lookup.scopes)
        }
        let params: [String: AnyValue] = check.kind == .refine ? ["refine": .string(check.key)] : ["optionSource": .string(check.key)]
        let reporting = Run(schema: run.schema, sources: run.sources, translate: run.translate, match: run.match)
        Engine.report(reporting, Position(path: path, lookup: lookup), code, params, own: code == .refineError ? nil : check.message)
        Engine.translate(reporting)
        return reporting.issues
    }

    // MARK: Fields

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
        lock.locked {
            if let existing = handles[id] { return existing }
            // A long lived handle can be asked for any row a request names, so what it keeps is bounded.
            if handles.count >= Self.maxFieldHandles { handles.removeAll() }
            let field = SchemaHandle(self, steps: steps + more(), view: view)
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

    public func withInput<T: Encodable>(_ input: T, context: Context? = nil) -> SchemaHandle {
        made(encoded(input), context)
    }

    private func made(_ input: AnyValue?, _ context: Context?) -> SchemaHandle {
        let own = view?.context.map { $0.merging(context ?? [:]) { _, new in new } } ?? context
        return SchemaHandle(self, steps: steps, view: View(values: input, context: own, from: steps.count))
    }

    // MARK: What the rules describe

    /// The node this handle describes, in a view with the matching mutations applied at every depth,
    /// and whether the object it sits in requires it. With `open`, it keeps every variant, whichever
    /// one the view's values say.
    private func describe(reads: Bool, open: Bool = false) -> Described? {
        guard let root = store.resolve(key) else { return nil }
        guard let view else {
            let walk = plainWalk()
            guard let field = Store.locate(store, .object(root.node), steps, walk: walk) else { return nil }
            guard reads || walk != nil else { return Described(node: field.node, required: field.required, excluded: field.excluded, value: nil) }
            let described = { [store] (read: Reader?) in
                Described(node: Views.resolveTree(field.node, nil, walk?.adjust ?? .unchanged, store, read: read, open: true),
                          required: field.required, excluded: field.excluded, value: nil)
            }
            // What its keywords read follows the context around it, with no condition matched.
            return reads ? store.read(key, context: nil) { _, _, read in described(read) } : described(nil)
        }
        // A view's mutations match in a read of the schema, with the view's context.
        return store.read(key, context: view.context) { _, match, read in
            let adjust = Adjust(match: match)
            let walk = Store.Walk(value: valuesOf(view, .object(root.node), adjust), from: view.from, adjust: adjust)
            guard let field = Store.locate(store, .object(root.node), steps, walk: walk) else { return nil }
            return Described(
                node: Views.resolveTree(field.node, field.value, adjust, store, read: reads ? read : nil, around: field.around, open: open || field.open),
                required: field.required, excluded: field.excluded, value: field.value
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
        let context = view != nil || reads ? store.contextVersion() : nil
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

    /// The fields, relative to this handle, that its mutations' and issues' conditions read.
    public var reads: [String] {
        derive("reads", otherwise: [], describes: false) { _ in Views.readsOf(written(), store) }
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
        guard case .string(let version)? = store.contextualVersion(key) else { return store.api.getRevision() }
        guard let context = view?.context, store.followsContext(key) else { return version }
        return "\(version) \(JSON.canonicalText(.object(context)))"
    }

    /// The fields, relative to this handle, whose rules read the field at `path`, so a form validates
    /// them again when it changes: where a mutation's or an issue entry's conditions read it, the fields
    /// that mutation changes and the field that entry reports at, matching now or not. A row's path,
    /// such as `items.2.room`, gives that row's fields, `items.2.price`.
    public func dependents(_ path: String) -> [String] {
        let index = derive("dependents", otherwise: [String: [String]](), describes: false) { _ in Views.dependentsOf(written(), store) }
        let (read, indexes) = Views.canonicalRead(Paths.parse(path))
        return (index[read] ?? []).map { Views.placeIndexes($0, read, indexes) }
    }

    /// Every field required now, relative to this handle, under the mutations that match its input and
    /// context, inside the objects and rows the input holds, by dots with each row's index, and those of
    /// them without a value. It describes, and validates nothing. Without an input, the fields the value
    /// itself requires, all missing.
    public var progress: SchemaProgress {
        derive("progress", otherwise: SchemaProgress(required: [], missing: []), describes: false) { _ in
            guard let root = store.resolve(key) else { return SchemaProgress(required: [], missing: []) }
            return store.read(key, context: view?.context) { _, match, _ in
                let adjust = Adjust(match: match)
                let walk = view.map { Store.Walk(value: valuesOf($0, .object(root.node), adjust), from: $0.from, adjust: adjust) }
                guard let field = Store.locate(store, .object(root.node), steps, walk: walk) else { return SchemaProgress(required: [], missing: []) }
                return Views.progressOf(field.node, view == nil ? .object([:]) : field.value, adjust, store)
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
        var values = start(saved)
        for _ in 1..<Self.maxStartingRounds {
            let next = start(values)
            if JSON.same(next, values) { break }
            values = next
        }
        return values == nil && renderAs == .object ? .object([:]) : values
    }

    /// What this field starts with, from its saved value or its default, or nil for neither. `above`
    /// holds the schemas it sits in, by key. One that comes back to itself, such as a tree, starts one
    /// level deep where nothing is saved, with what a default `written` in it holds left as it is, and
    /// goes no deeper than validating does where it is saved.
    private func start(_ saved: AnyValue?, _ above: [String], written: Bool = false) -> AnyValue? {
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
            return .array(rows.enumerated().map { index, row in row == .null ? row : field(String(index)).start(row, above, written: written) ?? row })
        }
        if renderAs != .object || (given != nil && JSON.object(given) == nil) { return given }

        var values: Node = [:]
        func keep(_ key: String, _ value: AnyValue?) {
            if value != .null, let own = child(key).start(value, above, written: written) { values[key] = own }
        }
        let keys = fieldKeys
        let object = JSON.object(given)
        for key in keys { keep(key, object?[key]) }
        // Any other key is one the schema allows, or one it would refuse the whole form for.
        if let object, derive("open", otherwise: false, { Derived.allowsOtherKeys($0?.node, store) }) {
            for key in JSON.sorted(object.keys) where !keys.contains(key) { keep(key, object[key]) }
        }
        return given != nil || !values.isEmpty ? .object(values) : nil
    }

    /// Its annotations, over those of a schema its field references.
    public var annotations: [String: AnyValue] {
        derive("annotations", otherwise: [:]) { Derived.annotations($0?.node, store) }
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
    public func fromFormData(_ data: [URLQueryItem]) -> AnyValue {
        // The data says which variant it is, whatever a view's values do.
        let node = derive("form", otherwise: nil, describes: false) { _ in describe(reads: store.readsValues(key), open: true)?.node }
        return FormData.read(node, data, store)
    }

    /// Reads names and texts given as pairs in the order they were posted.
    public func fromFormData(_ pairs: [(String, String)]) -> AnyValue {
        fromFormData(pairs.map { URLQueryItem(name: $0.0, value: $0.1) })
    }

    /// Reads the raw body of a form, `application/x-www-form-urlencoded`, in the order it was posted:
    /// `+` is a space, `%41` is a byte, and text that is not UTF-8 is read as replacement characters,
    /// never an error.
    public func fromFormData(_ body: String) -> AnyValue {
        fromFormData(FormData.pairs(body))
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
        let key = self.key
        let version = VersionBox(store.version(key))
        // The store is the handle's own, so this works for as long as the handle lives.
        return store.listen {
            let next = store.version(key)
            guard !version.update(next) else { return }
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
