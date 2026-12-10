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
    private struct View {
        let values: AnyValue
        let context: Context?
        let from: Int
    }

    private struct Located {
        let validate: Validator
        let node: AnyValue
        let lookup: Messages.Lookup
    }

    private let store: Store
    private let instanceOptions: SchemasOptions
    /// The schema's key, such as `signUp`.
    public let key: String
    private let steps: [Paths.Step]
    /// The field's path in its schema, such as `address.city` or `items[].name`, or empty for the schema.
    public let path: String
    private let handleOptions: HandleOptions?
    private let formMessages: [String: [IssueCode: SchemaMessage]]
    private let view: View?
    private let lock = NSLock()
    private var handles: [String: SchemaHandle] = [:]
    private var memo: (version: AnyValue?, revision: String, context: Int?, made: [String: Any])?
    private var compiled: (version: AnyValue?, validate: Validator, node: AnyValue, lookup: Messages.Lookup)?

    init(store: Store, instanceOptions: SchemasOptions, key: String, options: HandleOptions?,
         steps: [Paths.Step] = [], formMessages: [String: [IssueCode: SchemaMessage]]? = nil) {
        self.store = store
        self.instanceOptions = instanceOptions
        self.key = key
        self.handleOptions = options
        self.steps = steps
        self.path = Paths.format(steps)
        self.formMessages = formMessages ?? Messages.formMessages(options?.messages ?? [:])
        self.view = nil
    }

    private init(_ parent: SchemaHandle, steps: [Paths.Step], view: View?) {
        store = parent.store
        instanceOptions = parent.instanceOptions
        key = parent.key
        handleOptions = parent.handleOptions
        formMessages = parent.formMessages
        self.steps = steps
        self.path = Paths.format(steps)
        self.view = view
    }

    /// Its own key in the object it sits in, such as `city`, or empty for the schema itself.
    public var name: String { steps.last?.part ?? "" }

    // MARK: Validation

    /// Validates a value with the rules and the checks in code that answer at once.
    /// A check that answers later reports `refineError` here, so validate with
    /// `await` where the handle has one.
    public func validate(_ value: AnyValue, context: Context? = nil) -> ValidationResult {
        // The rules run in the schema's evaluation, and checks in code after it.
        let (run, located) = answered(context, value)
        guard let located else { return ValidationResult(value: value, issues: run.issues) }
        let checks = self.checks()
        if checks.isEmpty { return ValidationResult(value: value, issues: run.issues) }
        return runChecks(value, given: context, run: run, located: located, checks: checks, waiting: nil)
    }

    /// Validates a value, waiting for every check in code. Cancelling the task cancels the checks.
    public func validate(_ value: AnyValue, context: Context? = nil) async throws -> ValidationResult {
        let (run, located) = answered(context, value)
        guard let located else { return ValidationResult(value: value, issues: run.issues) }
        let checks = self.checks()
        if checks.isEmpty { return ValidationResult(value: value, issues: run.issues) }
        return try await runChecksAsync(value, given: context, run: run, located: located, checks: checks)
    }

    /// Validates anything `Encodable`, such as a request's `Codable` struct. Optional
    /// properties that are nil are left out, so they count as absent.
    public func validate<T: Encodable>(_ value: T, context: Context? = nil) -> ValidationResult {
        validate(encoded(value), context: context)
    }

    public func validate<T: Encodable>(_ value: T, context: Context? = nil) async throws -> ValidationResult {
        try await validate(encoded(value), context: context)
    }

    public func isValid(_ value: AnyValue, context: Context? = nil) -> Bool {
        validate(value, context: context).isValid
    }

    public func isValid<T: Encodable>(_ value: T, context: Context? = nil) -> Bool {
        validate(encoded(value), context: context).isValid
    }

    /// The value, or a `SchemaValidationError` with the issues found.
    @discardableResult
    public func parse<T: Encodable>(_ value: T, context: Context? = nil) throws -> T {
        let result = validate(encoded(value), context: context)
        if !result.isValid { throw SchemaValidationError(schema: key, issues: result.issues) }
        return value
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

    private func newRun(_ context: Context, _ match: @escaping Matcher, halt: Halt? = nil) -> Run {
        let info = MessageInfo { context }
        return Run(schema: key, sources: Messages.Sources(form: formMessages, app: instanceOptions.messages, info: info),
                   translate: instanceOptions.translator, match: match, halt: halt)
    }

    /// Runs the body with a run in a read of the schema, so modules' `beforeEvaluation` sees it
    /// and its conditions read the context they leave, for what answers nothing on its own.
    private func evaluated<T>(_ given: Context?, _ body: (Run) -> T) -> T {
        store.read(key, context: contextFor(given)) { context, match in body(newRun(context, match)) }
    }

    /// Validates a value against the schema's rules in the schema's evaluation, as an answer, so
    /// modules see the validation through every phase and observers count it, and answers from
    /// what comes back: `valid` drops the rules' issues, and an evaluation that failed, or
    /// `invalid` with no issue to show, fails the value closed with one `refineError` at the
    /// root, worded through the application's translator, since no value can be shown to meet
    /// rules that could not be read.
    private func answered(_ given: Context?, _ value: AnyValue) -> (run: Run, located: Located?) {
        var run: Run?
        var located: Located?
        let evaluation = store.evaluate(key, context: contextFor(given)) { context, match, halt in
            // The schema is resolved once per validation, and its hash taken from it.
            let root = store.root(key)
            let current = newRun(context, match, halt: halt)
            run = current
            located = applyRules(value, current, root)
            return Self.answer(current, root)
        }
        switch evaluation.reason.rawValue {
        case "valid":
            run?.issues.removeAll()
        case "error":
            return (closedRun(given, run), nil)
        default:
            if run?.issues.isEmpty != false { return (closedRun(given, run), nil) }
        }
        return (run!, located)
    }

    /// A run with one `refineError` at the root, for a value failed closed, worded as any other issue.
    private func closedRun(_ given: Context?, _ failed: Run?) -> Run {
        let run = failed.map { Run(schema: key, sources: $0.sources, translate: $0.translate, match: $0.match) }
            ?? newRun(contextFor(given) ?? [:], { _, _ in false })
        Engine.report(run, Position(path: [], lookup: Messages.Lookup(mpath: [], scopes: [])), .refineError, [:])
        Engine.translate(run)
        return run
    }

    /// What a validation of the schema's rules answers for modules: its reason, and each issue by
    /// its path, its code and its mutation, never a value or a message. A valid answer is shared.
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
            var item: Node = [
                "path": .array(issue.path.map { step in
                    switch step {
                    case .key(let key): return .string(key)
                    case .index(let index): return .int(index)
                    }
                }),
                "code": .string(issue.code.rawValue),
            ]
            if let mutation = issue.mutation { item["mutation"] = .string(mutation) }
            issues.append(.object(item))
        }
        var details: Node = ["valid": .bool(issues.isEmpty), "issues": .array(issues)]
        if let hash { details["hash"] = .string(hash) }
        return .object(details)
    }

    /// Where this handle's field sits in its schema, or nil when the datafile lacks it.
    /// In a view, the fields around it read the view's values, with the value being
    /// validated in the field's place.
    private func locate(_ value: AnyValue, _ run: Run, _ root: Store.Root?) -> Located? {
        guard let root else { return nil }
        if steps.isEmpty && view == nil {
            return Located(validate: root.validate, node: root.entry, lookup: Messages.Lookup(mpath: [], scopes: []))
        }
        if view == nil {
            // A field's node is kept until its schema changes.
            let version = root.version
            if let compiled = lock.locked({ compiled }), compiled.version == version {
                return Located(validate: compiled.validate, node: compiled.node, lookup: compiled.lookup)
            }
            guard let field = Store.locate(store, root.entry, steps) else { return nil }
            let lookup = Messages.Lookup(mpath: field.mpath, scopes: field.scopes)
            let validate = Engine.compileNode(field.node, store)
            lock.locked { compiled = (version, validate, field.node, lookup) }
            return Located(validate: validate, node: field.node, lookup: lookup)
        }
        let view = self.view!
        let walk = Store.Walk(
            value: Views.place(view.values, steps[view.from...], value),
            from: view.from,
            adjust: Views.adjuster(run.match)
        )
        guard let field = Store.locate(store, root.entry, steps, walk: walk) else { return nil }
        return Located(validate: Engine.compileNode(field.node, store), node: field.node,
                       lookup: Messages.Lookup(mpath: field.mpath, scopes: field.scopes))
    }

    private func applyRules(_ value: AnyValue, _ run: Run, _ root: Store.Root?) -> Located? {
        guard let located = locate(value, run, root) else {
            // A field the schema lacks is not a schema the datafile lacks.
            if root == nil { store.reportMissing(key) }
            var params: [String: AnyValue] = ["schema": .string(key)]
            if !steps.isEmpty { params["field"] = .string(path) }
            Engine.report(run, Position(path: [], lookup: Messages.Lookup(mpath: [], scopes: [])), .schemaNotFound, params)
            Engine.translate(run)
            return nil
        }
        located.validate(value, run, Position(path: [], lookup: located.lookup))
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
        for refinement in options.refinements {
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

    private struct Pending {
        let check: Check
        let target: ([PathKey], AnyValue)
        let slot: Int
    }

    /// Runs the checks that answer at once, and gives the ones that answer later to `waiting`, or, without it, reports them as unanswered.
    private func runChecks(_ value: AnyValue, given: Context?, run: Run, located: Located, checks: [Check], waiting: ((Pending, CheckInfo) -> Void)?) -> ValidationResult {
        let ruleIssues = run.issues
        let (input, info, readIssues) = checkInput(value, given: given, run: run)
        var slots: [[SchemaIssue]] = []
        for check in checks {
            var targets: [([PathKey], AnyValue)] = []
            Self.expand(value, check.steps[...], [], into: &targets)
            for target in targets where !Self.blocked(target.0, check, ruleIssues, readIssues) {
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
        _ = input
        return ValidationResult(value: value, issues: ruleIssues + slots.flatMap { $0 })
    }

    private func runChecksAsync(_ value: AnyValue, given: Context?, run: Run, located: Located, checks: [Check]) async throws -> ValidationResult {
        let ruleIssues = run.issues
        let (_, info, readIssues) = checkInput(value, given: given, run: run)
        // Each check's issues keep their place, whatever order answers arrive in.
        var jobs: [(Check, ([PathKey], AnyValue))] = []
        for check in checks {
            var targets: [([PathKey], AnyValue)] = []
            Self.expand(value, check.steps[...], [], into: &targets)
            for target in targets where !Self.blocked(target.0, check, ruleIssues, readIssues) { jobs.append((check, target)) }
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
        return ValidationResult(value: value, issues: issues)
    }

    /// What checks see: in a view from the root, a field's checks see the whole input
    /// with the value in its place, as they would validating the schema, and the
    /// issues of the fields they read hold them back.
    private func checkInput(_ value: AnyValue, given: Context?, run: Run) -> (AnyValue, CheckInfo, [SchemaIssue]) {
        let context = run.sources.info.context
        if inRootView, let view {
            let input = Views.place(view.values, steps[...], value)
            return (input, CheckInfo(input: input, context: context), rootRuleIssues(input, given))
        }
        return (value, CheckInfo(input: value, context: context), run.issues)
    }

    private static func blocked(_ path: [PathKey], _ check: Check, _ ruleIssues: [SchemaIssue], _ readIssues: [SchemaIssue]) -> Bool {
        if ruleIssues.contains(where: { Paths.isAtOrInside($0.path, path) }) { return true }
        return check.reads.contains { read in readIssues.contains { Paths.matches($0.path, read) } }
    }

    /// The schema's own rules on a whole input, untranslated, for knowing which fields have issues.
    private func rootRuleIssues(_ input: AnyValue, _ given: Context?) -> [SchemaIssue] {
        guard let root = store.resolve(key) else { return [] }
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
            let field = SchemaHandle(self, steps: steps + more(), view: view)
            handles[id] = field
            return field
        }
    }

    /// The same handle with an input, such as the values a form has so far: its
    /// members describe the rules with every mutation whose conditions match that
    /// input, and the context, applied at every depth.
    public func withInput(_ input: AnyValue, context: Context? = nil) -> SchemaHandle {
        SchemaHandle(self, steps: steps, view: View(values: input, context: context, from: steps.count))
    }

    public func withInput<T: Encodable>(_ input: T, context: Context? = nil) -> SchemaHandle {
        withInput(encoded(input), context: context)
    }

    // MARK: What the rules describe

    /// The node this handle describes, in a view with the matching mutations applied at every depth.
    private func describe(_ view: View?) -> (node: AnyValue, required: Bool)? {
        guard let root = store.resolve(key) else { return nil }
        guard let view else {
            return Store.locate(store, .object(root.node), steps).map { ($0.node, $0.required) }
        }
        // A view's mutations match in a read of the schema, with the view's context.
        return store.read(key, context: view.context) { _, match in
            let adjust = Views.adjuster(match)
            guard let field = Store.locate(store, .object(root.node), steps, walk: Store.Walk(value: view.values, from: view.from, adjust: adjust)) else { return nil }
            return (Views.resolveTree(field.node, field.value, adjust, store) ?? field.node, field.required)
        }
    }

    /// What a member derives from the node, kept until the datafile changes, or, in a view, the
    /// instance's context or sticky values do, since a view's mutations' conditions read them.
    private func derive<T>(_ kind: String, otherwise: T, _ make: (AnyValue?, Bool) -> T) -> T {
        guard store.entry(key) != nil else { return otherwise }
        let version = store.version(key)
        let revision = store.api.getRevision()
        let context = view == nil ? nil : store.contextVersion()
        // Read the stored value first: a missing key cast to an optional type would succeed as nil.
        if let memo = lock.locked({ memo }), memo.version == version, memo.revision == revision, memo.context == context,
           let stored = memo.made[kind], let made = stored as? T {
            return made
        }
        let described = describe(view)
        let made = make(described?.node, described?.required ?? false)
        lock.locked {
            if memo == nil || memo!.version != version || memo!.revision != revision || memo!.context != context {
                memo = (version, revision, context, [:])
            }
            memo!.made[kind] = made
        }
        return made
    }

    /// The schema's key when this handle is the schema itself, whose node a walk meets again by reference.
    private var top: String? { steps.isEmpty && view == nil ? key : nil }

    /// The fields, relative to this handle, that its mutations' and issues' conditions read.
    public var reads: [String] {
        derive("reads", otherwise: []) { _, _ in Views.reads(describe(nil)?.node, store) }
    }

    /// Its annotations, over those of a schema its field references.
    public var annotations: [String: AnyValue] {
        derive("annotations", otherwise: [:]) { node, _ in Derived.annotations(node, store) }
    }

    /// The keys of an object's fields, in its `order`.
    var fieldKeys: [String] {
        derive("fieldKeys", otherwise: []) { node, _ in Derived.fieldKeys(node, store) }
    }

    /// An object's fields' handles, in its `order`, or none for any other value.
    public var fields: [SchemaHandle] { fieldKeys.map(child) }

    /// The HTML validation attributes its rules imply, with `required` from the object it sits in.
    public var constraints: FieldConstraints {
        derive("constraints", otherwise: FieldConstraints()) { node, required in Derived.constraints(node, required: required, store) }
    }

    /// An object's fields' constraints by dot path, such as `address.city`, or none for any other value.
    public var fieldConstraints: [String: FieldConstraints] {
        derive("fieldConstraints", otherwise: [:]) { node, _ in Derived.fieldConstraints(node, store, top: top) }
    }

    /// The choices the field allows, in the order its rules list them, empty when it lists none.
    public var options: [SchemaOption] {
        derive("options", otherwise: []) { node, _ in Derived.options(node, store, top: top) }
    }

    /// An object's fields' choices by dot path, for the fields that list some.
    public var fieldOptions: [String: [SchemaOption]] {
        derive("fieldOptions", otherwise: [:]) { node, _ in Derived.fieldOptions(node, store, top: top) }
    }

    /// The schema's own choice for a value, or nil.
    public func option(_ value: AnyValue) -> SchemaOption? {
        options.first { JSON.same($0.value, value) }
    }

    /// What the rules say the field renders as, for choosing an input, or nil for a `oneOf` of shapes.
    public var renderAs: RenderAs? {
        derive("renderAs", otherwise: nil) { node, _ in Derived.renderAs(node, store, top: top) }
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
        CheckInfo(input: view?.values, context: evaluated(given) { run in run.sources.info.context })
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
