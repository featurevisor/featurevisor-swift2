import Foundation

struct StickyStateSnapshot: Sendable {
    let features: StickyFeatures?
    let variables: StickyVariables?
    let generation: String
    var evaluationData: InstanceEvaluationDataProvider? = nil
}

final class StickySourceHandle: @unchecked Sendable {
    private let lock = FeaturevisorLock()
    private var read: (@Sendable () -> StickyStateSnapshot)?

    init(_ read: @escaping @Sendable () -> StickyStateSnapshot) { self.read = read }
    func current() -> StickyStateSnapshot? { lock.withLock { read?() } }
    func clear() { lock.withLock { read = nil } }
}

public struct EvaluateDependencies: Sendable {
    public var context: Context
    var reportDiagnostic: @Sendable (FeaturevisorDiagnostic) -> Void
    var diagnosticAudience: EvaluationDiagnosticAudience
    var modulesManager: ModulesManager
    var evaluationData: InstanceEvaluationDataProvider
    var inheritedEvaluationData = true
    public var stickyFeatures: StickyFeatures? { didSet { if !refreshingSticky { stickyFeaturesToken = UUID() } } }
    public var stickyVariables: StickyVariables? { didSet { if !refreshingSticky { stickyVariablesToken = UUID() } } }
    var stickyFeaturesToken: UUID
    var stickyVariablesToken: UUID
    private var refreshingSticky = false
    var stickySource: StickySourceHandle?
    var inheritedStickyFeatures = false
    var inheritedStickyVariables = false
    public var defaultVariationValue: VariationValue?
    public var defaultVariableValue: VariableValue?
    var session: EvaluationSession
    /// Set on the reads a bulk getter makes itself, which observers see as `bulk`. It goes down
    /// the call, never on the instance, so another thread's read or an observer's own is not.
    var bulk = false

    init(
        context: Context,
        reportDiagnostic: @escaping @Sendable (FeaturevisorDiagnostic) -> Void,
        diagnosticAudience: EvaluationDiagnosticAudience,
        modulesManager: ModulesManager,
        evaluationData: InstanceEvaluationDataProvider,
        stickyFeatures: StickyFeatures? = nil,
        stickyVariables: StickyVariables? = nil,
        defaultVariationValue: VariationValue? = nil,
        defaultVariableValue: VariableValue? = nil,
        session: EvaluationSession = EvaluationSession(),
        stickySource: StickySourceHandle? = nil,
        inheritedStickyFeatures: Bool = false,
        inheritedStickyVariables: Bool = false,
        stickyFeaturesToken: UUID = UUID(),
        stickyVariablesToken: UUID? = nil
    ) {
        self.context = context
        self.reportDiagnostic = reportDiagnostic
        self.diagnosticAudience = diagnosticAudience
        self.modulesManager = modulesManager
        self.evaluationData = evaluationData
        self.stickyFeatures = stickyFeatures
        self.stickyVariables = stickyVariables
        self.stickyFeaturesToken = stickyFeaturesToken
        // Tokens are compared only within their own sticky domain. One fresh
        // identity can seed both domains until either property is replaced.
        self.stickyVariablesToken = stickyVariablesToken ?? stickyFeaturesToken
        self.stickySource = stickySource
        self.inheritedStickyFeatures = inheritedStickyFeatures
        self.inheritedStickyVariables = inheritedStickyVariables
        self.defaultVariationValue = defaultVariationValue
        self.defaultVariableValue = defaultVariableValue
        self.session = session
    }

    mutating func refreshSticky() {
        guard let state = stickySource?.current() else { return }
        if inheritedEvaluationData, let currentData = state.evaluationData { evaluationData = currentData }
        // Refresh owner values without treating the refresh as a module replacement.
        refreshingSticky = true
        defer { refreshingSticky = false }
        if inheritedStickyFeatures { stickyFeatures = state.features }
        if inheritedStickyVariables { stickyVariables = state.variables }
    }
}

public struct EvaluateOptions: Sendable {
    public var type: EvaluationType
    public var featureKey: FeatureKey
    public var variableKey: VariableKey?
    public var globalVariable: Bool
    public var dependencies: EvaluateDependencies
    public var dependencyOf: DependencyOf?
    public var dependencyPurpose: String?
    /// The package's entry, such as type `schema` and key `signUp`, when `type` is
    /// `.entry`, so a module's `beforeEvaluation` knows what is evaluated.
    public var entry: DependencyEntry?

    init(type: EvaluationType, featureKey: FeatureKey = "", variableKey: VariableKey? = nil, globalVariable: Bool = false, dependencies: EvaluateDependencies, dependencyOf: DependencyOf? = nil, entry: DependencyEntry? = nil) {
        self.entry = entry
        self.type = type
        self.featureKey = featureKey
        self.variableKey = variableKey
        self.globalVariable = globalVariable
        self.dependencies = dependencies
        self.dependencyOf = dependencyOf
    }
}

/// Runs every module's `beforeEvaluation` in registration order, as a getter and a
/// package evaluation do, keeping the session, the requester and what each module's
/// options would otherwise lose. The phase applies whole or not at all: when a module
/// throws, the error goes up and the options the caller holds stay as they were.
func beforeModules(_ options: EvaluateOptions) throws -> EvaluateOptions {
    let session = options.dependencies.session
    var updated = options
    for module in options.dependencies.modulesManager.getEvaluationModules() {
        if let before = module.beforeEvaluation {
            let previousData = updated.dependencies.evaluationData
            let previousFeaturesToken = updated.dependencies.stickyFeaturesToken
            let previousVariablesToken = updated.dependencies.stickyVariablesToken
            updated = try before(updated)
            updated.dependencies.session = session
            updated.dependencyOf = options.dependencyOf
            updated.dependencyPurpose = options.dependencyPurpose
            updated.entry = options.entry
            if previousData !== updated.dependencies.evaluationData { updated.dependencies.inheritedEvaluationData = false }
            if updated.dependencies.stickyFeaturesToken != previousFeaturesToken { updated.dependencies.inheritedStickyFeatures = false }
            if updated.dependencies.stickyVariablesToken != previousVariablesToken { updated.dependencies.inheritedStickyVariables = false }
        }
    }
    if updated.globalVariable || updated.dependencyOf != nil { updated.dependencies.refreshSticky() }
    return updated
}

func evaluateWithModules(_ options: EvaluateOptions) -> Evaluation {
    let session = options.dependencies.session
    let ownsRoot = session.beginRoot(DependencyOf(options))
    // The options after every beforeEvaluation, which name the evaluation, and give observers the
    // context the modules left. The phase applies whole or not at all, so a failure in it names
    // the evaluation as asked.
    let named: EvaluateOptions
    do {
        named = try beforeModules(options)
    } catch {
        return evaluationFailed(error, options: options, named: options, ownsRoot: ownsRoot)
    }
    var evaluation: Evaluation
    do {
        session.updateCurrent(DependencyOf(named))

        evaluation = try evaluate(named)
        try session.throwIfFatal()
    } catch {
        // A failure while evaluating, such as a bucket key hook's, skips afterEvaluation and keeps
        // the call's default, as a completed evaluation does. A dependency's fails the whole call.
        return evaluationFailed(error, options: options, named: named, ownsRoot: ownsRoot, keepsDefault: !isDependencyFailure(error))
    }
    if evaluation.type == .variation, evaluation.variationValue == nil, evaluation.variation == nil,
       let defaultVariation = named.dependencies.defaultVariationValue {
        evaluation.variationValue = defaultVariation
    }
    if evaluation.type == .variable, evaluation.variableValue == nil,
       !(evaluation.reason == .conditionsUnmet && evaluation.globalVariable?.compose != nil),
       let defaultVariable = named.dependencies.defaultVariableValue {
        evaluation.variableValue = defaultVariable
    }
    // The observers as the after phase found them, kept while no afterEvaluation runs, since
    // nothing else runs between there and observing. A hook that ran may have changed them.
    let membership: ModuleMembership
    var hooked = false
    do {
        // The instance's own modules, from the options the call began with, whatever a module's options hold.
        membership = options.dependencies.modulesManager.getMembership()
        for module in membership.evaluation {
            guard let after = module.afterEvaluation else { continue }
            hooked = true
            evaluation = try after(evaluation, named)
            // A new evaluation keeps the key, before the next module or an observer sees it.
            evaluation.keepKey(of: named)
        }
    } catch {
        return evaluationFailed(error, options: options, named: named, ownsRoot: ownsRoot)
    }
    if ownsRoot {
        session.endRoot()
        options.dependencies.stickySource?.clear()
    }
    let observers = hooked ? options.dependencies.modulesManager.getObservers() : membership.observers
    if !observers.isEmpty {
        observe(evaluation, by: observers, source: sourceOf(options), context: named.dependencies.context, dependencies: options.dependencies)
    }
    return evaluation
}

/// A failed evaluation, named by `named`, the options after every `beforeEvaluation` that applied,
/// once its session has ended, observed unless it is a dependency whose failure fails the
/// evaluation that asked for it, which is seen through that one.
@inline(never)
private func evaluationFailed(_ error: Error, options: EvaluateOptions, named: EvaluateOptions, ownsRoot: Bool, keepsDefault: Bool = false) -> Evaluation {
    var evaluation = evaluationFailure(error, options: named, report: ownsRoot)
    // A feature's variation or variable that failed while evaluating answers the call's default,
    // as JavaScript's does. A global variable's getter applies it itself.
    if keepsDefault, !named.globalVariable {
        if named.type == .variation, let value = named.dependencies.defaultVariationValue { evaluation.variationValue = value }
        if named.type == .variable, let value = named.dependencies.defaultVariableValue { evaluation.variableValue = value }
    }
    if ownsRoot {
        options.dependencies.session.endRoot()
        options.dependencies.stickySource?.clear()
    }
    guard options.dependencyOf == nil || !isDependencyFailure(error) else { return evaluation }
    let observers = options.dependencies.modulesManager.getObservers()
    if !observers.isEmpty {
        observe(evaluation, by: observers, source: sourceOf(options), context: named.dependencies.context, dependencies: options.dependencies)
    }
    return evaluation
}

/// How the call began: asked by another evaluation, by a bulk getter, or by the application.
/// Read from the options the call began with, which no module's options can change.
func sourceOf(_ options: EvaluateOptions) -> ObserveEvaluationOptions.Source {
    options.dependencyOf != nil ? .dependency : options.dependencies.bulk ? .bulk : .application
}

/// An error as an evaluation's `error` gives it: the localized description of the SDK's own
/// errors and of an `NSError`, and how any other error, such as a module's, describes itself.
func errorText(_ error: Error) -> String {
    if error is LocalizedError || type(of: error) is NSError.Type { return error.localizedDescription }
    return String(describing: error)
}

func isDependencyFailure(_ error: Error) -> Bool {
    error is RequirementEvaluationError || error is RequirementCycleError
}

/// Hands an evaluation the caller gets to every observer, in registration order. An observer
/// that throws changes nothing, and is reported once per module and datafile.
@inline(never)
func observe(
    _ evaluation: Evaluation,
    by observers: [ModuleObserver],
    source: ObserveEvaluationOptions.Source,
    context: Context,
    dependencies: EvaluateDependencies
) {
    let options = ObserveEvaluationOptions(source: source, context: context)
    for module in observers {
        do {
            try module.observe(evaluation, options)
        } catch {
            guard dependencies.evaluationData.recordObserverFailure(module.id) else { continue }
            var details: [String: AnyValue] = ["type": .string(evaluation.typeName)]
            if let key = evaluation.key { details["key"] = .string(key) }
            dependencies.reportDiagnostic(FeaturevisorDiagnostic(
                level: .error,
                code: "module_observer_error",
                message: "observeEvaluation failed",
                moduleName: module.name,
                originalError: errorText(error),
                details: details
            ))
        }
    }
}

/// A dependency failure fails the complete public call, so only the call that owns
/// the session reports it. Nested getters pass the recorded failure upwards.
@inline(never)
private func evaluationFailure(_ error: Error, options: EvaluateOptions, report: Bool) -> Evaluation {
    let session = options.dependencies.session
    if let requirementError = error as? RequirementEvaluationError {
        session.recordRequirementFailure(requirementError)
    }
    var evaluation = Evaluation(
        type: options.type,
        featureKey: options.globalVariable ? nil : options.featureKey,
        reason: .error
    )
    evaluation.variableKey = options.variableKey
    evaluation.error = errorText(error)
    if report || !isDependencyFailure(error) {
        reportEvaluationDiagnostic(
            options.dependencies,
            evaluation: evaluation,
            message: options.globalVariable ? "Global variable evaluation failed" : "Error during evaluation",
            level: .error,
            code: "evaluation_error"
        )
    }
    return evaluation
}

// Diagnostics are rare and build large temporaries. Keeping them out of line keeps
// the recursive evaluation frames small enough for 512 KB secondary threads.
@inline(never)
private func reportEvaluationDiagnostic(
    _ dependencies: EvaluateDependencies,
    evaluation: Evaluation,
    message: String,
    level: LogLevel = .debug,
    code: String? = nil
) {
    guard dependencies.diagnosticAudience.shouldReport(level) else { return }
    var details: [String: AnyValue] = ["reason": .string(evaluation.reason.rawValue)]
    if let featureKey = evaluation.featureKey { details["featureKey"] = .string(featureKey) }
    if let variableKey = evaluation.variableKey {
        details["variableKey"] = .string(variableKey)
    }
    if let data = try? JSONEncoder().encode(evaluation),
       let encodedEvaluation = try? JSONDecoder().decode(AnyValue.self, from: data) {
        details["evaluation"] = encodedEvaluation
    }

    dependencies.reportDiagnostic(FeaturevisorDiagnostic(
        level: level,
        code: code ?? evaluation.reason.rawValue,
        message: message,
        originalError: evaluation.error,
        details: details
    ))
}

func evaluate(_ options: EvaluateOptions) throws -> Evaluation {
    if options.globalVariable, let variableKey = options.variableKey {
        return try evaluateGlobalVariable(variableKey, options: options)
    }
    if options.type == .flag { return try evaluateFeatureFlag(options) }
    return try evaluateFeature(options)
}

/// The bucket key and value of a feature, through every module's `bucketKey` and `bucketValue`. An
/// error a hook throws fails the evaluation.
@inline(never)
private func bucketFeature(_ feature: Feature, options: EvaluateOptions) throws -> (String, Int) {
    let featureKey = options.featureKey
    let context = options.dependencies.context
    let modulesManager = options.dependencies.modulesManager
        let rawBucketKey = getBucketKey(featureKey: featureKey, bucketBy: feature.bucketBy, context: context) ?? featureKey
        var bucketKey = rawBucketKey
        for module in modulesManager.getEvaluationModules() {
            if let transform = module.bucketKey {
                bucketKey = try transform(ConfigureBucketKeyOptions(
                    featureKey: featureKey,
                    context: context,
                    bucketBy: feature.bucketBy,
                    bucketKey: bucketKey
                ))
            }
        }

        var bucketValue = getBucketedNumber(bucketKey)
        for module in modulesManager.getEvaluationModules() {
            if let transform = module.bucketValue {
                bucketValue = try transform(ConfigureBucketValueOptions(
                    featureKey: featureKey,
                    bucketKey: bucketKey,
                    context: context,
                    bucketValue: bucketValue
                ))
            }
        }

    return (bucketKey, bucketValue)
}

@inline(never)
private func reportDeprecatedFeature(_ key: FeatureKey, _ dependencies: EvaluateDependencies) {
    dependencies.reportDiagnostic(FeaturevisorDiagnostic(level: .warn, code: "deprecated_feature", message: "Feature is deprecated", details: ["featureKey": .string(key)]))
}

private func evaluateFeatureFlag(_ options: EvaluateOptions) throws -> Evaluation {
    let key = options.featureKey
    let data = options.dependencies.evaluationData
    var out = Evaluation(type: .flag, featureKey: key, reason: .noMatch)
    if let sticky = options.dependencies.stickyFeatures?[key] {
        out.reason = .sticky
        out.stickyFeature = sticky
        out.enabled = sticky.enabled
        return out
    }
    guard let feature = data.getFeature(key) else {
        out.reason = .featureNotFound
        reportEvaluationDiagnostic(options.dependencies, evaluation: out, message: "Feature not found", level: .warn)
        return out
    }
    if feature.deprecated == true { reportDeprecatedFeature(key, options.dependencies) }
    for (index, force) in (feature.force ?? []).enumerated() {
        if let conditions = force.conditions, try conditionsAreMatched(conditions, options: options) {
            if let enabled = force.enabled {
                out.reason = .forced
                out.enabled = enabled
                out.force = force
                out.forceIndex = index
                return out
            }
            break
        }
    }
    if let conditions = feature.conditions, try !conditionsAreMatched(conditions, options: options) {
        out.reason = .conditionsUnmet
        out.conditions = conditions
        out.enabled = false
        return out
    }
    let (bucketKey, bucketValue) = try bucketFeature(feature, options: options)
    out.bucketKey = bucketKey
    out.bucketValue = bucketValue
    for traffic in feature.traffic {
        guard let conditions = traffic.conditions, try conditionsAreMatched(conditions, options: options) else { continue }
        if traffic.percentage == 0 || traffic.enabled != nil || bucketValue <= traffic.percentage {
            out.reason = .rule
            out.ruleKey = traffic.key
            out.traffic = traffic
            out.enabled = traffic.percentage == 0 ? false : traffic.enabled ?? true
            return out
        }
        break
    }
    out.enabled = false
    return out
}

private func evaluateFeature(_ options: EvaluateOptions) throws -> Evaluation {
    let type = options.type
    let featureKey = options.featureKey
    let variableKey = options.variableKey
    let evaluationData = options.dependencies.evaluationData
    let reportDiagnostic = options.dependencies.reportDiagnostic

    var out = Evaluation(type: type, featureKey: featureKey, reason: .noMatch)
    // A comparison reading a feature's variable that does not exist reads nothing, as a getter
    // finds, before the feature's flag is evaluated, so a feature whose own conditions read one
    // never evaluates itself again. Getters keep their order and reasons.
    if type == .variable, options.dependencyOf != nil, let variableKey,
       options.dependencies.stickyFeatures?[featureKey] == nil,
       let feature = evaluationData.getFeature(featureKey), feature.variablesSchema?[variableKey] == nil {
        out = Evaluation(type: type, featureKey: featureKey, reason: .variableNotFound)
        out.variableKey = variableKey
        reportEvaluationDiagnostic(options.dependencies, evaluation: out, message: "Variable schema not found", level: .warn)
        return out
    }
    if type != .flag {
            let flagEvaluation = try evaluate(EvaluateOptions(type: .flag, featureKey: featureKey, dependencies: options.dependencies))

            if flagEvaluation.enabled == false {
                out = Evaluation(type: type, featureKey: featureKey, reason: .disabled)
                out.enabled = false

                if let feature = evaluationData.getFeature(featureKey) {
                    if type == .variation, let disabledVariationValue = feature.disabledVariationValue {
                        out.reason = .variationDisabled
                        out.variationValue = disabledVariationValue
                    }

                    if type == .variable,
                       let variableKey,
                       let variableSchema = feature.variablesSchema?[variableKey] {
                        if let disabledValue = variableSchema.disabledValue {
                            out.reason = .variableDisabled
                            out.variableKey = variableKey
                            out.variableSchema = variableSchema
                            out.variableValue = disabledValue
                        } else if variableSchema.useDefaultWhenDisabled == true {
                            out.reason = .variableDefault
                            out.variableKey = variableKey
                            out.variableSchema = variableSchema
                            out.variableValue = variableSchema.defaultValue
                        }
                    }
                }

                reportEvaluationDiagnostic(
                    options.dependencies,
                    evaluation: out,
                    message: "Feature is disabled"
                )
                return out
            }
        }

        if let sticky = options.dependencies.stickyFeatures?[featureKey] {


            if type == .variation, let stickyVariation = sticky.variation {
                out = Evaluation(type: type, featureKey: featureKey, reason: .sticky)
                out.stickyFeature = sticky
                out.variationValue = stickyVariation
                return out
            }

            if type == .variable, let variableKey, let stickyValue = sticky.variables?[variableKey] {
                out = Evaluation(type: type, featureKey: featureKey, reason: .sticky)
                out.stickyFeature = sticky
                out.variableKey = variableKey
                out.variableValue = stickyValue
                out.variableSchema = evaluationData.getFeature(featureKey)?.variablesSchema?[variableKey]
                return out
            }
        }

        guard let feature = evaluationData.getFeature(featureKey) else {
            out = Evaluation(type: type, featureKey: featureKey, reason: .featureNotFound)
            reportEvaluationDiagnostic(
                options.dependencies,
                evaluation: out,
                message: "Feature not found",
                level: .warn
            )
            return out
        }



        var variableSchema: ResolvedVariableSchema?
        if let variableKey {
            variableSchema = feature.variablesSchema?[variableKey]
            if variableSchema == nil {
                out = Evaluation(type: type, featureKey: featureKey, reason: .variableNotFound)
                out.variableKey = variableKey
                reportEvaluationDiagnostic(
                    options.dependencies,
                    evaluation: out,
                    message: "Variable schema not found",
                    level: .warn
                )
                return out
            }
            if variableSchema?.deprecated == true {
                reportDiagnostic(FeaturevisorDiagnostic(
                    level: .warn,
                    code: "deprecated_variable",
                    message: "Variable is deprecated",
                    details: [
                        "featureKey": .string(featureKey),
                        "variableKey": .string(variableKey),
                    ]
                ))
            }
        }

        if type == .variation, (feature.variations ?? []).isEmpty {
            out = Evaluation(type: type, featureKey: featureKey, reason: .noVariations)
            reportEvaluationDiagnostic(
                options.dependencies,
                evaluation: out,
                message: "No variations",
                level: .warn
            )
            return out
        }

        let matchedForce: (force: Force?, index: Int?) = try {
            for (index, force) in (feature.force ?? []).enumerated() {
                if let conditions = force.conditions, try conditionsAreMatched(conditions, options: options) { return (force, index) }
            }
            return (nil, nil)
        }()
        if let force = matchedForce.force {


            if type == .variation, let forcedVariationValue = force.variation,
               let variation = feature.variations?.first(where: { $0.value == forcedVariationValue }) {
                out = Evaluation(type: type, featureKey: featureKey, reason: .forced)
                out.force = force
                out.forceIndex = matchedForce.index
                out.variation = variation
                out.variationValue = variation.value
                return out
            }

            if type == .variable, let variableKey, let forcedValue = force.variables?[variableKey] {
                out = Evaluation(type: type, featureKey: featureKey, reason: .forced)
                out.force = force
                out.forceIndex = matchedForce.index
                out.variableKey = variableKey
                out.variableSchema = variableSchema
                out.variableValue = forcedValue
                return out
            }
        }



        let (bucketKey, bucketValue) = try bucketFeature(feature, options: options)
        let matchedTraffic = try feature.traffic.first { traffic in
            guard let conditions = traffic.conditions else { return false }
            return try conditionsAreMatched(conditions, options: options)
        }
        let matchedAllocation = matchedTraffic.flatMap { evaluationData.getMatchedAllocation($0, bucketValue: bucketValue) }

        if let matchedTraffic {
            if matchedTraffic.percentage == 0 {
                out = Evaluation(type: type, featureKey: featureKey, reason: .rule)
                out.bucketKey = bucketKey
                out.bucketValue = bucketValue
                out.ruleKey = matchedTraffic.key
                out.traffic = matchedTraffic
                out.enabled = false
                return out
            }



            if type == .variation, let variations = feature.variations {
                if let matchedVariation = matchedTraffic.variation,
                   let variation = variations.first(where: { $0.value == matchedVariation }) {
                    out = Evaluation(type: type, featureKey: featureKey, reason: .rule)
                    out.bucketKey = bucketKey
                    out.bucketValue = bucketValue
                    out.ruleKey = matchedTraffic.key
                    out.traffic = matchedTraffic
                    out.variation = variation
                    out.variationValue = variation.value
                    return out
                }

                if let allocated = matchedAllocation,
                   let variation = variations.first(where: { $0.value == allocated.variation }) {
                    out = Evaluation(type: type, featureKey: featureKey, reason: .allocated)
                    out.bucketKey = bucketKey
                    out.bucketValue = bucketValue
                    out.ruleKey = matchedTraffic.key
                    out.traffic = matchedTraffic
                    out.variation = variation
                    out.variationValue = variation.value
                    return out
                }
            }
        }

        if type == .variable, let variableKey {
            if let matchedTraffic {
                if let overrides = matchedTraffic.variableOverrides?[variableKey],
                   let overrideIndex = try firstMatchedOverrideIndex(overrides: overrides, options: options) {
                    let override = overrides[overrideIndex]
                    out = Evaluation(type: type, featureKey: featureKey, reason: .variableOverrideRule)
                    out.bucketKey = bucketKey
                    out.bucketValue = bucketValue
                    out.ruleKey = matchedTraffic.key
                    out.traffic = matchedTraffic
                    out.variableKey = variableKey
                    out.variableSchema = variableSchema
                    out.variableValue = override.value
                    out.variableOverrideIndex = overrideIndex
                    out.variableOverrideKey = override.key
                    out.variableOverridePath = override.keyPath
                    return out
                }

                if let variableValue = matchedTraffic.variables?[variableKey] {
                    out = Evaluation(type: type, featureKey: featureKey, reason: .rule)
                    out.bucketKey = bucketKey
                    out.bucketValue = bucketValue
                    out.ruleKey = matchedTraffic.key
                    out.traffic = matchedTraffic
                    out.variableKey = variableKey
                    out.variableSchema = variableSchema
                    out.variableValue = variableValue
                    return out
                }
            }

            var variationValue: String?
            if let forceVariation = matchedForce.force?.variation {
                variationValue = forceVariation
            } else if let matchedRuleVariation = matchedTraffic?.variation {
                variationValue = matchedRuleVariation
            } else if let allocatedVariation = matchedAllocation?.variation {
                variationValue = allocatedVariation
            }

            if let variationValue,
               let variation = feature.variations?.first(where: { $0.value == variationValue }) {
                if let overrides = variation.variableOverrides?[variableKey],
                   let overrideIndex = try firstMatchedOverrideIndex(overrides: overrides, options: options) {
                    let override = overrides[overrideIndex]
                    out = Evaluation(type: type, featureKey: featureKey, reason: .variableOverrideVariation)
                    out.bucketKey = bucketKey
                    out.bucketValue = bucketValue
                    out.ruleKey = matchedTraffic?.key
                    out.traffic = matchedTraffic
                    out.variableKey = variableKey
                    out.variableSchema = variableSchema
                    out.variableValue = override.value
                    out.variableOverrideIndex = overrideIndex
                    out.variableOverrideKey = override.key
                    out.variableOverridePath = override.keyPath
                    return out
                }

                if let variableValue = variation.variables?[variableKey] {
                    out = Evaluation(type: type, featureKey: featureKey, reason: .allocated)
                    out.bucketKey = bucketKey
                    out.bucketValue = bucketValue
                    out.ruleKey = matchedTraffic?.key
                    out.traffic = matchedTraffic
                    out.variableKey = variableKey
                    out.variableSchema = variableSchema
                    out.variableValue = variableValue
                    return out
                }
            }
        }

        if type == .variation {
            out = Evaluation(type: type, featureKey: featureKey, reason: .noMatch)
            out.bucketKey = bucketKey
            out.bucketValue = bucketValue
            return out
        }

        if type == .variable, let variableKey {
            if let variableSchema {
                out = Evaluation(type: type, featureKey: featureKey, reason: .variableDefault)
                out.bucketKey = bucketKey
                out.bucketValue = bucketValue
                out.variableKey = variableKey
                out.variableSchema = variableSchema
                out.variableValue = variableSchema.defaultValue
                return out
            }

            out = Evaluation(type: type, featureKey: featureKey, reason: .variableNotFound)
            out.bucketKey = bucketKey
            out.bucketValue = bucketValue
            out.variableKey = variableKey
            return out
        }

        out = Evaluation(type: type, featureKey: featureKey, reason: .noMatch)
        out.bucketKey = bucketKey
        out.bucketValue = bucketValue
        out.enabled = false
        return out
}

private func firstMatchedOverrideIndex(overrides: [VariableOverride], options: EvaluateOptions) throws -> Int? {
    let context = options.dependencies.context
    let evaluationData = options.dependencies.evaluationData
    for index in overrides.indices {
        if try ordinaryOverrideIsMatched(overrides[index], context: context, evaluationData: evaluationData, options: options) {
            return index
        }
    }

    return nil
}

private func ordinaryOverrideIsMatched(
    _ override: borrowing VariableOverride,
    context: Context,
    evaluationData: InstanceEvaluationDataProvider,
    options: EvaluateOptions
) throws -> Bool {
    guard let conditions = override.conditions else { return false }
    return try conditionsAreMatched(conditions, options: options)
}

private func cleanDependencies(_ dependencies: EvaluateDependencies) -> EvaluateDependencies {
    var result = EvaluateDependencies(
        context: dependencies.context,
        reportDiagnostic: dependencies.reportDiagnostic,
        diagnosticAudience: dependencies.diagnosticAudience,
        modulesManager: dependencies.modulesManager,
        evaluationData: dependencies.evaluationData,
        stickyFeatures: dependencies.stickyFeatures,
        stickyVariables: dependencies.stickyVariables,
        session: dependencies.session,
        stickySource: dependencies.stickySource,
        inheritedStickyFeatures: dependencies.inheritedStickyFeatures,
        inheritedStickyVariables: dependencies.inheritedStickyVariables,
        stickyFeaturesToken: dependencies.stickyFeaturesToken,
        stickyVariablesToken: dependencies.stickyVariablesToken
    )
    result.inheritedEvaluationData = dependencies.inheritedEvaluationData
    return result
}

private func dependencyOperand(_ requested: EvaluateOptions, options: EvaluateOptions, purpose: String = "condition") throws -> DependencyOperand {
    var refreshed = requested
    refreshed.dependencies.refreshSticky()
    return try options.dependencies.session.read(DependencyOf(refreshed), dependencies: refreshed.dependencies, purpose: purpose) { parent in
        var dependency = refreshed
        dependency.dependencyOf = parent
        dependency.dependencyPurpose = purpose
        let evaluation = evaluateWithModules(dependency)
        switch requested.type {
        case .flag:
            return .flag(evaluation.enabled == true)
        case .variation:
            return .variation(evaluation.variationValue ?? evaluation.variation?.value)
        case .variable:
            // A variable with no value is kept apart from null, and remembered so, for the reads that need it.
            guard let value = evaluation.variableValue else { return .variable(nil) }
            let type = evaluation.variableSchema?.type ?? evaluation.globalVariable?.type
            if evaluation.globalVariable?.compose == nil, type == "json", case .string(let json) = value {
                if let decoded = try? JSONDecoder().decode(AnyValue.self, from: Data(json.utf8)) {
                    return .variable(decoded)
                }
                requested.dependencies.reportDiagnostic(FeaturevisorDiagnostic(
                    level: .error,
                    code: "evaluation_error",
                    message: "getVariable failed",
                    details: ["variableKey": .string(requested.variableKey ?? "")]
                ))
                return .variable(.null)
            }
            return .variable(value)
        case .entry:
            // Only a package evaluates its own entry, never as a dependency.
            return .flag(false)
        }
    }
}

/// A global variable, or a feature's, read through its getter as a dependency, or nil when it has no value.
private func requiredVariableValue(
    feature: FeatureKey?,
    variable: VariableKey,
    options: EvaluateOptions
) throws -> VariableValue? {
    let dependencies = cleanDependencies(options.dependencies)
    let operand: DependencyOperand
    if let feature {
        operand = try dependencyOperand(EvaluateOptions(
            type: .variable,
            featureKey: feature,
            variableKey: variable,
            dependencies: dependencies
        ), options: options)
    } else {
        operand = try dependencyOperand(EvaluateOptions(
            type: .variable,
            variableKey: variable,
            globalVariable: true,
            dependencies: dependencies
        ), options: options)
    }
    if case .variable(let value) = operand { return value }
    return nil
}

/// A variable's value at a compiled path, or nil when nothing is there.
private func variableValueAtPath(_ value: VariableValue?, _ path: [VariableConditionPathPart]) throws -> AnyValue? {
    var value = value
    for part in path {
        switch part {
        case .key(let key):
            if unsafeMutationKeysForRequirements.contains(key) {
                throw NSError(
                    domain: "Featurevisor",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Unsafe variable requirement path"]
                )
            }
            if case .object(let object)? = value {
                value = object[key]
            } else if case .array(let array)? = value {
                if key == "length" {
                    value = .int(array.count)
                } else if let index = Int(key), String(index) == key, array.indices.contains(index) {
                    value = array[index]
                } else {
                    value = nil
                }
            } else {
                value = nil
            }
        case .index(let index):
            if case .array(let array)? = value, array.indices.contains(index) {
                value = array[index]
            } else {
                value = nil
            }
        }
    }
    return value
}

/// What a global or feature's variable reads, with its path, or nil when it has no value or the
/// path finds nothing.
private func readVariable(
    feature: FeatureKey?,
    variable: VariableKey,
    path: [VariableConditionPathPart]?,
    options: EvaluateOptions
) throws -> AnyValue? {
    let value = try requiredVariableValue(feature: feature, variable: variable, options: options)
    guard let path else { return value }
    return try variableValueAtPath(value, path)
}

/// Where one side of a comparison is read: a source a datafile names. A package's own
/// conditions also read what its readers, such as `input`, answer, which they read themselves.
enum ConditionRead {
    case attribute(String)
    case variable(feature: FeatureKey?, variable: VariableKey, path: [VariableConditionPathPart]?)

    init(_ source: ConditionSource) {
        switch source {
        case .attribute(let attribute): self = .attribute(attribute)
        case .variable(let feature, let variable, let path): self = .variable(feature: feature, variable: variable, path: path)
        }
    }
}

/// What one side of a comparison reads: an attribute from the context, or a global or feature's
/// variable through the dependency session with its compiled path. Nil is missing: an absent
/// attribute, a variable with no value or a path that finds nothing.
func readConditionSide(_ read: ConditionRead, options: EvaluateOptions) throws -> AnyValue? {
    switch read {
    case .attribute(let attribute):
        return resolvePath(options.dependencies.context, attribute)
    case .variable(let feature, let variable, let path):
        return try readVariable(feature: feature, variable: variable, path: path, options: options)
    }
}

/// Compares what a comparison read on its left with what `valueFrom` reads. Nothing on the other
/// side is read when the left side is missing, since nothing can match.
func readIsMatched(_ value: AnyValue?, operator op: String, valueFrom: ConditionRead, options: EvaluateOptions) throws -> Bool {
    try readsAreMatched(value, value == nil ? nil : try readConditionSide(valueFrom, options: options), operator: op)
}

private func variableConditionIsMatched(_ required: VariableCondition, options: EvaluateOptions) throws -> Bool {
    let value = try readVariable(feature: required.feature, variable: required.variable, path: required.path, options: options)
    if let valueFrom = required.valueFrom {
        return try readIsMatched(value, operator: required.operator, valueFrom: ConditionRead(valueFrom), options: options)
    }
    // A variable with no value has always compared as null with a literal, read whole, with no
    // path or an empty one. Through a path into it, it is missing.
    return try options.dependencies.evaluationData.valueIsMatched(
        value == nil && required.path?.isEmpty != false ? .null : value,
        operator: required.operator,
        expected: required.value,
        regexFlags: required.regexFlags
    )
}

/// Conditions that fail closed, a parse failure or a construct this SDK does not know, which `not`
/// and segment references cannot turn into a match.
struct InvalidSelector: Error {}

/// A variable's path left as text, which no build writes, so a comparison holding one fails the
/// evaluation, as in JavaScript.
private struct UncompiledPath: LocalizedError {
    var errorDescription: String? { "Variable requirement path must be compiled" }
}

/// Whether a known comparison written wrongly holds a variable's path left as text, of its own
/// or in what its `valueFrom` reads.
private func holdsUncompiledPath(_ raw: AnyValue) -> Bool {
    guard case .object(let fields) = raw else { return false }
    if case .string? = fields["path"] { return true }
    if case .object(let from)? = fields["valueFrom"], case .string? = from["path"] { return true }
    return false
}

/// Whether conditions read attributes only, on both sides, which needs no dependency session.
func attributeOnlyCondition(_ condition: Condition) -> Bool {
    switch condition {
    // A comparison whose other side reads a variable needs the session.
    case .predicate(let predicate):
        if case .variable? = predicate.valueFrom { return false }
        return true
    case .list(let items), .and(let items), .or(let items), .not(let items):
        return items.allSatisfy(attributeOnlyCondition)
    default: return false
    }
}

func conditionsAreMatched(_ condition: Condition, options: EvaluateOptions) throws -> Bool {
    do { return try matchCondition(condition, options: options) }
    catch is InvalidSelector { return false }
    catch is RequirementCycleError { throw RequirementCycleError() }
    catch let error as RequirementEvaluationError { throw error }
    catch { throw RequirementEvaluationError(message: error.localizedDescription) }
}

func matchCondition(_ condition: Condition, options: EvaluateOptions) throws -> Bool {
    switch condition {
    case .all: return true
    case .null: return false
    case .invalid: throw InvalidSelector()
    // Normalization turned every construct this SDK does not know into `.invalid`, so what is
    // left is a known shape written wrongly, such as one with no operator or a group whose value
    // is not a list. It does not match, so the next rule is tried and `not` around it matches.
    // Only a path left as text fails the evaluation.
    case .unsupported(let raw):
        if holdsUncompiledPath(raw) { throw UncompiledPath() }
        return false
    case .predicate(let predicate):
        // Only a variable on the other side needs the dependency session. Attributes on either
        // side are read from the context alone.
        if case .variable(let feature, let variable, let path)? = predicate.valueFrom {
            return try readIsMatched(
                resolvePath(options.dependencies.context, predicate.attribute),
                operator: predicate.operator,
                valueFrom: .variable(feature: feature, variable: variable, path: path),
                options: options
            )
        }
        return options.dependencies.evaluationData.allConditionsAreMatched(condition, context: options.dependencies.context)
    case .invalidToken(let key):
        var refreshed = options
        refreshed.dependencies.refreshSticky()
        guard let (segment, attributeOnly) = refreshed.dependencies.evaluationData.getParsedSegment(key) else { return false }
        if case .tree(let value) = segment.conditions {
            if case .invalid = value { throw InvalidSelector() }
            if attributeOnly {
                return refreshed.dependencies.evaluationData.allConditionsAreMatched(value, context: refreshed.dependencies.context)
            }
        }
        return try refreshed.dependencies.session.segment(key) {
            switch segment.conditions {
            case .tree(let value): return try matchCondition(value, options: refreshed)
            case .string: throw InvalidSelector()
            }
        }
    case .variable(let value): return try variableConditionIsMatched(value, options: options)
    case .feature(let value):
        let dependencies = cleanDependencies(options.dependencies)
        guard case .flag(let enabled) = try dependencyOperand(EvaluateOptions(type: .flag, featureKey: value.feature, dependencies: dependencies), options: options),
              enabled == (value.enabled ?? true) else { return false }
        guard let variation = value.variation else { return true }
        if case .variation(let actual) = try dependencyOperand(EvaluateOptions(type: .variation, featureKey: value.feature, dependencies: dependencies), options: options) {
            return actual == variation
        }
        return false
    case .list(let items), .and(let items):
        guard !items.isEmpty else { return false }
        for item in items where try !matchCondition(item, options: options) { return false }
        return true
    case .or(let items):
        for item in items where try matchCondition(item, options: options) { return true }
        return false
    case .not(let items):
        guard !items.isEmpty else { return false }
        for item in items where try !matchCondition(item, options: options) { return true }
        return false
    }
}

private let unsafeMutationKeysForRequirements = Set(["__proto__", "prototype", "constructor"])

private func programStepIsMatched(
    _ override: borrowing VariableOverrideProgramStep,
    options: EvaluateOptions
) throws -> Bool {
    guard let conditions = override.conditions else { return true }
    return try conditionsAreMatched(conditions, options: options)
}

private func evaluateGlobalVariable(_ variableKey: VariableKey, options: EvaluateOptions) throws -> Evaluation {
    var out = Evaluation(type: .variable, reason: .variableDefault)
    let dependencies = options.dependencies
    let definition = dependencies.evaluationData.getGlobalVariable(variableKey)
    if let sticky = dependencies.stickyVariables?[variableKey] {
        out = Evaluation(type: .variable, reason: .sticky)
        out.variableKey = variableKey
        out.variableValue = sticky
        out.globalVariable = definition
        return out
    }

    guard let variable = definition else {
        out = Evaluation(type: .variable, reason: .variableNotFound)
        out.variableKey = variableKey
        return out
    }

    if variable.deprecated == true {
        dependencies.reportDiagnostic(FeaturevisorDiagnostic(level: .warn, code: "deprecated_variable", message: "Variable is deprecated", details: ["variableKey": .string(variableKey)]))
    }
    if let conditions = variable.conditions, try !conditionsAreMatched(conditions, options: options) {
        out = Evaluation(type: .variable, reason: .conditionsUnmet)
        out.variableKey = variableKey
        out.globalVariable = variable
        out.conditions = conditions
        if variable.compose == nil, variable.useDefaultWhenDisabled == true { out.variableValue = variable.defaultValue }
        else { out.variableValue = variable.disabledValue }
        return out
    }

    var initialValue = variable.defaultValue ?? .null
    if let compose = variable.compose {
        let clean = cleanDependencies(dependencies)
        func read(_ feature: String?, _ variable: String?, variation: Bool = false) throws -> AnyValue {
            let requested = EvaluateOptions(
                type: variable != nil ? .variable : variation ? .variation : .flag,
                featureKey: feature ?? "", variableKey: variable,
                globalVariable: feature == nil, dependencies: clean
            )
            switch try dependencyOperand(requested, options: options, purpose: "composition") {
            case .flag(let value): return .bool(value)
            case .variation(let value): return value.map(AnyValue.string) ?? .null
            case .variable(let value): return value ?? .null
            }
        }
        // A composition that cannot be read fails whoever reads the variable, as a dependency failure
        // does: a variable composing it fails too, and the call that began the session reports it once.
        switch compose {
        case .alias(let key):
            guard !key.isEmpty else { throw RequirementEvaluationError(message: "Invalid composition source") }
            initialValue = try read(nil, key)
        case .members(let entries):
            guard !entries.isEmpty else { throw RequirementEvaluationError(message: "Empty composition") }
            var value: [String: AnyValue] = [:]
            for entry in entries {
                guard !entry.key.isEmpty, !unsafeMutationKeysForRequirements.contains(entry.key),
                      entry.feature != nil || entry.variable != nil else {
                    throw RequirementEvaluationError(message: "Invalid composition property")
                }
                value[entry.key] = try read(entry.feature, entry.variable, variation: entry.variation == true)
            }
            initialValue = .object(value)
        }
    }

    if let program = variable.overrideProgram {
        var index = 0
        var value = initialValue
        var result: Evaluation?
        var paths: [[String]] = []
        while index < program.count {
            let matched = try programStepIsMatched(program[index], options: options)
            if matched {
                let step = program[index]
                value = try applyVariableOperations(value, operations: step.operations)
                paths.append(step.keyPath ?? [step.key])
                out = Evaluation(type: .variable, reason: .variableOverrideRule)
                out.variableKey = variableKey
                out.variableValue = value
                out.globalVariable = variable
                out.variableOverrideIndex = index
                out.variableOverrideKey = step.key
                out.variableOverridePath = step.keyPath
                out.variableOverridePaths = paths
                result = out
            }
            let next = matched ? program[index].onMatch : program[index].onMiss
            guard next > index, next <= program.count else { throw VariableMutationError.invalidJump }
            index = next
        }
        if let result { return result }
    } else if let overrides = variable.overrides,
              let index = try firstMatchedOverrideIndex(overrides: overrides, options: options) {
        let matched = overrides[index]
        out = Evaluation(type: .variable, reason: .variableOverrideRule)
        out.variableKey = variableKey
        out.variableValue = matched.value
        out.globalVariable = variable
        out.variableOverrideIndex = index
        out.variableOverrideKey = matched.key
        out.variableOverridePath = matched.keyPath
        return out
    }

    out = Evaluation(type: .variable, reason: variable.compose == nil ? .variableDefault : .variableComposed)
    out.variableKey = variableKey
    out.variableValue = initialValue
    out.globalVariable = variable
    return out
}
