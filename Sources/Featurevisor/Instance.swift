import Foundation

public struct FeaturevisorOptions: Sendable {
    public var datafile: DatafileContent?
    public var context: Context
    public var logLevel: LogLevel
    public var onDiagnostic: FeaturevisorDiagnosticHandler?
    public var stickyFeatures: StickyFeatures?
    public var stickyVariables: StickyVariables?
    public var modules: [FeaturevisorModule]

    public init(
        datafile: DatafileContent? = nil,
        context: Context = [:],
        logLevel: LogLevel = .info,
        onDiagnostic: FeaturevisorDiagnosticHandler? = nil,
        stickyFeatures: StickyFeatures? = nil,
        stickyVariables: StickyVariables? = nil,
        modules: [FeaturevisorModule] = []
    ) {
        self.datafile = datafile
        self.context = context
        self.logLevel = logLevel
        self.onDiagnostic = onDiagnostic
        self.stickyFeatures = stickyFeatures
        self.stickyVariables = stickyVariables
        self.modules = modules
    }
}

private let emptyDatafile = DatafileContent(schemaVersion: "2", revision: "unknown", segments: [:], features: [:])

private struct ModuleDiagnosticSubscription: Sendable {
    let id: UUID
    let moduleID: UUID
    let handler: FeaturevisorDiagnosticHandler
    let logLevel: LogLevel
}

public final class Featurevisor: @unchecked Sendable {
    private let lock = FeaturevisorLock()
    private var context: Context
    private var logLevel: LogLevel
    private let onDiagnostic: FeaturevisorDiagnosticHandler?
    private var stickyFeatures: StickyFeatures?
    private var stickyVariables: StickyVariables?
    private var stateGeneration: UInt64 = 0
    private var datafileGeneration: UInt64 = 0
    /// The identity of the sticky maps an evaluation begins with. A session compares it only with
    /// the tokens of maps a module puts in their place, which are new each time, and tells this
    /// instance's maps before and after a setter by `stateGeneration`, so one identity serves every
    /// evaluation, where a new random one cost each about 200 ns.
    private let stickyToken = UUID()

    private var datafile: DatafileContent
    private var evaluationData: InstanceEvaluationDataProvider
    private var modulesManager: ModulesManager!
    private var moduleDiagnosticSubscriptions: [ModuleDiagnosticSubscription] = []
    private let diagnosticAudience: EvaluationDiagnosticAudience
    private let emitter: Emitter
    private var closed = false

    fileprivate init(options: FeaturevisorOptions) {
        self.context = options.context
        self.logLevel = options.logLevel
        self.onDiagnostic = options.onDiagnostic
        self.stickyFeatures = options.stickyFeatures
        self.stickyVariables = options.stickyVariables
        self.diagnosticAudience = EvaluationDiagnosticAudience(logLevel: options.logLevel)
        self.emitter = Emitter()
        self.datafile = emptyDatafile
        self.evaluationData = InstanceEvaluationDataProvider(datafile: emptyDatafile, reportDiagnostic: { _ in })

        self.modulesManager = ModulesManager(
            modules: options.modules,
            reportDiagnostic: { [weak self] diagnostic, sourceModule in
                self?.reportDiagnostic(diagnostic, sourceModule: sourceModule)
            },
            getModuleApi: { [weak self] module in
                self?.getModuleApi(module) ?? FeaturevisorModuleApi(
                    getRevision: { "unknown" },
                    onDiagnostic: { _, _ in {} },
                    reportDiagnostic: { _ in }
                )
            },
            clearModuleDiagnosticSubscriptions: { [weak self] module in
                self?.clearModuleDiagnosticSubscriptions(module)
            }
        )

        self.evaluationData = InstanceEvaluationDataProvider(
            datafile: emptyDatafile,
            reportDiagnostic: { [weak self] diagnostic in self?.reportDiagnostic(diagnostic) }
        )

        if let datafile = options.datafile {
            setDatafile(datafile, replace: true)
        }

        reportDiagnostic(FeaturevisorDiagnostic(level: .info, code: "sdk_initialized", message: "SDK initialized"))
    }

    public func setLogLevel(_ level: LogLevel) {
        lock.withLock { logLevel = level }
        diagnosticAudience.setLogLevel(level)
    }

    /// Returns true for accepted datafiles, including unchanged content, or false when closed.
    @discardableResult
    public func setDatafile(_ datafile: DatafileContent, replace: Bool = false) -> Bool {
        guard !lock.withLock({ closed }) else { return false }
        let (datafile, normalizationErrors) = normalizeLegacyDatafile(datafile)
        // Only a datafile_set listener or an info diagnostic receiver reads the details, so only
        // then are they and the dependency closure worked out. Without them the new provider
        // keeps no index nor what deriving one needs, and the next update that is read builds
        // it again from the datafile it has.
        let wantsDetails = emitter.hasListeners(.datafileSet) || receivesDiagnostic(.info)
        var details: [String: AnyValue]?
        let accepted = lock.withLock { () -> Bool in
            guard !closed else { return false }
            let storedDatafile = replace ? datafile : mergeStoredDatafile(existing: self.datafile, incoming: datafile)
            let newInstanceEvaluationDataProvider = InstanceEvaluationDataProvider(
                datafile: storedDatafile,
                reportDiagnostic: { [weak self] diagnostic in self?.reportDiagnostic(diagnostic) },
                previous: evaluationData,
                incoming: datafile,
                replace: replace,
                derivesDependencyIndex: wantsDetails
            )
            if wantsDetails {
                var params = getParamsForDatafileSetEvent(
                    previousInstanceEvaluationDataProvider: evaluationData,
                    newInstanceEvaluationDataProvider: newInstanceEvaluationDataProvider,
                    replace: replace
                )
                params["sections"] = getChangedSections(previous: self.datafile, next: storedDatafile)
                details = params
            }
            self.datafile = storedDatafile
            self.evaluationData = newInstanceEvaluationDataProvider
            stateGeneration &+= 1
            datafileGeneration &+= 1
            return true
        }
        guard accepted else { return false }
        for diagnostic in normalizationErrors { reportDiagnostic(diagnostic) }

        if let details {
            reportDiagnostic(FeaturevisorDiagnostic(level: .info, code: "datafile_set", message: "Datafile set", details: details))
            emitter.trigger(.datafileSet, payload: EventPayload(details))
        }
        return true
    }

    /// Returns false for rejected JSON or when closed, retaining the last accepted datafile.
    @discardableResult
    public func setDatafile(json: String, replace: Bool = false) -> Bool {
        guard lock.withLock({ !closed }) else { return false }
        do {
            return setDatafile(try DatafileContent.fromJSON(json), replace: replace)
        } catch {
            reportDiagnostic(FeaturevisorDiagnostic(
                level: .error,
                code: "invalid_datafile",
                message: "Could not parse datafile",
                originalError: error.localizedDescription
            ))
            return false
        }
    }

    public func setStickyFeatures(_ sticky: StickyFeatures, replace: Bool = false) {
        let values = lock.withLock { () -> (StickyFeatures, StickyFeatures)? in
            guard !closed else { return nil }
            let previous = self.stickyFeatures ?? [:]
            self.stickyFeatures = replace ? sticky : previous.merging(sticky, uniquingKeysWith: { _, new in new })
            stateGeneration &+= 1
            return (previous, self.stickyFeatures ?? [:])
        }
        guard let (previousSticky, newSticky) = values else { return }
        let payload = getParamsForStickyFeaturesSetEvent(previousStickyFeatures: previousSticky, newStickyFeatures: newSticky, replace: replace)
        reportDiagnostic(FeaturevisorDiagnostic(level: .info, code: "sticky_features_set", message: "Sticky features set", details: payload))
        emitter.trigger(.stickyFeaturesSet, payload: EventPayload(payload))
    }

    public func setStickyVariables(_ sticky: StickyVariables, replace: Bool = false) {
        let values = lock.withLock { () -> (StickyVariables, StickyVariables)? in
            guard !closed else { return nil }
            let previous = self.stickyVariables ?? [:]
            self.stickyVariables = replace ? sticky : previous.merging(sticky, uniquingKeysWith: { _, new in new })
            stateGeneration &+= 1
            return (previous, self.stickyVariables ?? [:])
        }
        guard let values else { return }
        let payload = getParamsForStickyVariablesSetEvent(previousStickyVariables: values.0, newStickyVariables: values.1, replace: replace)
        reportDiagnostic(FeaturevisorDiagnostic(level: .info, code: "sticky_variables_set", message: "Sticky variables set", details: payload))
        emitter.trigger(.stickyVariablesSet, payload: EventPayload(payload))
    }

    private func reader() -> InstanceEvaluationDataProvider { lock.withLock { evaluationData } }
    public func getRevision() -> String { reader().getRevision() }
    public func getSchemaVersion() -> String { reader().getSchemaVersion() }
    public func getSegment(_ segmentKey: SegmentKey) -> Segment? { reader().getSegment(segmentKey) }
    public func getFeature(_ featureKey: String) -> Feature? { reader().getFeature(featureKey) }
    public func getFeatureKeys() -> [FeatureKey] { reader().getFeatureKeys() }
    public func getVariableKeys(_ featureKey: FeatureKey? = nil) -> [String] {
        guard let featureKey else { return reader().getGlobalVariableKeys() }
        return reader().getVariableKeys(featureKey)
    }
    public func hasVariations(_ featureKey: FeatureKey) -> Bool { reader().hasVariations(featureKey) }

    @discardableResult
    public func addModule(_ module: FeaturevisorModule) -> FeaturevisorUnsubscribe? {
        guard lock.withLock({ !closed }) else { return nil }
        return modulesManager.add(module)
    }

    public func removeModule(_ name: String) {
        guard lock.withLock({ !closed }) else { return }
        modulesManager.remove(name)
    }

    @discardableResult
    public func on(_ eventName: EventName, callback: @escaping EventCallback) -> FeaturevisorUnsubscribe {
        guard lock.withLock({ !closed }) else { return {} }
        return emitter.on(eventName, callback: callback)
    }

    public func close() {
        let shouldClose = lock.withLock { () -> Bool in
            guard !closed else { return false }
            closed = true
            moduleDiagnosticSubscriptions = []
            return true
        }
        guard shouldClose else { return }
        diagnosticAudience.removeAllSubscriptions()
        reader().closeEntityCache()
        modulesManager.closeAll()
        emitter.clearAll()
    }

    private func reportDiagnostic(_ diagnostic: FeaturevisorDiagnostic, sourceModule: FeaturevisorModule? = nil) {
        let snapshot = lock.withLock { (moduleDiagnosticSubscriptions, logLevel, onDiagnostic) }
        for subscription in snapshot.0 {
            if let sourceModule, subscription.moduleID == sourceModule.id {
                continue
            }
            if shouldLogDiagnostic(currentLevel: subscription.logLevel, diagnosticLevel: diagnostic.level) {
                subscription.handler(diagnostic)
            }
        }

        if shouldLogDiagnostic(currentLevel: snapshot.1, diagnosticLevel: diagnostic.level) {
            if let onDiagnostic = snapshot.2 {
                onDiagnostic(diagnostic)
            } else {
                writeDiagnosticToConsole(diagnostic)
            }
        }

        if diagnostic.level == .error {
            var normalized: [String: AnyValue] = [
                "level": .string(String(describing: diagnostic.level)),
                "code": .string(diagnostic.code),
                "message": .string(diagnostic.message),
                "details": .object(diagnostic.details),
            ]
            if let module = diagnostic.module { normalized["module"] = .string(module) }
            if let moduleName = diagnostic.moduleName { normalized["moduleName"] = .string(moduleName) }
            if let originalError = diagnostic.originalError { normalized["originalError"] = .string(originalError) }
            emitter.trigger(.error, payload: EventPayload(["diagnostic": .object(normalized)]))
        }
    }

    private func getModuleApi(_ module: FeaturevisorModule) -> FeaturevisorModuleApi {
        var api = FeaturevisorModuleApi(
            getRevision: { [weak self] in
                self?.getRevision() ?? "unknown"
            },
            onDiagnostic: { [weak self] handler, options in
                guard let self else { return {} }
                let subscription = ModuleDiagnosticSubscription(
                    id: UUID(),
                    moduleID: module.id,
                    handler: handler,
                    logLevel: options.logLevel
                )
                let added = self.lock.withLock { () -> Bool in
                    guard !self.closed else { return false }
                    self.moduleDiagnosticSubscriptions.append(subscription)
                    return true
                }
                guard added else { return {} }
                self.diagnosticAudience.addSubscription(id: subscription.id, logLevel: subscription.logLevel)

                return { [weak self] in
                    guard let self else { return }
                    self.lock.withLock {
                        self.moduleDiagnosticSubscriptions.removeAll(where: { $0.id == subscription.id })
                    }
                    self.diagnosticAudience.removeSubscription(id: subscription.id)
                }
            },
            reportDiagnostic: { [weak self] diagnostic in
                var moduleDiagnostic = diagnostic
                if let name = module.name {
                    moduleDiagnostic.module = name
                }
                self?.reportDiagnostic(moduleDiagnostic, sourceModule: module)
            },
            getEntry: { [weak self] section, key in
                guard let self else { return nil }
                return self.lock.withLock { self.datafile.section(section)?[key] }
            },
            getEntryKeys: { [weak self] section in
                guard let self else { return [] }
                return self.lock.withLock { self.datafile.section(section).map { Array($0.keys) } ?? [] }
            },
            findUnsupportedCondition: { conditions, readers in
                // Text that is no JSON, such as a segment key, is a construct every SDK knows.
                var tree = conditions
                if case .string(let text) = conditions {
                    guard let first = text.unicodeScalars.first(where: { !$0.properties.isWhitespace }), first == "{" || first == "[" || first == "\"",
                          let parsed = try? JSONDecoder().decode(AnyValue.self, from: Data(text.utf8)) else { return nil }
                    tree = parsed
                }
                return findUnsupportedCondition(tree, readers: readers)
            },
            matchConditions: { [weak self] conditions, context, options in
                self?.matchPackageConditions(conditions, context: context, options: options, module: module) ?? false
            },
            read: { [weak self] request, body in
                guard let self else {
                    body(PackageEvaluationScope(context: request.context, matchConditions: { _, _ in false }))
                    return
                }
                self.readPackage(request, body)
            },
            evaluate: { [weak self] request, body in
                guard let self else { return answerWithoutModules(request, body) }
                return self.answerPackage(request, body)
            }
        )
        api.getDatafileGeneration = { [weak self] in
            guard let self else { return 0 }
            return self.lock.withLock { self.datafileGeneration }
        }
        api.getGeneration = { [weak self] in
            guard let self else { return 0 }
            // Both only grow, so their sum does.
            return self.lock.withLock { self.stateGeneration } &+ self.modulesManager.getRevision()
        }
        return api
    }

    /// The options a package's evaluation of its own entry begins with, in a session of its own
    /// whose requester is the entry.
    private func packageOptions(_ request: PackageEvaluationRequest) -> EvaluateOptions {
        let entry = DependencyEntry(type: request.type, key: request.key)
        return EvaluateOptions(type: .entry, dependencies: dependencies(request.context), dependencyOf: DependencyOf(entry: entry), entry: entry)
    }

    /// A package's own entry, read with the module phases a getter runs before evaluating:
    /// the body's result is returned, nothing answers, and nothing is observed.
    private func readPackage(
        _ request: PackageEvaluationRequest,
        _ body: (PackageEvaluationScope) -> Void
    ) {
        let options = packageOptions(request)
        let session = options.dependencies.session
        // One session for every condition the package answers in this evaluation.
        let ownsRoot = session.beginRoot(options.dependencyOf!)
        let stickySource = options.dependencies.stickySource
        defer {
            if ownsRoot {
                session.endRoot()
                stickySource?.clear()
            }
        }
        let evaluated: EvaluateOptions
        do {
            evaluated = try beforeModules(options)
        } catch {
            // The read goes on with the options from before the phase.
            evaluated = options
            reportDiagnostic(FeaturevisorDiagnostic(
                level: .error,
                code: "evaluation_error",
                message: "beforeEvaluation failed",
                originalError: errorText(error),
                details: ["type": .string(request.type), "key": .string(request.key)]
            ))
        }
        body(PackageEvaluationScope(
            context: evaluated.dependencies.context,
            matchConditions: { [weak self] conditions, readers in
                do {
                    let matched = try packageConditionsAreMatched(conditions, options: evaluated, readers: readers)
                    try session.throwIfFatal()
                    return matched
                } catch {
                    session.clearFatal()
                    self?.reportPackageError(error, type: request.type, key: request.key)
                    return false
                }
            },
            read: { [weak self] source in
                do {
                    let value = try packageRead(source, options: evaluated)
                    try session.throwIfFatal()
                    return value
                } catch {
                    session.clearFatal()
                    self?.reportPackageError(error, message: "read failed", type: request.type, key: request.key)
                    return nil
                }
            }
        ))
    }

    /// A package's answer for its own entry, through every phase: `beforeEvaluation`, the body,
    /// `afterEvaluation` and, once the session has ended, `observeEvaluation`. The first failure,
    /// in any phase, is kept, and the evaluation answers `.error` with it.
    ///
    /// Where no module takes part in evaluations, nothing is made for the body until it asks: the
    /// context copy, the session and the options come with the first condition or read, so a
    /// package whose rules read nothing pays for none of them.
    private func answerPackage(
        _ request: PackageEvaluationRequest,
        _ body: (PackageAnswerScope) throws -> PackageAnswer
    ) -> Evaluation {
        let entry = DependencyEntry(type: request.type, key: request.key)
        var state: PackageAnswerState?
        var evaluation: Evaluation
        // The observers as the after phase found them, kept while no afterEvaluation runs.
        var observers: [ModuleObserver]?
        // The options as asked for, before any module's `beforeEvaluation`, which a failed phase falls back to.
        var asked: EvaluateOptions?
        var askedOwns = false
        do {
            let scope: PackageAnswerState
            if modulesManager.getEvaluationModules().isEmpty {
                // Nothing took part before the body, and these options are read from the instance
                // when needed, so there is nothing to run or refresh.
                scope = PackageAnswerState(make: { [unowned self] in self.packageOptions(request) },
                                           context: { [unowned self] in self.getContext(request.context) })
            } else {
                let options = packageOptions(request)
                asked = options
                askedOwns = options.dependencies.session.beginRoot(options.dependencyOf!)
                scope = PackageAnswerState(options: try beforeModules(options), ownsRoot: askedOwns)
                askedOwns = false
            }
            state = scope
            let answer = try body(PackageAnswerScope(context: [:], state: scope))
            // A failed condition fails the answer whatever the body did with it.
            if let failure = scope.failure { throw failure }
            // An error is thrown, so it has its error and its diagnostic, and afterEvaluation never gets it.
            if answer.reason == "error" { throw PackageAnswerError(type: request.type, key: request.key) }
            // Text naming one of the SDK's own reasons is that reason, so a `switch` matches it.
            evaluation = Evaluation(entry: entry, reason: EvaluationReason(rawValue: answer.reason) ?? .package(answer.reason), details: answer.details)
            let membership = modulesManager.getMembership()
            observers = membership.observers
            for module in membership.evaluation {
                guard let after = module.afterEvaluation else { continue }
                observers = nil
                evaluation = try after(evaluation, scope.options)
                // A new evaluation keeps the entry's key, before the next module or an observer sees it.
                evaluation.keepKey(of: asked ?? scope.options)
            }
        } catch {
            observers = nil
            let failure = state?.failure ?? error
            evaluation = Evaluation(entry: entry, reason: .error, error: errorText(failure))
            // Every subscriber hears it, the package's own module included, as in JavaScript.
            reportDiagnostic(FeaturevisorDiagnostic(
                level: .error,
                code: "evaluation_error",
                message: "Package evaluation failed",
                originalError: errorText(failure),
                details: ["type": .string(request.type), "key": .string(request.key)]
            ))
        }
        let observing = observers ?? modulesManager.getObservers()
        // Observers see the context the modules left, so the options exist for them.
        if !observing.isEmpty, let state, !state.isMade { _ = state.options }
        state?.end()
        if askedOwns, let asked {
            // A module's `beforeEvaluation` failed, so no state holds the root.
            asked.dependencies.session.endRoot()
            asked.dependencies.stickySource?.clear()
        }
        if !observing.isEmpty, let state, state.isMade {
            // The context the modules left, or the one it began with when their phase failed.
            let options = state.options
            observe(evaluation, by: observing, source: .application, context: options.dependencies.context, dependencies: options.dependencies)
        } else if !observing.isEmpty, let asked {
            observe(evaluation, by: observing, source: .application, context: asked.dependencies.context, dependencies: asked.dependencies)
        }
        return evaluation
    }

    /// A package's condition that could not be answered, reported by the instance, as JavaScript
    /// reports it, so every subscriber hears it, the calling module's own included.
    private func reportPackageError(_ error: Error, message: String = "matchConditions failed", type: String, key: String?) {
        var details: [String: AnyValue] = ["type": .string(type)]
        if let key { details["key"] = .string(key) }
        reportDiagnostic(FeaturevisorDiagnostic(
            level: .error,
            code: "evaluation_error",
            message: message,
            originalError: errorText(error),
            details: details
        ))
    }

    /// A package's conditions, answered in one dependency session of their own,
    /// whose feature and variable leaves read as dependencies of the package's entry.
    private func matchPackageConditions(
        _ conditions: AnyValue,
        context: Context,
        options: MatchConditionsOptions,
        module: FeaturevisorModule
    ) -> Bool {
        let type = options.type ?? module.name ?? "package"
        let dependencies = dependencies(context)
        let identity = DependencyOf(entry: DependencyEntry(type: type, key: options.key))
        let session = dependencies.session
        let ownsRoot = session.beginRoot(identity)
        defer {
            if ownsRoot {
                session.endRoot()
                dependencies.stickySource?.clear()
            }
        }
        do {
            let matched = try packageConditionsAreMatched(
                conditions,
                options: EvaluateOptions(type: .entry, dependencies: dependencies, dependencyOf: identity, entry: identity.entry),
                readers: options.readers
            )
            try session.throwIfFatal()
            return matched
        } catch {
            reportPackageError(error, type: type, key: options.key)
            return false
        }
    }

    private func clearModuleDiagnosticSubscriptions(_ module: FeaturevisorModule) {
        let removed = lock.withLock { () -> [UUID] in
            let removed = moduleDiagnosticSubscriptions.filter { $0.moduleID == module.id }.map(\.id)
            moduleDiagnosticSubscriptions.removeAll(where: { $0.moduleID == module.id })
            return removed
        }
        for id in removed { diagnosticAudience.removeSubscription(id: id) }
    }

    public func setContext(_ context: Context, replace: Bool = false) {
        // Only a listener or a debug diagnostic receiver reads the changed keys, so only then
        // are they worked out.
        let wantsKeys = emitter.hasListeners(.contextSet) || receivesDiagnostic(.debug)
        let update = lock.withLock { () -> (Context, Context)? in
            guard !closed else { return nil }
            let previous = self.context
            self.context = replace ? context : self.context.merging(context, uniquingKeysWith: { _, new in new })
            stateGeneration &+= 1
            return (previous, self.context)
        }
        guard let (previousContext, newContext) = update else { return }
        var details: [String: AnyValue] = [
            "context": .object(newContext),
            "replaced": .bool(replace),
        ]
        if wantsKeys {
            let keys = getChangedContextKeys(previous: previousContext, next: newContext, incoming: replace ? nil : context)
            details["keys"] = .array(keys.map { .string($0) })
        }
        emitter.trigger(.contextSet, payload: EventPayload(details))
        reportDiagnostic(FeaturevisorDiagnostic(
            level: .debug,
            code: "context_set",
            message: replace ? "Context replaced" : "Context updated",
            details: details
        ))
    }

    /// Whether a diagnostic of the level reaches anyone: a module's handler, onDiagnostic or the console.
    private func receivesDiagnostic(_ level: LogLevel) -> Bool {
        let snapshot = lock.withLock { (moduleDiagnosticSubscriptions, logLevel) }
        return shouldLogDiagnostic(currentLevel: snapshot.1, diagnosticLevel: level)
            || snapshot.0.contains { shouldLogDiagnostic(currentLevel: $0.logLevel, diagnosticLevel: level) }
    }

    public func getContext(_ context: Context? = nil) -> Context {
        lock.withLock {
            guard let context else { return self.context }
            return self.context.merging(context, uniquingKeysWith: { _, new in new })
        }
    }

    public func spawn(_ context: Context = [:], options: SpawnOptions = SpawnOptions()) -> FeaturevisorChildInstance {
        FeaturevisorChildInstance(parent: self, context: getContext(context), stickyFeatures: options.stickyFeatures, stickyVariables: options.stickyVariables)
    }

    func stickyState() -> StickyStateSnapshot {
        lock.withLock { StickyStateSnapshot(features: stickyFeatures, variables: stickyVariables, generation: String(stateGeneration), evaluationData: evaluationData) }
    }

    private func dependencies(_ context: Context, options: OverrideOptions = OverrideOptions()) -> EvaluateDependencies {
        let snapshot = lock.withLock {
            return (
                self.context.merging(context, uniquingKeysWith: { _, new in new }),
                evaluationData,
                options.stickyFeatures ?? stickyFeatures,
                options.stickyVariables ?? stickyVariables
            )
        }
        let source = options.stickySource ?? StickySourceHandle { [weak self] in
            self?.stickyState() ?? StickyStateSnapshot(features: nil, variables: nil, generation: "closed")
        }
        var dependencies = EvaluateDependencies(
            context: snapshot.0,
            reportDiagnostic: { [weak self] diagnostic in
                self?.reportDiagnostic(diagnostic)
            },
            diagnosticAudience: diagnosticAudience,
            modulesManager: modulesManager,
            evaluationData: snapshot.1,
            stickyFeatures: snapshot.2,
            stickyVariables: snapshot.3,
            defaultVariationValue: options.defaultVariationValue,
            defaultVariableValue: options.defaultVariableValue,
            stickySource: source,
            inheritedStickyFeatures: options.stickySource != nil || options.stickyFeatures == nil,
            inheritedStickyVariables: options.stickySource != nil || options.stickyVariables == nil,
            stickyFeaturesToken: stickyToken
        )
        dependencies.bulk = options.bulk
        return dependencies
    }

    public func evaluateFlag(_ featureKey: FeatureKey, context: Context = [:], options: OverrideOptions = OverrideOptions()) -> Evaluation {
        evaluateWithModules(EvaluateOptions(type: .flag, featureKey: featureKey, dependencies: dependencies(context, options: options)))
    }

    public func isEnabled(_ featureKey: FeatureKey, _ context: Context = [:], _ options: OverrideOptions = OverrideOptions()) -> Bool {
        evaluateFlag(featureKey, context: context, options: options).enabled == true
    }

    public func evaluateVariation(_ featureKey: FeatureKey, context: Context = [:], options: OverrideOptions = OverrideOptions()) -> Evaluation {
        evaluateWithModules(EvaluateOptions(type: .variation, featureKey: featureKey, dependencies: dependencies(context, options: options)))
    }

    public func getVariation(_ featureKey: FeatureKey, _ context: Context = [:], _ options: OverrideOptions = OverrideOptions()) -> VariationValue? {
        evaluateVariation(featureKey, context: context, options: options).variationValue
    }

    public func evaluateVariable(_ featureKey: FeatureKey, _ variableKey: VariableKey, context: Context = [:], options: OverrideOptions = OverrideOptions()) -> Evaluation {
        evaluateWithModules(EvaluateOptions(type: .variable, featureKey: featureKey, variableKey: variableKey, dependencies: dependencies(context, options: options)))
    }

    public func evaluateVariable(_ variableKey: VariableKey, context: Context = [:], options: OverrideOptions = OverrideOptions()) -> Evaluation {
        evaluateWithModules(EvaluateOptions(type: .variable, variableKey: variableKey, globalVariable: true, dependencies: dependencies(context, options: options)))
    }

    public func getVariable(_ variableKey: VariableKey, _ context: Context = [:], _ options: OverrideOptions = OverrideOptions()) -> VariableValue? {
        let evaluation = evaluateVariable(variableKey, context: context, options: options)
        let value = evaluation.reason == .conditionsUnmet && evaluation.globalVariable?.compose != nil
            ? evaluation.variableValue : evaluation.variableValue ?? options.defaultVariableValue
        if evaluation.globalVariable?.compose == nil, evaluation.globalVariable?.type == "json", case .string(let json)? = value {
            do {
                return try JSONDecoder().decode(AnyValue.self, from: Data(json.utf8))
            } catch {
                reportDiagnostic(FeaturevisorDiagnostic(
                    level: .error,
                    code: "evaluation_error",
                    message: "getVariable failed",
                    originalError: error.localizedDescription,
                    details: ["variableKey": .string(variableKey)]
                ))
                return nil
            }
        }
        return value
    }

    public func getVariableBoolean(_ variableKey: VariableKey, _ context: Context = [:], _ options: OverrideOptions = OverrideOptions()) -> Bool? { getValueByType(getVariable(variableKey, context, options), fieldType: "boolean")?.asBool() }
    public func getVariableString(_ variableKey: VariableKey, _ context: Context = [:], _ options: OverrideOptions = OverrideOptions()) -> String? { getValueByType(getVariable(variableKey, context, options), fieldType: "string")?.asString() }
    public func getVariableInteger(_ variableKey: VariableKey, _ context: Context = [:], _ options: OverrideOptions = OverrideOptions()) -> Int? { getValueByType(getVariable(variableKey, context, options), fieldType: "integer")?.asInt() }
    public func getVariableDouble(_ variableKey: VariableKey, _ context: Context = [:], _ options: OverrideOptions = OverrideOptions()) -> Double? { getValueByType(getVariable(variableKey, context, options), fieldType: "double")?.asDouble() }
    public func getVariableArray(_ variableKey: VariableKey, _ context: Context = [:], _ options: OverrideOptions = OverrideOptions()) -> [AnyValue]? { getValueByType(getVariable(variableKey, context, options), fieldType: "array")?.asArray() }
    public func getVariableObject(_ variableKey: VariableKey, _ context: Context = [:], _ options: OverrideOptions = OverrideOptions()) -> [String: AnyValue]? { getValueByType(getVariable(variableKey, context, options), fieldType: "object")?.asObject() }
    public func getVariableJSON(_ variableKey: VariableKey, _ context: Context = [:], _ options: OverrideOptions = OverrideOptions()) -> AnyValue? { getVariable(variableKey, context, options) }

    public func getVariable(_ featureKey: FeatureKey, _ variableKey: VariableKey, _ context: Context = [:], _ options: OverrideOptions = OverrideOptions()) -> VariableValue? {
        let evaluation = evaluateVariable(featureKey, variableKey, context: context, options: options)
        if evaluation.variableSchema?.type == "json", case .string(let jsonString)? = evaluation.variableValue {
            do {
                return try JSONDecoder().decode(AnyValue.self, from: Data(jsonString.utf8))
            } catch {
                reportDiagnostic(FeaturevisorDiagnostic(
                    level: .error,
                    code: "evaluation_error",
                    message: "getVariable failed",
                    originalError: error.localizedDescription,
                    details: [
                        "featureKey": .string(featureKey),
                        "variableKey": .string(variableKey),
                    ]
                ))
                return nil
            }
        }
        return evaluation.variableValue
    }

    public func getVariableBoolean(_ featureKey: FeatureKey, _ variableKey: VariableKey, _ context: Context = [:], _ options: OverrideOptions = OverrideOptions()) -> Bool? {
        getValueByType(getVariable(featureKey, variableKey, context, options), fieldType: "boolean")?.asBool()
    }

    public func getVariableString(_ featureKey: FeatureKey, _ variableKey: VariableKey, _ context: Context = [:], _ options: OverrideOptions = OverrideOptions()) -> String? {
        getValueByType(getVariable(featureKey, variableKey, context, options), fieldType: "string")?.asString()
    }

    public func getVariableInteger(_ featureKey: FeatureKey, _ variableKey: VariableKey, _ context: Context = [:], _ options: OverrideOptions = OverrideOptions()) -> Int? {
        getValueByType(getVariable(featureKey, variableKey, context, options), fieldType: "integer")?.asInt()
    }

    public func getVariableDouble(_ featureKey: FeatureKey, _ variableKey: VariableKey, _ context: Context = [:], _ options: OverrideOptions = OverrideOptions()) -> Double? {
        getValueByType(getVariable(featureKey, variableKey, context, options), fieldType: "double")?.asDouble()
    }

    public func getVariableArray(_ featureKey: FeatureKey, _ variableKey: VariableKey, _ context: Context = [:], _ options: OverrideOptions = OverrideOptions()) -> [AnyValue]? {
        getValueByType(getVariable(featureKey, variableKey, context, options), fieldType: "array")?.asArray()
    }

    public func getVariableObject(_ featureKey: FeatureKey, _ variableKey: VariableKey, _ context: Context = [:], _ options: OverrideOptions = OverrideOptions()) -> [String: AnyValue]? {
        getValueByType(getVariable(featureKey, variableKey, context, options), fieldType: "object")?.asObject()
    }

    public func getVariableJSON(_ featureKey: FeatureKey, _ variableKey: VariableKey, _ context: Context = [:], _ options: OverrideOptions = OverrideOptions()) -> AnyValue? {
        getVariable(featureKey, variableKey, context, options)
    }

    public func getFeatureEvaluations(_ context: Context = [:], _ featureKeys: [FeatureKey] = [], _ options: OverrideOptions = OverrideOptions()) -> EvaluatedFeatures {
        var result: EvaluatedFeatures = [:]
        let reader = reader()
        let targetKeys = featureKeys.isEmpty ? reader.getFeatureKeys() : featureKeys
        // Its own reads, which observers see as bulk.
        var read = options
        read.bulk = true
        for key in targetKeys {
            let enabled = isEnabled(key, context, read)
            // A variation only for a feature that has them, as JavaScript reads it.
            let variation = reader.hasVariations(key) ? getVariation(key, context, read) : nil
            var variables: [VariableKey: VariableValue] = [:]
            for variableKey in reader.getVariableKeys(key) {
                if let value = getVariable(key, variableKey, context, read) {
                    variables[variableKey] = value
                }
            }
            result[key] = EvaluatedFeature(enabled: enabled, variation: variation, variables: variables.isEmpty ? nil : variables)
        }
        return result
    }


    public func getVariableEvaluations(_ context: Context = [:], _ variableKeys: [VariableKey] = [], _ options: OverrideOptions = OverrideOptions()) -> EvaluatedVariables {
        var result: EvaluatedVariables = [:]
        let keys = variableKeys.isEmpty ? reader().getGlobalVariableKeys() : variableKeys
        // Its own reads, which observers see as bulk.
        var read = options
        read.bulk = true
        for key in keys { if let value = getVariable(key, context, read) { result[key] = value } }
        return result
    }
}

private func mergeStoredDatafile(existing: DatafileContent, incoming: DatafileContent) -> DatafileContent {
    DatafileContent(
        schemaVersion: incoming.schemaVersion,
        revision: incoming.revision,
        featurevisorVersion: incoming.featurevisorVersion,
        segments: existing.segments.merging(incoming.segments, uniquingKeysWith: { _, new in new }),
        features: existing.features.merging(incoming.features, uniquingKeysWith: { _, new in new }),
        variables: (existing.variables ?? [:]).merging(incoming.variables ?? [:], uniquingKeysWith: { _, new in new }),
        sections: mergeSections(existing.sections, incoming.sections)
    )
}

/// Sections merge by entry, as segments do. A top level value that is not an object is replaced whole.
private func mergeSections(_ existing: [String: AnyValue], _ incoming: [String: AnyValue]) -> [String: AnyValue] {
    if incoming.isEmpty { return existing }
    var merged = existing
    for (key, value) in incoming {
        if case .object(let current)? = merged[key], case .object(let next) = value {
            merged[key] = .object(current.merging(next, uniquingKeysWith: { _, new in new }))
        } else {
            merged[key] = value
        }
    }
    return merged
}

/// The changed entries of every section in either datafile, by hash: added,
/// changed or, on replace, removed. The first datafile reports every entry.
func getChangedSections(previous: DatafileContent, next: DatafileContent) -> AnyValue {
    var names = Set<String>()
    for (key, value) in previous.sections { if case .object = value { names.insert(key) } }
    for (key, value) in next.sections { if case .object = value { names.insert(key) } }
    var sections: [String: AnyValue] = [:]
    for name in names {
        let before = previous.section(name) ?? [:]
        let after = next.section(name) ?? [:]
        var keys: [String] = []
        if before.isEmpty {
            keys = Array(after.keys)
        } else {
            for (key, entry) in before {
                let previousHash = entryHash(entry)
                let nextHash = after[key].flatMap(entryHash)
                if after[key] == nil || previousHash?.isEmpty != false || nextHash?.isEmpty != false || previousHash != nextHash {
                    keys.append(key)
                }
            }
            for key in after.keys where before[key] == nil { keys.append(key) }
        }
        sections[name] = .array(keys.sorted().map { .string($0) })
    }
    return .object(sections)
}

private func entryHash(_ entry: AnyValue) -> String? {
    if case .object(let fields) = entry, case .string(let hash)? = fields["hash"] { return hash }
    return nil
}

/// A package's body answered `error`, which it should throw instead.
struct PackageAnswerError: LocalizedError {
    let type: String
    let key: String
    var errorDescription: String? {
        "The body of evaluate for \(type) \"\(key)\" answered error. Throw the error instead."
    }
}

public func createFeaturevisor(_ options: FeaturevisorOptions = FeaturevisorOptions()) -> Featurevisor {
    Featurevisor(options: options)
}
