import Foundation

public enum EvaluationType: String, Codable, Sendable {
    case flag
    case variation
    case variable
    /// A package's own entry, such as a schema, which `EvaluateOptions.entry`,
    /// `DependencyOf.entry` and a package evaluation's `Evaluation.entry` name.
    case entry
}

/// Why an evaluation answered as it did. A flag's, a variation's and a variable's reasons
/// have a case each, and a package's own reasons, such as a schema's `valid`, are
/// `.package` with their text. `.error` means the evaluation failed in every type.
///
/// `EvaluationReason(rawValue:)` gives the case of a reason the SDK knows, and `.package`
/// for any other text, so a reason read back from JSON is never lost.
public enum EvaluationReason: RawRepresentable, Codable, Hashable, Sendable {
    case featureNotFound
    case disabled
    case conditionsUnmet
    case variableComposed
    case noVariations
    case variationDisabled
    case variableNotFound
    case variableDefault
    case variableDisabled
    case variableOverrideVariation
    case variableOverrideRule
    case noMatch
    case forced
    case sticky
    case rule
    case allocated
    case error
    /// A package's own reason, such as a schema's `valid`, `invalid` or `schema_not_found`.
    case package(String)

    /// The SDK's own reasons by their text, looked up once per reason a package answers.
    private static let known: [String: EvaluationReason] = [
        "feature_not_found": .featureNotFound, "disabled": .disabled, "conditions_unmet": .conditionsUnmet,
        "variable_composed": .variableComposed, "no_variations": .noVariations, "variation_disabled": .variationDisabled,
        "variable_not_found": .variableNotFound, "variable_default": .variableDefault, "variable_disabled": .variableDisabled,
        "variable_override_variation": .variableOverrideVariation, "variable_override_rule": .variableOverrideRule,
        "no_match": .noMatch, "forced": .forced, "sticky": .sticky, "rule": .rule, "allocated": .allocated, "error": .error,
    ]

    /// The SDK's own case for text that names one, so a `switch` matches it, and `.package` for any other.
    public init?(rawValue: String) {
        self = EvaluationReason.known[rawValue] ?? .package(rawValue)
    }

    public var rawValue: String {
        switch self {
        case .featureNotFound: return "feature_not_found"
        case .disabled: return "disabled"
        case .conditionsUnmet: return "conditions_unmet"
        case .variableComposed: return "variable_composed"
        case .noVariations: return "no_variations"
        case .variationDisabled: return "variation_disabled"
        case .variableNotFound: return "variable_not_found"
        case .variableDefault: return "variable_default"
        case .variableDisabled: return "variable_disabled"
        case .variableOverrideVariation: return "variable_override_variation"
        case .variableOverrideRule: return "variable_override_rule"
        case .noMatch: return "no_match"
        case .forced: return "forced"
        case .sticky: return "sticky"
        case .rule: return "rule"
        case .allocated: return "allocated"
        case .error: return "error"
        case .package(let reason): return reason
        }
    }

    /// Reads any text: a reason the SDK does not know is a package's.
    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        self = EvaluationReason(rawValue: text) ?? .package(text)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    /// Reasons are equal by their text, so `.package("rule")` is `.rule`.
    public static func == (lhs: EvaluationReason, rhs: EvaluationReason) -> Bool {
        switch (lhs, rhs) {
        case (.package(let left), _): return left == rhs.rawValue
        case (_, .package(let right)): return lhs.rawValue == right
        default: return lhs.ordinal == rhs.ordinal
        }
    }

    public func hash(into hasher: inout Hasher) { hasher.combine(rawValue) }

    /// The position of a reason the SDK knows, which compares two of them without their text.
    private var ordinal: Int {
        switch self {
        case .featureNotFound: return 0
        case .disabled: return 1
        case .conditionsUnmet: return 2
        case .variableComposed: return 3
        case .noVariations: return 4
        case .variationDisabled: return 5
        case .variableNotFound: return 6
        case .variableDefault: return 7
        case .variableDisabled: return 8
        case .variableOverrideVariation: return 9
        case .variableOverrideRule: return 10
        case .noMatch: return 11
        case .forced: return 12
        case .sticky: return 13
        case .rule: return 14
        case .allocated: return 15
        case .error: return 16
        case .package: return -1
        }
    }
}

private struct EvaluationFields: Sendable {
    var type: EvaluationType
    /// A package's entry, its type and key, for an evaluation of type `.entry`.
    var entry: DependencyEntry?
    var featureKey: FeatureKey?
    var reason: EvaluationReason

    var bucketKey: String?
    var bucketValue: Int?
    var ruleKey: RuleKey?
    var enabled: Bool?
    var forceIndex: Int?
    var force: Force?
    var conditions: Condition?
    var traffic: Traffic?
    var variation: Variation?
    var variationValue: VariationValue?
    var variableKey: VariableKey?
    var variableValue: VariableValue?
    var variableSchema: ResolvedVariableSchema?
    var globalVariable: GlobalVariable?
    var variableOverrideIndex: Int?
    var variableOverrideKey: String?
    var variableOverridePath: [String]?
    var variableOverridePaths: [[String]]?
    var stickyFeature: EvaluatedFeature?
    var details: AnyValue?
    var error: String?

    init(type: EvaluationType, featureKey: FeatureKey? = nil, reason: EvaluationReason) {
        self.type = type
        self.featureKey = featureKey
        self.reason = reason
    }

    /// The datafile entry it read: a package's entry, the feature, or a global variable.
    var key: String? { entry?.key ?? featureKey ?? variableKey }

    /// The type as JSON writes it: a package's own, such as `schema`, for an entry's evaluation.
    var typeName: String { type == .entry ? entry?.type ?? type.rawValue : type.rawValue }
}

/// Written as JavaScript writes an evaluation: `type` is a package's own type for a package's
/// evaluation, and `key` names the entry, so what is written reads back equal.
extension EvaluationFields: Codable {
    private enum CodingKeys: String, CodingKey {
        case type, key, featureKey, reason, bucketKey, bucketValue, ruleKey, enabled, forceIndex, force, conditions, traffic, variation, variationValue, variableKey, variableValue, variableSchema, globalVariable, variableOverrideIndex, variableOverrideKey, variableOverridePath, variableOverridePaths, stickyFeature, details, error
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let typeName = try container.decode(String.self, forKey: .type)
        let key = try container.decodeIfPresent(String.self, forKey: .key)
        if let type = EvaluationType(rawValue: typeName), type != .entry {
            self.type = type
        } else {
            // Any other type is a package's, such as `schema`. `entry` itself is written by an
            // evaluation of that type without one, whose `key`, if any, is its feature's or variable's.
            self.type = .entry
            if typeName != EvaluationType.entry.rawValue || (key != nil && !container.contains(.featureKey) && !container.contains(.variableKey)) {
                entry = DependencyEntry(type: typeName, key: key)
            }
        }
        featureKey = try container.decodeIfPresent(FeatureKey.self, forKey: .featureKey)
        reason = try container.decode(EvaluationReason.self, forKey: .reason)
        bucketKey = try container.decodeIfPresent(String.self, forKey: .bucketKey)
        bucketValue = try container.decodeIfPresent(Int.self, forKey: .bucketValue)
        ruleKey = try container.decodeIfPresent(RuleKey.self, forKey: .ruleKey)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled)
        forceIndex = try container.decodeIfPresent(Int.self, forKey: .forceIndex)
        force = try container.decodeIfPresent(Force.self, forKey: .force)
        conditions = try container.decodeIfPresent(Condition.self, forKey: .conditions)
        traffic = try container.decodeIfPresent(Traffic.self, forKey: .traffic)
        variation = try container.decodeIfPresent(Variation.self, forKey: .variation)
        variationValue = try container.decodeIfPresent(VariationValue.self, forKey: .variationValue)
        variableKey = try container.decodeIfPresent(VariableKey.self, forKey: .variableKey)
        variableValue = try container.decodeIfPresent(VariableValue.self, forKey: .variableValue)
        variableSchema = try container.decodeIfPresent(ResolvedVariableSchema.self, forKey: .variableSchema)
        globalVariable = try container.decodeIfPresent(GlobalVariable.self, forKey: .globalVariable)
        variableOverrideIndex = try container.decodeIfPresent(Int.self, forKey: .variableOverrideIndex)
        variableOverrideKey = try container.decodeIfPresent(String.self, forKey: .variableOverrideKey)
        variableOverridePath = try container.decodeIfPresent([String].self, forKey: .variableOverridePath)
        variableOverridePaths = try container.decodeIfPresent([[String]].self, forKey: .variableOverridePaths)
        stickyFeature = try container.decodeIfPresent(EvaluatedFeature.self, forKey: .stickyFeature)
        details = try container.decodeIfPresent(AnyValue.self, forKey: .details)
        error = try container.decodeIfPresent(String.self, forKey: .error)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(typeName, forKey: .type)
        try container.encodeIfPresent(key, forKey: .key)
        try container.encodeIfPresent(featureKey, forKey: .featureKey)
        try container.encode(reason, forKey: .reason)
        try container.encodeIfPresent(bucketKey, forKey: .bucketKey)
        try container.encodeIfPresent(bucketValue, forKey: .bucketValue)
        try container.encodeIfPresent(ruleKey, forKey: .ruleKey)
        try container.encodeIfPresent(enabled, forKey: .enabled)
        try container.encodeIfPresent(forceIndex, forKey: .forceIndex)
        try container.encodeIfPresent(force, forKey: .force)
        try container.encodeIfPresent(conditions, forKey: .conditions)
        try container.encodeIfPresent(traffic, forKey: .traffic)
        try container.encodeIfPresent(variation, forKey: .variation)
        try container.encodeIfPresent(variationValue, forKey: .variationValue)
        try container.encodeIfPresent(variableKey, forKey: .variableKey)
        try container.encodeIfPresent(variableValue, forKey: .variableValue)
        try container.encodeIfPresent(variableSchema, forKey: .variableSchema)
        try container.encodeIfPresent(globalVariable, forKey: .globalVariable)
        try container.encodeIfPresent(variableOverrideIndex, forKey: .variableOverrideIndex)
        try container.encodeIfPresent(variableOverrideKey, forKey: .variableOverrideKey)
        try container.encodeIfPresent(variableOverridePath, forKey: .variableOverridePath)
        try container.encodeIfPresent(variableOverridePaths, forKey: .variableOverridePaths)
        try container.encodeIfPresent(stickyFeature, forKey: .stickyFeature)
        try container.encodeIfPresent(details, forKey: .details)
        try container.encodeIfPresent(error, forKey: .error)
    }
}

// Copy on write storage keeps recursive getter frames small without sharing
// mutable evaluation metadata between modules or returned snapshots.
private final class EvaluationStorage: @unchecked Sendable {
    var fields: EvaluationFields
    init(_ fields: EvaluationFields) { self.fields = fields }
}

public struct Evaluation: Codable, Sendable {
    private var storage: EvaluationStorage

    private mutating func ensureUnique() {
        if !isKnownUniquelyReferenced(&storage) { storage = EvaluationStorage(storage.fields) }
    }

    public init(type: EvaluationType, featureKey: FeatureKey? = nil, reason: EvaluationReason) {
        storage = EvaluationStorage(EvaluationFields(type: type, featureKey: featureKey, reason: reason))
    }

    /// A package's evaluation of its entry, built whole.
    init(entry: DependencyEntry?, reason: EvaluationReason, details: AnyValue? = nil, error: String? = nil) {
        var fields = EvaluationFields(type: .entry, reason: reason)
        fields.entry = entry
        fields.details = details
        fields.error = error
        storage = EvaluationStorage(fields)
    }

    public init(from decoder: Decoder) throws {
        storage = EvaluationStorage(try EvaluationFields(from: decoder))
    }

    public func encode(to encoder: Encoder) throws { try storage.fields.encode(to: encoder) }

    public var type: EvaluationType {
        get { storage.fields.type }
        set { ensureUnique(); storage.fields.type = newValue }
    }

    /// The datafile entry the evaluation read: the feature's key for flags, variations and a
    /// feature's variables, the feature a module's `beforeEvaluation` redirected to included, a
    /// global variable's own key, and a package's entry key. It follows `entry`, `featureKey` and
    /// `variableKey`, so it is set on every evaluation the SDK makes.
    public var key: String? { storage.fields.key }

    /// The type as JSON writes it: `flag`, `variation` or `variable`, or a package's own type,
    /// such as `schema`, for an evaluation of type `.entry`.
    public var typeName: String { storage.fields.typeName }

    /// A package's entry, its type such as `schema` and its key, for an evaluation of type `.entry`.
    public var entry: DependencyEntry? {
        get { storage.fields.entry }
        set { ensureUnique(); storage.fields.entry = newValue }
    }

    /// A package's answer, such as a schema validation's `valid`, `hash` and `issues`.
    public var details: AnyValue? {
        get { storage.fields.details }
        set { ensureUnique(); storage.fields.details = newValue }
    }

    public var featureKey: FeatureKey? {
        get { storage.fields.featureKey }
        set { ensureUnique(); storage.fields.featureKey = newValue }
    }

    public var reason: EvaluationReason {
        get { storage.fields.reason }
        set { ensureUnique(); storage.fields.reason = newValue }
    }

    public var bucketKey: String? {
        get { storage.fields.bucketKey }
        set { ensureUnique(); storage.fields.bucketKey = newValue }
    }

    public var bucketValue: Int? {
        get { storage.fields.bucketValue }
        set { ensureUnique(); storage.fields.bucketValue = newValue }
    }

    public var ruleKey: RuleKey? {
        get { storage.fields.ruleKey }
        set { ensureUnique(); storage.fields.ruleKey = newValue }
    }

    public var enabled: Bool? {
        get { storage.fields.enabled }
        set { ensureUnique(); storage.fields.enabled = newValue }
    }

    public var forceIndex: Int? {
        get { storage.fields.forceIndex }
        set { ensureUnique(); storage.fields.forceIndex = newValue }
    }

    public var force: Force? {
        get { storage.fields.force }
        set { ensureUnique(); storage.fields.force = newValue }
    }

    public var conditions: Condition? {
        get { storage.fields.conditions }
        set { ensureUnique(); storage.fields.conditions = newValue }
    }

    public var traffic: Traffic? {
        get { storage.fields.traffic }
        set { ensureUnique(); storage.fields.traffic = newValue }
    }

    public var variation: Variation? {
        get { storage.fields.variation }
        set { ensureUnique(); storage.fields.variation = newValue }
    }

    public var variationValue: VariationValue? {
        get { storage.fields.variationValue }
        set { ensureUnique(); storage.fields.variationValue = newValue }
    }

    public var variableKey: VariableKey? {
        get { storage.fields.variableKey }
        set { ensureUnique(); storage.fields.variableKey = newValue }
    }

    public var variableValue: VariableValue? {
        get { storage.fields.variableValue }
        set { ensureUnique(); storage.fields.variableValue = newValue }
    }

    public var variableSchema: ResolvedVariableSchema? {
        get { storage.fields.variableSchema }
        set { ensureUnique(); storage.fields.variableSchema = newValue }
    }

    public var globalVariable: GlobalVariable? {
        get { storage.fields.globalVariable }
        set { ensureUnique(); storage.fields.globalVariable = newValue }
    }

    public var variableOverrideIndex: Int? {
        get { storage.fields.variableOverrideIndex }
        set { ensureUnique(); storage.fields.variableOverrideIndex = newValue }
    }

    public var variableOverrideKey: String? {
        get { storage.fields.variableOverrideKey }
        set { ensureUnique(); storage.fields.variableOverrideKey = newValue }
    }

    public var variableOverridePath: [String]? {
        get { storage.fields.variableOverridePath }
        set { ensureUnique(); storage.fields.variableOverridePath = newValue }
    }

    public var variableOverridePaths: [[String]]? {
        get { storage.fields.variableOverridePaths }
        set { ensureUnique(); storage.fields.variableOverridePaths = newValue }
    }

    public var stickyFeature: EvaluatedFeature? {
        get { storage.fields.stickyFeature }
        set { ensureUnique(); storage.fields.stickyFeature = newValue }
    }

    public var error: String? {
        get { storage.fields.error }
        set { ensureUnique(); storage.fields.error = newValue }
    }

    /// Names an evaluation a module returned new, without the feature, global variable or entry it
    /// read, after what was evaluated, so it keeps its key before the next module or an observer
    /// sees it. One that names any keeps it.
    mutating func keepKey(of options: EvaluateOptions) {
        if options.type == .entry {
            if storage.fields.entry == nil { entry = options.entry }
        } else if options.globalVariable {
            if storage.fields.key == nil { variableKey = options.variableKey }
        } else if storage.fields.featureKey == nil {
            featureKey = options.featureKey
        }
    }
}

public struct OverrideOptions: Sendable {
    // Instance-internal transport for child sticky state. Sticky values are
    // configured on an instance, never supplied for an individual evaluation.
    var stickyFeatures: StickyFeatures?
    var stickyVariables: StickyVariables?
    var stickySource: StickySourceHandle?
    /// Set by `getFeatureEvaluations` and `getVariableEvaluations` on the reads they make.
    var bulk = false
    public var defaultVariationValue: VariationValue?
    public var defaultVariableValue: VariableValue?

    public init(
        defaultVariationValue: VariationValue? = nil,
        defaultVariableValue: VariableValue? = nil
    ) {
        self.stickyFeatures = nil
        self.stickyVariables = nil
        self.stickySource = nil
        self.defaultVariationValue = defaultVariationValue
        self.defaultVariableValue = defaultVariableValue
    }
}

public struct SpawnOptions: Sendable {
    public var stickyFeatures: StickyFeatures?
    public var stickyVariables: StickyVariables?

    public init(stickyFeatures: StickyFeatures? = nil, stickyVariables: StickyVariables? = nil) {
        self.stickyFeatures = stickyFeatures
        self.stickyVariables = stickyVariables
    }
}
