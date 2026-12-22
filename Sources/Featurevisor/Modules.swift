import Foundation

public struct ConfigureBucketKeyOptions: Sendable {
    public var featureKey: FeatureKey
    public var context: Context
    public var bucketBy: BucketBy
    public var bucketKey: String

    public init(featureKey: FeatureKey, context: Context, bucketBy: BucketBy, bucketKey: String) {
        self.featureKey = featureKey
        self.context = context
        self.bucketBy = bucketBy
        self.bucketKey = bucketKey
    }
}

public struct ConfigureBucketValueOptions: Sendable {
    public var featureKey: FeatureKey
    public var bucketKey: String
    public var context: Context
    public var bucketValue: Int

    public init(featureKey: FeatureKey, bucketKey: String, context: Context, bucketValue: Int) {
        self.featureKey = featureKey
        self.bucketKey = bucketKey
        self.context = context
        self.bucketValue = bucketValue
    }
}

/// Reads the value a kind of condition leaf only a package knows refers to,
/// such as `{ "input": "country", "operator": "equals", "value": "nl" }`, which a
/// schemas package answers from the value it validates. Nil means nothing is at
/// the path, which differs from a JSON `null`.
public typealias ConditionReader = @Sendable (_ path: String) -> AnyValue?

/// Options for `FeaturevisorModuleApi.matchConditions`: what is asking, such as
/// type `schema` and key `signUp`, and readers for leaves only the package
/// knows, such as `input`.
public struct MatchConditionsOptions: Sendable {
    public var type: String?
    public var key: String?
    public var readers: [String: ConditionReader]

    public init(type: String? = nil, key: String? = nil, readers: [String: ConditionReader] = [:]) {
        self.type = type
        self.key = key
        self.readers = readers
    }
}

/// What `FeaturevisorModuleApi.evaluate` and `read` evaluate: a package's own type, such as
/// `schema`, which modules see in `EvaluateOptions.entry`, the entry's key, and a
/// context merged over the instance's.
public struct PackageEvaluationRequest: Sendable {
    public var type: String
    public var key: String
    public var context: Context

    public init(type: String, key: String, context: Context = [:]) {
        self.type = type
        self.key = key
        self.context = context
    }
}

/// What the body of `FeaturevisorModuleApi.read` reads with. Its conditions answer in one
/// dependency session, which is not safe to use from several threads or tasks at once, so call
/// a scope only from the body it is passed to, one call at a time. It is not `Sendable`, so the
/// Swift 6 language mode keeps it out of other tasks, actors and `@Sendable` closures. Separate
/// package evaluations are safe from concurrent callers.
public struct PackageEvaluationScope {
    /// The context after every module's `beforeEvaluation`, as a getter's conditions see it.
    public let context: Context
    private let match: @Sendable (AnyValue, [String: ConditionReader]) -> Bool
    private let reader: @Sendable (AnyValue) -> AnyValue?

    public init(
        context: Context,
        matchConditions: @escaping @Sendable (AnyValue, [String: ConditionReader]) -> Bool,
        read: @escaping @Sendable (AnyValue) -> AnyValue? = { _ in nil }
    ) {
        self.context = context
        self.match = matchConditions
        self.reader = read
    }

    /// Reads what a condition's `valueFrom` reads, in the evaluation's one dependency session:
    /// `{ "attribute": "country" }`, `{ "variable": "limit", "path": ["max"] }` or
    /// `{ "feature": "checkout", "variable": "limits", "path": ["rows"] }`. Nothing is returned
    /// for a read with no value, which differs from a JSON `null`. A read that cannot be
    /// answered, such as a dependency cycle, reports `evaluation_error` and gives nothing.
    public func read(_ source: AnyValue) -> AnyValue? {
        reader(source)
    }

    /// Answers conditions with that context, in the evaluation's one dependency
    /// session, as `FeaturevisorModuleApi.matchConditions` does otherwise. Readers
    /// answer leaves only the package knows, such as `input`. A condition that cannot be
    /// answered, such as a dependency cycle, reports `evaluation_error` and fails only itself.
    public func matchConditions(_ conditions: AnyValue, readers: [String: ConditionReader] = [:]) -> Bool {
        match(conditions, readers)
    }
}

/// What the body of `FeaturevisorModuleApi.evaluate` reads with: the context and conditions
/// `PackageEvaluationScope` has, whose `matchConditions` throws once a condition fails the
/// evaluation. It is not `Sendable`: call it only from the body it is passed to.
public struct PackageAnswerScope {
    private let known: Context
    private let state: PackageAnswerState?
    private let match: ((AnyValue, [String: ConditionReader]) throws -> Bool)?
    private let reader: ((AnyValue) throws -> AnyValue?)?

    /// The context after every module's `beforeEvaluation`, as a getter's conditions see it.
    public var context: Context { state?.context ?? known }

    /// A scope for testing a package's body, whose conditions `matchConditions` answers.
    public init(
        context: Context,
        matchConditions: @escaping (AnyValue, [String: ConditionReader]) throws -> Bool,
        read: @escaping (AnyValue) throws -> AnyValue? = { _ in nil }
    ) {
        self.known = context
        self.state = nil
        self.match = matchConditions
        self.reader = read
    }

    init(context: Context, state: PackageAnswerState) {
        self.known = context
        self.state = state
        self.match = nil
        self.reader = nil
    }

    /// Answers conditions with that context, in the evaluation's one dependency session,
    /// with readers for leaves only the package knows, such as `input`. A condition that
    /// cannot be answered, such as a dependency cycle, fails the whole evaluation: it is
    /// thrown, every later call throws it again, and the evaluation answers `.error`
    /// whatever the body returns, so a package that catches it cannot answer in part.
    public func matchConditions(_ conditions: AnyValue, readers: [String: ConditionReader] = [:]) throws -> Bool {
        if let state { return try state.match(conditions, readers: readers) }
        return try match?(conditions, readers) ?? false
    }

    /// Reads what a condition's `valueFrom` reads, as `PackageEvaluationScope.read` does, with
    /// no value for a source that has none. A read that cannot be answered fails the whole
    /// evaluation as a condition does: it is thrown, and every later call throws it again.
    public func read(_ source: AnyValue) throws -> AnyValue? {
        if let state { return try state.read(source) }
        return try reader?(source)
    }
}

/// A package evaluation's conditions and the first failure, which every later condition throws.
///
/// Its options are made when something needs them: the first condition or read, or a module that
/// runs after the body. An evaluation whose rules read nothing, and which no module takes part in,
/// never makes them, nor the session and the context copy that come with them.
final class PackageAnswerState {
    private var made: EvaluateOptions?
    private let make: (() -> EvaluateOptions)?
    private let quickContext: (() -> Context)?
    private(set) var failure: Error?
    /// Whether this evaluation began the session's root, which it ends.
    private var ownsRoot = false

    /// Options made already, whose root `ownsRoot` says this evaluation began.
    init(options: EvaluateOptions, ownsRoot: Bool) {
        made = options
        self.ownsRoot = ownsRoot
        make = nil
        quickContext = nil
    }

    /// `make` makes the options and starts the evaluation's root, `context` answers the context they would hold.
    init(make: @escaping () -> EvaluateOptions, context: @escaping () -> Context) {
        self.make = make
        self.quickContext = context
    }

    /// Whether the options have been made.
    var isMade: Bool { made != nil }

    var options: EvaluateOptions {
        makeOptions()
        return made!
    }

    private func makeOptions() {
        guard made == nil else { return }
        let options = make!()
        made = options
        ownsRoot = options.dependencies.session.beginRoot(options.dependencyOf!)
    }

    /// Ends the root the evaluation began, once it has answered.
    func end() {
        guard ownsRoot, let made else { return }
        made.dependencies.session.endRoot()
        made.dependencies.stickySource?.clear()
    }

    var context: Context { made?.dependencies.context ?? quickContext!() }

    func match(_ conditions: AnyValue, readers: [String: ConditionReader]) throws -> Bool {
        if let failure { throw failure }
        do {
            makeOptions()
            let matched = try packageConditionsAreMatched(conditions, options: made!, readers: readers)
            try made!.dependencies.session.throwIfFatal()
            return matched
        } catch {
            failure = error
            throw error
        }
    }

    func read(_ source: AnyValue) throws -> AnyValue? {
        if let failure { throw failure }
        do {
            makeOptions()
            let value = try packageRead(source, options: made!)
            try made!.dependencies.session.throwIfFatal()
            return value
        } catch {
            failure = error
            throw error
        }
    }
}

/// What the body of `FeaturevisorModuleApi.evaluate` answers: the package's own reason, such as
/// a schema's `valid`, and its details. The SDK builds the evaluation from it.
public struct PackageAnswer: Sendable {
    public var reason: String
    public var details: AnyValue?

    public init(reason: String, details: AnyValue? = nil) {
        self.reason = reason
        self.details = details
    }
}

/// What `observeEvaluation` gets beside the evaluation.
public struct ObserveEvaluationOptions: Sendable {
    /// Where an evaluation came from.
    public enum Source: String, Sendable {
        /// The application asked, through a getter, a child's or a package's method.
        case application
        /// Another evaluation asked for it, through a feature or variable leaf, a composition
        /// or a package's conditions.
        case dependency
        /// `getFeatureEvaluations` or `getVariableEvaluations` read it for their result, a
        /// child's included. A getter a module or an observer calls meanwhile is its own read.
        case bulk
    }

    public var source: Source
    /// The context after every module's `beforeEvaluation`.
    public var context: Context

    public init(source: Source, context: Context) {
        self.source = source
        self.context = context
    }
}

/// A package evaluation that ran without modules, for an API that has no instance behind it.
@usableFromInline
func answerWithoutModules(
    _ request: PackageEvaluationRequest,
    _ body: (PackageAnswerScope) throws -> PackageAnswer
) -> Evaluation {
    let entry = DependencyEntry(type: request.type, key: request.key)
    do {
        let answer = try body(PackageAnswerScope(context: request.context) { _, _ in false })
        // An answer of `error` fails as a thrown one, as it does with an instance.
        if answer.reason == "error" { throw PackageAnswerError(type: request.type, key: request.key) }
        return Evaluation(entry: entry, reason: EvaluationReason(rawValue: answer.reason) ?? .package(answer.reason), details: answer.details)
    } catch {
        return Evaluation(entry: entry, reason: .error, error: errorText(error))
    }
}

public struct FeaturevisorModuleApi: Sendable {
    public var getRevision: @Sendable () -> String
    /// A number that grows whenever the datafile, the context, sticky values or the modules change, and
    /// before any listener hears of it, for what a module keeps of evaluations. An API built by hand counts nothing.
    public var getGeneration: @Sendable () -> UInt64 = { 0 }
    /// A number that grows only when a datafile is set, for the packages beside the SDK to tell whether
    /// what they worked out from its sections still stands without reading them.
    package var getDatafileGeneration: @Sendable () -> UInt64 = { 0 }
    public var reportDiagnostic: @Sendable (FeaturevisorModuleReportedDiagnostic) -> Void
    /// An entry of a datafile section, such as `getEntry("schemas", "signUp")`, or
    /// nil when the section or the entry is missing. A section is any top level
    /// datafile key besides the SDK's own whose value is an object.
    public var getEntry: @Sendable (_ section: String, _ key: String) -> AnyValue?
    /// The keys of a datafile section's entries, or an empty list for a missing section.
    public var getEntryKeys: @Sendable (_ section: String) -> [String]
    private var onDiagnosticHandler: FeaturevisorModuleOnDiagnostic
    private var matchConditionsHandler: @Sendable (AnyValue, Context, MatchConditionsOptions) -> Bool
    private var findUnsupportedHandler: @Sendable (AnyValue, [String: ConditionReader]) -> String?
    private var readHandler: @Sendable (PackageEvaluationRequest, (PackageEvaluationScope) -> Void) -> Void
    private var evaluateHandler: @Sendable (PackageEvaluationRequest, (PackageAnswerScope) throws -> PackageAnswer) -> Evaluation

    public init(
        getRevision: @escaping @Sendable () -> String,
        onDiagnostic: @escaping FeaturevisorModuleOnDiagnostic,
        reportDiagnostic: @escaping @Sendable (FeaturevisorModuleReportedDiagnostic) -> Void,
        getEntry: @escaping @Sendable (_ section: String, _ key: String) -> AnyValue? = { _, _ in nil },
        getEntryKeys: @escaping @Sendable (_ section: String) -> [String] = { _ in [] },
        findUnsupportedCondition: @escaping @Sendable (AnyValue, [String: ConditionReader]) -> String? = { _, _ in nil },
        matchConditions: @escaping @Sendable (AnyValue, Context, MatchConditionsOptions) -> Bool = { _, _, _ in false },
        read: @escaping @Sendable (PackageEvaluationRequest, (PackageEvaluationScope) -> Void) -> Void = { request, body in
            body(PackageEvaluationScope(context: request.context, matchConditions: { _, _ in false }))
        },
        evaluate: @escaping @Sendable (PackageEvaluationRequest, (PackageAnswerScope) throws -> PackageAnswer) -> Evaluation = answerWithoutModules
    ) {
        self.getRevision = getRevision
        self.reportDiagnostic = reportDiagnostic
        self.onDiagnosticHandler = onDiagnostic
        self.getEntry = getEntry
        self.getEntryKeys = getEntryKeys
        self.matchConditionsHandler = matchConditions
        self.findUnsupportedHandler = findUnsupportedCondition
        self.readHandler = read
        self.evaluateHandler = evaluate
    }

    @discardableResult
    public func onDiagnostic(
        _ handler: @escaping FeaturevisorDiagnosticHandler,
        options: FeaturevisorModuleDiagnosticOptions = FeaturevisorModuleDiagnosticOptions()
    ) -> FeaturevisorUnsubscribe {
        onDiagnosticHandler(handler, options)
    }

    /// The first construct in conditions this SDK does not know, such as an operator from a newer
    /// release, in words, or nil when it knows them all, with the leaves `readers` name known too.
    /// Conditions given as text are parsed. `matchConditions` answers such conditions as not
    /// matching, so a package whose conditions tighten what it accepts asks this first, to fail
    /// closed instead. It reports nothing.
    public func findUnsupportedCondition(_ conditions: AnyValue, readers: [String: ConditionReader] = [:]) -> String? {
        findUnsupportedHandler(conditions, readers)
    }

    /// Answers conditions as Core writes them in datafiles, for a package's own
    /// entries, with the instance's engine: segments, attributes, and feature and
    /// variable leaves, which read through the getters in one dependency session,
    /// with sticky values and modules. Readers answer leaves only the package
    /// knows, such as `input`, and `valueFrom` naming a reader compares two reads.
    /// `value` is always a value, never read. The context is merged over the
    /// instance's. Conditions can be JSON text. A condition that cannot be
    /// answered, such as a dependency cycle, reports `evaluation_error` and does
    /// not match.
    public func matchConditions(
        _ conditions: AnyValue,
        context: Context = [:],
        options: MatchConditionsOptions = MatchConditionsOptions()
    ) -> Bool {
        matchConditionsHandler(conditions, context, options)
    }

    /// Answers for a package's own entry as a getter evaluates a feature, through every
    /// phase. The request's context is merged over the instance's, and every module's
    /// `beforeEvaluation` runs in registration order with options whose `type` is `.entry`
    /// and whose `entry` names the request's type and key. The body reads with the context
    /// that results, and every condition it matches answers in this one dependency session,
    /// with the entry as the requester of feature and variable leaves. It answers a
    /// `PackageAnswer`, and the evaluation, of type `.entry` with that `entry`, the answer's
    /// reason and its details, goes through every module's `afterEvaluation` and is observed.
    ///
    /// A failure gives reason `.error` with `error` and one `evaluation_error` diagnostic: a
    /// module's in any phase, the body's own, or a condition's that cannot be answered, such as
    /// a dependency cycle. Once a condition has failed, every later one throws the same failure
    /// and the answer is `.error` whatever the body returns. To fail, throw: an answer of
    /// `error` fails as a thrown one. Build the package's result from what comes back, since a
    /// module's `afterEvaluation` may change it.
    public func evaluate(_ request: PackageEvaluationRequest, _ body: (PackageAnswerScope) throws -> PackageAnswer) -> Evaluation {
        evaluateHandler(request, body)
    }

    /// Reads a package's own entry without answering for it, such as a field's description:
    /// the context and `beforeEvaluation` as `evaluate` has them, and the body's result
    /// returned as it is. `afterEvaluation` does not run and nothing is observed. A condition
    /// that fails reports `evaluation_error` and fails only itself. This was `evaluate` until
    /// the evaluation contract.
    public func read<T>(_ request: PackageEvaluationRequest, _ body: (PackageEvaluationScope) -> T) -> T {
        var result: T?
        readHandler(request) { scope in result = body(scope) }
        guard let result else { preconditionFailure("A package evaluation runs its body once") }
        return result
    }
}

public struct FeaturevisorModule: Sendable {
    let id: UUID

    public var name: String?
    public var setup: (@Sendable (FeaturevisorModuleApi) -> Void)?
    /// Runs before every evaluation, a package's included, and may change its options by
    /// returning changed ones, a new context included. What it gets is its own copy, so the
    /// other evaluations of a call never see a change it makes. An error it throws fails the
    /// evaluation, and none of the phase's changes apply.
    public var beforeEvaluation: (@Sendable (EvaluateOptions) throws -> EvaluateOptions)?
    /// Changes the key a feature's users are bucketed by. An error it throws fails the evaluation,
    /// which skips `afterEvaluation` and keeps the call's default.
    public var bucketKey: (@Sendable (ConfigureBucketKeyOptions) throws -> String)?
    /// Changes the bucket a user falls in, from 0 to 100,000. An error it throws fails the
    /// evaluation as one `bucketKey` throws does.
    public var bucketValue: (@Sendable (ConfigureBucketValueOptions) throws -> Int)?
    /// Runs after every evaluation that completes, a package's included, in registration
    /// order, and may replace it by returning another, its own copy changed or a new one. A new
    /// one that names no feature, global variable or entry keeps the key of what was evaluated.
    /// Check `type` before changing one. An error it throws fails the evaluation.
    public var afterEvaluation: (@Sendable (Evaluation, EvaluateOptions) throws -> Evaluation)?
    /// Sees every evaluation the caller gets, errors included, once each, after
    /// `afterEvaluation` and after the evaluation's dependency session has ended, so an
    /// observer that evaluates starts a session of its own. The evaluation is a value, the
    /// caller's own: changing the copy an observer gets changes nothing for anyone else. An
    /// error it throws is reported once per module and datafile as `module_observer_error`,
    /// and the observers after it still observe.
    public var observeEvaluation: (@Sendable (Evaluation, ObserveEvaluationOptions) throws -> Void)?
    public var close: (@Sendable () throws -> Void)?

    public init(
        name: String? = nil,
        setup: (@Sendable (FeaturevisorModuleApi) -> Void)? = nil,
        beforeEvaluation: (@Sendable (EvaluateOptions) throws -> EvaluateOptions)? = nil,
        bucketKey: (@Sendable (ConfigureBucketKeyOptions) throws -> String)? = nil,
        bucketValue: (@Sendable (ConfigureBucketValueOptions) throws -> Int)? = nil,
        afterEvaluation: (@Sendable (Evaluation, EvaluateOptions) throws -> Evaluation)? = nil,
        observeEvaluation: (@Sendable (Evaluation, ObserveEvaluationOptions) throws -> Void)? = nil,
        close: (@Sendable () throws -> Void)? = nil
    ) {
        self.id = UUID()
        self.name = name
        self.setup = setup
        self.beforeEvaluation = beforeEvaluation
        self.bucketKey = bucketKey
        self.bucketValue = bucketValue
        self.afterEvaluation = afterEvaluation
        self.observeEvaluation = observeEvaluation
        self.close = close
    }

    /// Whether the module has a hook evaluations run. A module without one, such as
    /// a package's, takes no part in them.
    var takesPartInEvaluations: Bool {
        beforeEvaluation != nil || bucketKey != nil || bucketValue != nil || afterEvaluation != nil
    }
}

/// A module's `observeEvaluation`, with what reporting its failure needs. Observing iterates these
/// rather than the modules, whose many closures a copy of each would retain and release.
final class ModuleObserver: Sendable {
    let id: UUID
    let name: String?
    let observe: @Sendable (Evaluation, ObserveEvaluationOptions) throws -> Void

    init(_ module: FeaturevisorModule, _ observe: @escaping @Sendable (Evaluation, ObserveEvaluationOptions) throws -> Void) {
        id = module.id
        name = module.name
        self.observe = observe
    }
}

/// The modules evaluations run, read once per phase: those with an evaluation hook, and
/// those that observe. Built when modules change, so a getter with neither checks two counts.
final class ModuleMembership: Sendable {
    let evaluation: [FeaturevisorModule]
    let observers: [ModuleObserver]

    init(_ modules: [FeaturevisorModule]) {
        evaluation = modules.filter(\.takesPartInEvaluations)
        observers = modules.compactMap { module in module.observeEvaluation.map { ModuleObserver(module, $0) } }
    }
}

final class ModulesManager: @unchecked Sendable {
    private var modules: [FeaturevisorModule] = [] {
        // A module is a value, so its hooks cannot change once added.
        didSet { membership = ModuleMembership(modules) }
    }
    /// The modules with hooks, which evaluations run, so a module without any costs them nothing.
    private var membership = ModuleMembership([])
    private var revision: UInt64 = 0
    private let lock = FeaturevisorLock()
    private var closed = false
    private let reportDiagnostic: @Sendable (FeaturevisorDiagnostic, FeaturevisorModule?) -> Void
    private let getModuleApi: @Sendable (FeaturevisorModule) -> FeaturevisorModuleApi
    private let clearModuleDiagnosticSubscriptions: @Sendable (FeaturevisorModule) -> Void

    public init(
        modules: [FeaturevisorModule],
        reportDiagnostic: @escaping @Sendable (FeaturevisorDiagnostic, FeaturevisorModule?) -> Void,
        getModuleApi: @escaping @Sendable (FeaturevisorModule) -> FeaturevisorModuleApi,
        clearModuleDiagnosticSubscriptions: @escaping @Sendable (FeaturevisorModule) -> Void
    ) {
        self.reportDiagnostic = reportDiagnostic
        self.getModuleApi = getModuleApi
        self.clearModuleDiagnosticSubscriptions = clearModuleDiagnosticSubscriptions

        for module in modules {
            _ = add(module)
        }
    }

    @discardableResult
    public func add(_ module: FeaturevisorModule) -> FeaturevisorUnsubscribe? {
        let result = lock.withLock { () -> (added: Bool, duplicate: Bool) in
            guard !closed else { return (false, false) }
            if let name = module.name, modules.contains(where: { $0.name == name }) { return (false, true) }
            modules.append(module)
            revision &+= 1
            return (true, false)
        }
        if result.duplicate {
            reportDiagnostic(
                FeaturevisorDiagnostic(
                    level: .error,
                    code: "duplicate_module",
                    message: "Duplicate module name",
                    moduleName: module.name
                ),
                nil
            )
            return nil
        }
        guard result.added else { return nil }

        module.setup?(getModuleApi(module))

        return { [weak self] in
            guard let self else { return }
            let existed = self.lock.withLock {
                let existed = self.modules.contains(where: { $0.id == module.id })
                self.modules.removeAll(where: { $0.id == module.id })
                if existed { self.revision &+= 1 }
                return existed
            }
            self.clearModuleDiagnosticSubscriptions(module)
            if existed {
                self.closeModule(module)
            }
        }
    }

    public func remove(_ name: String) {
        let removed = lock.withLock {
            let removed = modules.filter { $0.name == name }
            modules.removeAll(where: { $0.name == name })
            if !removed.isEmpty { revision &+= 1 }
            return removed
        }
        for module in removed {
            clearModuleDiagnosticSubscriptions(module)
            closeModule(module)
        }
    }

    public func getAll() -> [FeaturevisorModule] {
        lock.withLock { modules }
    }

    /// The modules evaluations run: those with an evaluation hook.
    func getEvaluationModules() -> [FeaturevisorModule] {
        lock.withLock { membership.evaluation }
    }

    /// The modules with evaluation hooks and the observers, read together where a phase begins.
    func getMembership() -> ModuleMembership {
        lock.withLock { membership }
    }

    /// The modules that observe, read where observing begins.
    func getObservers() -> [ModuleObserver] {
        lock.withLock { membership.observers }
    }

    func getRevision() -> UInt64 { lock.withLock { revision } }

    public func closeAll() {
        let existing = lock.withLock {
            closed = true
            let existing = modules
            modules = []
            if !existing.isEmpty { revision &+= 1 }
            return existing
        }

        for module in existing {
            clearModuleDiagnosticSubscriptions(module)
            closeModule(module)
        }
    }

    private func closeModule(_ module: FeaturevisorModule) {
        do {
            try module.close?()
        } catch {
            reportDiagnostic(
                FeaturevisorDiagnostic(
                    level: .error,
                    code: "module_close_error",
                    message: "Module close failed",
                    moduleName: module.name,
                    originalError: String(describing: error)
                ),
                nil
            )
        }
    }
}
