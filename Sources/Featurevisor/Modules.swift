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

public struct FeaturevisorModuleApi: Sendable {
    public var getRevision: @Sendable () -> String
    public var reportDiagnostic: @Sendable (FeaturevisorModuleReportedDiagnostic) -> Void
    /// An entry of a datafile section, such as `getEntry("schemas", "signUp")`, or
    /// nil when the section or the entry is missing. A section is any top level
    /// datafile key besides the SDK's own whose value is an object.
    public var getEntry: @Sendable (_ section: String, _ key: String) -> AnyValue?
    /// The keys of a datafile section's entries, or an empty list for a missing section.
    public var getEntryKeys: @Sendable (_ section: String) -> [String]
    private var onDiagnosticHandler: FeaturevisorModuleOnDiagnostic
    private var matchConditionsHandler: @Sendable (AnyValue, Context, MatchConditionsOptions) -> Bool

    public init(
        getRevision: @escaping @Sendable () -> String,
        onDiagnostic: @escaping FeaturevisorModuleOnDiagnostic,
        reportDiagnostic: @escaping @Sendable (FeaturevisorModuleReportedDiagnostic) -> Void,
        getEntry: @escaping @Sendable (_ section: String, _ key: String) -> AnyValue? = { _, _ in nil },
        getEntryKeys: @escaping @Sendable (_ section: String) -> [String] = { _ in [] },
        matchConditions: @escaping @Sendable (AnyValue, Context, MatchConditionsOptions) -> Bool = { _, _, _ in false }
    ) {
        self.getRevision = getRevision
        self.reportDiagnostic = reportDiagnostic
        self.onDiagnosticHandler = onDiagnostic
        self.getEntry = getEntry
        self.getEntryKeys = getEntryKeys
        self.matchConditionsHandler = matchConditions
    }

    @discardableResult
    public func onDiagnostic(
        _ handler: @escaping FeaturevisorDiagnosticHandler,
        options: FeaturevisorModuleDiagnosticOptions = FeaturevisorModuleDiagnosticOptions()
    ) -> FeaturevisorUnsubscribe {
        onDiagnosticHandler(handler, options)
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
}

public struct FeaturevisorModule: Sendable {
    let id: UUID

    public var name: String?
    public var setup: (@Sendable (FeaturevisorModuleApi) -> Void)?
    public var beforeEvaluation: (@Sendable (EvaluateOptions) -> EvaluateOptions)?
    public var bucketKey: (@Sendable (ConfigureBucketKeyOptions) -> String)?
    public var bucketValue: (@Sendable (ConfigureBucketValueOptions) -> Int)?
    public var afterEvaluation: (@Sendable (Evaluation, EvaluateOptions) -> Evaluation)?
    public var close: (@Sendable () throws -> Void)?

    public init(
        name: String? = nil,
        setup: (@Sendable (FeaturevisorModuleApi) -> Void)? = nil,
        beforeEvaluation: (@Sendable (EvaluateOptions) -> EvaluateOptions)? = nil,
        bucketKey: (@Sendable (ConfigureBucketKeyOptions) -> String)? = nil,
        bucketValue: (@Sendable (ConfigureBucketValueOptions) -> Int)? = nil,
        afterEvaluation: (@Sendable (Evaluation, EvaluateOptions) -> Evaluation)? = nil,
        close: (@Sendable () throws -> Void)? = nil
    ) {
        self.id = UUID()
        self.name = name
        self.setup = setup
        self.beforeEvaluation = beforeEvaluation
        self.bucketKey = bucketKey
        self.bucketValue = bucketValue
        self.afterEvaluation = afterEvaluation
        self.close = close
    }
}

final class ModulesManager: @unchecked Sendable {
    private var modules: [FeaturevisorModule] = []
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
