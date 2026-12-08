import Foundation

// Conditions this SDK can read. A comparison of a kind, with an operator, or with a key it does
// not know was written for a newer release. Matching it anyway would answer without that part,
// and `not` around such an answer would match everyone, so its whole conditions block does not
// match instead, as unparseable conditions do.
//
// Only shapes a newer release could write count. Segment keys, `*` and values that are not
// objects keep the answers they have always had.

/// Every operator the condition engine compares.
private let knownOperators: Set<String> = [
    "equals", "notEquals", "exists", "notExists", "isNull", "notNull", "empty", "notEmpty",
    "greaterThan", "greaterThanOrEquals", "lessThan", "lessThanOrEquals",
    "contains", "notContains", "startsWith", "endsWith",
    "semverEquals", "semverNotEquals", "semverGreaterThan", "semverGreaterThanOrEquals",
    "semverLessThan", "semverLessThanOrEquals", "before", "after",
    "includes", "notIncludes", "includesAny", "notIncludesAny", "matches", "notMatches", "in", "notIn",
]

/// Whether the condition engine compares with an operator.
func isKnownOperator(_ op: String) -> Bool { knownOperators.contains(op) }

/// What a key of a condition object is: the group or kind it names, and where it may stand.
private struct KeyRole: OptionSet {
    let rawValue: UInt16
    static let and = KeyRole(rawValue: 1 << 0)
    static let or = KeyRole(rawValue: 1 << 1)
    static let not = KeyRole(rawValue: 1 << 2)
    static let attribute = KeyRole(rawValue: 1 << 3)
    static let variable = KeyRole(rawValue: 1 << 4)
    static let feature = KeyRole(rawValue: 1 << 5)
    static let `operator` = KeyRole(rawValue: 1 << 6)
    static let valueFrom = KeyRole(rawValue: 1 << 7)
    /// Beside an attribute, a variable or a feature comparison, or a reader's.
    static let inAttribute = KeyRole(rawValue: 1 << 8)
    static let inVariable = KeyRole(rawValue: 1 << 9)
    static let inFeature = KeyRole(rawValue: 1 << 10)
    static let inReader = KeyRole(rawValue: 1 << 11)
    /// In a `valueFrom` reading a global variable, or a feature's.
    static let inVariableSource = KeyRole(rawValue: 1 << 12)
    static let inFeatureSource = KeyRole(rawValue: 1 << 13)
    static let groups: KeyRole = [.and, .or, .not]
    static let every = KeyRole(rawValue: .max)
}

/// The role of a key this SDK knows, or none. Names are told apart by their length and first
/// letter, then confirmed, so no key is hashed and short names compare in one step.
private func keyRole(_ key: String) -> KeyRole {
    let utf8 = key.utf8
    switch (utf8.count, utf8.first ?? 0) {
    case (2, UInt8(ascii: "o")): return key == "or" ? .or : []
    case (3, UInt8(ascii: "a")): return key == "and" ? .and : []
    case (3, UInt8(ascii: "n")): return key == "not" ? .not : []
    case (4, UInt8(ascii: "p")): return key == "path" ? [.inVariable, .inVariableSource, .inFeatureSource] : []
    case (5, UInt8(ascii: "v")): return key == "value" ? [.inAttribute, .inVariable, .inReader] : []
    case (7, UInt8(ascii: "e")): return key == "enabled" ? .inFeature : []
    case (7, UInt8(ascii: "f")): return key == "feature" ? [.feature, .inVariable, .inFeature, .inFeatureSource] : []
    case (8, UInt8(ascii: "o")): return key == "operator" ? [.operator, .inAttribute, .inVariable, .inReader] : []
    case (8, UInt8(ascii: "v")): return key == "variable" ? [.variable, .inVariable, .inVariableSource, .inFeatureSource] : []
    case (9, UInt8(ascii: "a")): return key == "attribute" ? [.attribute, .inAttribute] : []
    case (9, UInt8(ascii: "v")):
        if key == "valueFrom" { return [.valueFrom, .inAttribute, .inVariable, .inReader] }
        return key == "variation" ? .inFeature : []
    case (10, UInt8(ascii: "r")): return key == "regexFlags" ? [.inAttribute, .inVariable, .inReader] : []
    default: return []
    }
}

/// What one pass over an object's keys finds.
private struct KeysRead {
    /// Every role any key has, and the roles every key has.
    var any: KeyRole = []
    var all: KeyRole = .every
    var count = 0
    /// Keys no reader's comparison takes, a reader's own key among them.
    var outsideReader = 0
    var firstOutsideReader: String?

    init<Keys: Sequence>(_ keys: Keys) where Keys.Element == String {
        for key in keys {
            let role = keyRole(key)
            any.formUnion(role)
            all.formIntersection(role)
            count += 1
            if !role.contains(.inReader) {
                outsideReader += 1
                if firstOutsideReader.map({ key < $0 }) ?? true { firstOutsideReader = key }
            }
        }
    }
}

/// A key of a condition object, any name.
struct ConditionKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(_ stringValue: String) { self.stringValue = stringValue }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

/// One object of a conditions block, as the unknown check reads it, so decoding a datafile and
/// answering a package's raw conditions follow one rule.
protocol ConditionFields {
    associatedtype Keys: Sequence where Keys.Element == String
    var fieldKeys: Keys { get }
    /// The key's value when it is text.
    func textField(_ key: String) -> String?
    /// The key's value when it is an object.
    func objectField(_ key: String) -> Self?
}

extension Dictionary: ConditionFields where Key == String, Value == AnyValue {
    var fieldKeys: Keys { keys }
    func textField(_ key: String) -> String? {
        if case .string(let text)? = self[key] { return text }
        return nil
    }
    func objectField(_ key: String) -> [String: AnyValue]? {
        if case .object(let object)? = self[key] { return object }
        return nil
    }
}

extension KeyedDecodingContainer: ConditionFields where K == ConditionKey {
    var fieldKeys: LazyMapSequence<[ConditionKey], String> { allKeys.lazy.map(\.stringValue) }
    func textField(_ key: String) -> String? { try? decodeIfPresent(String.self, forKey: ConditionKey(key)) }
    func objectField(_ key: String) -> KeyedDecodingContainer<ConditionKey>? {
        try? nestedContainer(keyedBy: ConditionKey.self, forKey: ConditionKey(key))
    }
}

/// The first of `keys` in sorted order that `matches`, besides `own`, walked without sorting or
/// allocating, so a check that finds nothing costs one pass.
private func firstKey<Keys: Sequence>(
    _ keys: Keys,
    besides own: String? = nil,
    where matches: (String) -> Bool
) -> String? where Keys.Element == String {
    var first: String?
    for key in keys where key != own && matches(key) {
        if first.map({ key < $0 }) ?? true { first = key }
    }
    return first
}

private func described<Keys: Sequence>(_ keys: Keys) -> String where Keys.Element == String {
    keys.sorted().joined(separator: ", ")
}

/// The first construct one object of a conditions block holds that this SDK, or a package's
/// `readers`, do not know, described for a diagnostic, or nil. A group's children are left to the
/// caller, which walks them as it decodes or matches them.
func unsupportedConstruct<Fields: ConditionFields>(in fields: Fields, readers: [String: ConditionReader]?) -> String? {
    let keys = fields.fieldKeys
    let read = KeysRead(keys)
    // A group is the first of `and`, `or` and `not`, with nothing beside it.
    if !read.any.isDisjoint(with: .groups) {
        guard read.count > 1 else { return nil }
        let group = read.any.contains(.and) ? "and" : read.any.contains(.or) ? "or" : "not"
        return firstKey(keys, besides: group, where: { _ in true }).map { "key \($0)" }
    }
    // A comparison's kind is the first of `attribute`, `variable` and `feature`, so
    // `{ feature, variable }` compares a variable, or else a key a package's reader answers.
    let allowed: KeyRole
    if read.any.contains(.attribute) { allowed = .inAttribute }
    else if read.any.contains(.variable) { allowed = .inVariable }
    else if read.any.contains(.feature) { allowed = .inFeature }
    else {
        // The reader's own key is the only one a reader's comparison does not take.
        guard read.outsideReader == 1, let reader = read.firstOutsideReader, readers?[reader] != nil else {
            return unknownReaderComparison(keys, readers: readers)
        }
        allowed = .inReader
    }
    if allowed != .inReader, !read.all.contains(allowed) {
        return firstKey(keys, where: { !keyRole($0).contains(allowed) }).map { "key \($0)" }
    }
    if read.any.contains(.operator), let op = fields.textField("operator"), !isKnownOperator(op) { return "operator \(op)" }
    guard read.any.contains(.valueFrom) else { return nil }
    guard let from = fields.objectField("valueFrom") else { return "valueFrom " }
    return unsupportedSource(from, readers: readers)
}

/// Describes a comparison of no kind this SDK knows, or a reader's with a key beside it.
private func unknownReaderComparison<Keys: Sequence>(_ keys: Keys, readers: [String: ConditionReader]?) -> String
where Keys.Element == String {
    let outside = { (key: String) in !keyRole(key).contains(.inReader) }
    guard let readers, let reader = firstKey(keys, where: { outside($0) && readers[$0] != nil }) else {
        return "comparison \(described(keys))"
    }
    return "key \(firstKey(keys, besides: reader, where: outside) ?? reader)"
}

/// What `valueFrom` reads must be an object naming one source this SDK or a package's readers
/// know, as text, with only the keys that source takes: `{ attribute }`, `{ variable, path? }`,
/// `{ feature, variable, path? }` or a reader's key alone. `feature` decides first, since
/// `{ feature, variable }` reads a feature's variable.
private func unsupportedSource<Fields: ConditionFields>(_ from: Fields, readers: [String: ConditionReader]?) -> String? {
    let keys = from.fieldKeys
    let read = KeysRead(keys)
    let fits: Bool
    if read.any.contains(.feature) {
        fits = read.all.contains(.inFeatureSource) && from.textField("feature") != nil && from.textField("variable") != nil
    } else if read.any.contains(.attribute) {
        fits = read.count == 1 && from.textField("attribute") != nil
    } else if read.any.contains(.variable) {
        fits = read.all.contains(.inVariableSource) && from.textField("variable") != nil
    } else {
        fits = read.count == 1 && read.firstOutsideReader.map { readers?[$0] != nil && from.textField($0) != nil } ?? false
    }
    return fits ? nil : "valueFrom \(described(keys))"
}

/// The first construct raw conditions hold that this SDK, or a package's `readers`, do not know,
/// described for a diagnostic, or nil when it knows them all.
func findUnsupportedCondition(_ conditions: AnyValue, readers: [String: ConditionReader]?) -> String? {
    switch conditions {
    case .array(let items):
        for item in items {
            if let found = findUnsupportedCondition(item, readers: readers) { return found }
        }
        return nil
    case .object(let fields):
        if let found = unsupportedConstruct(in: fields, readers: readers) { return found }
        // A group known to have its one key, whose children are walked in turn.
        guard fields.count == 1, let (key, children) = fields.first,
              key == "and" || key == "or" || key == "not" else { return nil }
        return findUnsupportedCondition(children, readers: readers)
    default:
        return nil
    }
}

/// The first construct a decoded conditions block holds that this SDK does not know, or nil.
/// Decoding keeps such objects as they were written, and conditions built in code are checked
/// for their operators and sources too.
func findUnsupportedCondition(_ condition: Condition) -> String? {
    switch condition {
    case .unsupported(let raw):
        // Nil for a known shape written wrongly, such as an uncompiled path, which fails the
        // evaluation that reaches it instead.
        return findUnsupportedCondition(raw, readers: nil)
    case .predicate(let predicate):
        return unsupportedComparison(predicate.operator, predicate.valueFrom)
    case .variable(let variable):
        return unsupportedComparison(variable.operator, variable.valueFrom)
    case .and(let items), .or(let items), .not(let items), .list(let items):
        for item in items {
            if let found = findUnsupportedCondition(item) { return found }
        }
        return nil
    case .all, .null, .invalid, .feature, .invalidToken:
        return nil
    }
}

/// A comparison in a datafile reads no package's reader.
private func unsupportedComparison(_ op: String, _ from: ConditionSource?) -> String? {
    if !isKnownOperator(op) { return "operator \(op)" }
    if case .reader(let name, _)? = from { return "valueFrom \(name)" }
    return nil
}

/// The warning for conditions with a construct this SDK does not know. `entityKey` and
/// `featurevisorVersion` are left out when there are none.
func unsupportedConditionDiagnostic(
    entityType: String,
    entityKey: String?,
    construct: String,
    featurevisorVersion: String?
) -> FeaturevisorDiagnostic {
    var details: [String: AnyValue] = ["entityType": .string(entityType), "construct": .string(construct)]
    if let entityKey { details["entityKey"] = .string(entityKey) }
    if let featurevisorVersion { details["featurevisorVersion"] = .string(featurevisorVersion) }
    return FeaturevisorDiagnostic(
        level: .warn,
        code: "condition_unsupported",
        message: "Conditions with \(construct) are newer than this SDK, so they do not match",
        details: details
    )
}
