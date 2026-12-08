import Foundation

/// A package's conditions, such as a schema mutation's, as Core writes them,
/// walked as raw values. The typed `Condition` has no case for a leaf only a
/// package knows, such as `input`, so groups and those leaves are answered here,
/// and every other leaf by the instance's own engine, in the same session, with
/// the package's readers for what `valueFrom` reads. Conditions holding a
/// construct neither this SDK nor the readers know do not match at all, even
/// under `not`, and report `condition_unsupported` once.
func packageConditionsAreMatched(
    _ conditions: AnyValue,
    options: EvaluateOptions,
    readers: [String: ConditionReader]
) throws -> Bool {
    var options = options
    options.readers = readers
    do { return try packageConditionsMatch(conditions, options: options, readers: readers) }
    catch is InvalidSelector { return false }
}

/// Conditions given as text are parsed and checked once per text and set of readers, others are
/// checked on every call, then they are matched. A construct nobody knows is reported once.
private func packageConditionsMatch(
    _ conditions: AnyValue,
    options: EvaluateOptions,
    readers: [String: ConditionReader]
) throws -> Bool {
    let parsed: AnyValue
    let construct: String?
    if case .string(let text) = conditions {
        if text == "*" { return true }
        switch parsedConditions(text, readers: readers) {
        case .parsed(let value, let found):
            parsed = value
            construct = found
        case .failed(let error):
            // Reported on every call, as JavaScript does, and never kept.
            options.dependencies.reportDiagnostic(FeaturevisorDiagnostic(
                level: .error, code: "conditions_parse_error", message: "Error parsing conditions",
                originalError: String(describing: error), details: ["conditions": .string(text)]
            ))
            return false
        case .notJSON:
            // A bare segment key.
            return try matchCondition(.invalidToken(text), options: options)
        }
    } else {
        parsed = conditions
        construct = findUnsupportedCondition(conditions, readers: readers)
    }
    if let construct {
        let entry = options.entry
        options.dependencies.evaluationData.reportUnsupportedPackageConditions(
            conditions,
            readers: readers,
            construct: construct,
            type: entry?.type ?? "package",
            key: entry?.key
        )
        throw InvalidSelector()
    }
    return try packageConditionsMatchParsed(parsed, options: options, readers: readers)
}

/// Every construct here is known, so a group has its one key and a leaf only keys its kind takes.
private func packageConditionsMatchParsed(
    _ conditions: AnyValue,
    options: EvaluateOptions,
    readers: [String: ConditionReader]
) throws -> Bool {
    switch conditions {
    case .string:
        return try packageConditionsMatch(conditions, options: options, readers: readers)
    case .array(let items):
        guard !items.isEmpty else { return false }
        for item in items where try !packageConditionsMatchParsed(item, options: options, readers: readers) { return false }
        return true
    case .object(let leaf):
        if leaf["attribute"] != nil || leaf["variable"] != nil || leaf["feature"] != nil {
            switch packageComparison(leaf, readers: readers) {
            case .condition(let condition)?:
                return try matchCondition(condition, options: options)
            case .reads(let left, let op, let other)?:
                return try readIsMatched(try readConditionSide(left, options: options), operator: op, valueFrom: other, options: options)
            case nil:
                return false
            }
        }
        if case .array(let items)? = leaf["and"] {
            guard !items.isEmpty else { return false }
            for item in items where try !packageConditionsMatchParsed(item, options: options, readers: readers) { return false }
            return true
        }
        if case .array(let items)? = leaf["or"] {
            for item in items where try packageConditionsMatchParsed(item, options: options, readers: readers) { return true }
            return false
        }
        if case .array(let items)? = leaf["not"] {
            guard !items.isEmpty else { return false }
            for item in items where try !packageConditionsMatchParsed(item, options: options, readers: readers) { return true }
            return false
        }
        // A leaf only a package knows, such as `input`, is read through the package's reader. The
        // unknown check leaves one reader's key per leaf, so walking the few readers finds it
        // with fewer lookups than walking the leaf's keys.
        if let kind = readers.keys.first(where: { leaf[$0] != nil }) {
            return try readerLeafIsMatched(leaf, kind: kind, readers: readers, options: options)
        }
        return false
    default:
        return false
    }
}

private func readerLeafIsMatched(
    _ leaf: [String: AnyValue],
    kind: String,
    readers: [String: ConditionReader],
    options: EvaluateOptions
) throws -> Bool {
    guard case .string(let op)? = leaf["operator"], case .string(let path)? = leaf[kind],
          let reader = readers[kind] else { return false }
    var regexFlags: String?
    if case .string(let flags)? = leaf["regexFlags"] { regexFlags = flags }
    let actual = reader(path)
    // `value` is always a value. `valueFrom` reads the other side, such as another input.
    guard case .object(let from)? = leaf["valueFrom"] else {
        return try readerValueIsMatched(actual, operator: op, expected: leaf["value"], regexFlags: regexFlags, options: options)
    }
    guard let read = conditionRead(from, readers: readers) else { return false }
    guard case .reader(let other, let otherPath) = read else {
        // An attribute, a variable or a feature's variable is read as any comparison reads them,
        // with the safe rule for a missing side.
        return try readIsMatched(actual, operator: op, valueFrom: read, options: options)
    }
    // Two of a package's reads keep the answers they have had since 4.14. A pattern read from
    // a value is one nobody reviewed, so it never runs.
    guard op != "matches", op != "notMatches" else { return false }
    return try readerValueIsMatched(actual, operator: op, expected: readers[other]?(otherPath), regexFlags: regexFlags, options: options)
}

/// A reader's value compared with a value, or with nothing when there is none.
private func readerValueIsMatched(
    _ actual: AnyValue?,
    operator op: String,
    expected: AnyValue?,
    regexFlags: String?,
    options: EvaluateOptions
) throws -> Bool {
    if expected == nil {
        // Without a value to compare, JavaScript compares with undefined, which only an absent read equals.
        if op == "equals" { return actual == nil }
        if op == "notEquals" { return actual != nil }
    }
    return try options.dependencies.evaluationData.valueIsMatched(
        actual,
        operator: op,
        expected: expected,
        regexFlags: regexFlags
    )
}

/// An attribute, variable or feature leaf of a package's conditions.
private enum PackageComparison {
    /// A comparison the instance's engine answers, as it would in a datafile.
    case condition(Condition)
    /// An attribute or a variable compared with what one of the package's readers answers.
    case reads(ConditionRead, operator: String, other: ConditionRead)
}

/// A comparison built from a leaf the unknown check has passed, or nil for one written wrongly.
private func packageComparison(_ leaf: [String: AnyValue], readers: [String: ConditionReader]) -> PackageComparison? {
    var regexFlags: String?
    if case .string(let flags)? = leaf["regexFlags"] { regexFlags = flags }
    // What `valueFrom` reads: a source a datafile could name, or else one of the readers.
    var valueFrom: ConditionSource?
    var reader: ConditionRead?
    if case .object(let from)? = leaf["valueFrom"] {
        switch conditionRead(from, readers: readers) {
        case .attribute(let attribute)?: valueFrom = .attribute(attribute)
        case .variable(let feature, let variable, let path)?: valueFrom = .variable(feature: feature, variable: variable, path: path)
        case let read?: reader = read
        case nil: return nil
        }
    }
    if leaf["attribute"] != nil {
        guard case .string(let attribute)? = leaf["attribute"], case .string(let op)? = leaf["operator"] else { return nil }
        if let reader { return .reads(.attribute(attribute), operator: op, other: reader) }
        return .condition(.predicate(ConditionPredicate(
            attribute: attribute, operator: op, value: leaf["value"], regexFlags: regexFlags, valueFrom: valueFrom
        )))
    }
    if leaf["variable"] != nil {
        guard case .string(let variable)? = leaf["variable"], case .string(let op)? = leaf["operator"] else { return nil }
        var feature: FeatureKey?
        if let value = leaf["feature"] {
            guard case .string(let key) = value else { return nil }
            feature = key
        }
        var path: [VariableConditionPathPart]?
        if let value = leaf["path"] {
            guard let parts = pathParts(value) else { return nil }
            path = parts
        }
        if let reader { return .reads(.variable(feature: feature, variable: variable, path: path), operator: op, other: reader) }
        return .condition(.variable(VariableCondition(
            feature: feature, variable: variable, path: path, operator: op,
            value: leaf["value"], regexFlags: regexFlags, valueFrom: valueFrom
        )))
    }
    guard case .string(let feature)? = leaf["feature"] else { return nil }
    var enabled: Bool?
    if case .bool(let flag)? = leaf["enabled"] { enabled = flag }
    var variation: VariationValue?
    if case .string(let value)? = leaf["variation"] { variation = value }
    return .condition(.feature(FeatureCondition(feature: feature, enabled: enabled, variation: variation)))
}

/// What a `valueFrom` the unknown check has passed reads, or nil for one written wrongly.
private func conditionRead(_ from: [String: AnyValue], readers: [String: ConditionReader]) -> ConditionRead? {
    var path: [VariableConditionPathPart]?
    if let value = from["path"] {
        guard let parts = pathParts(value) else { return nil }
        path = parts
    }
    if case .string(let feature)? = from["feature"] {
        guard case .string(let variable)? = from["variable"] else { return nil }
        return .variable(feature: feature, variable: variable, path: path)
    }
    if case .string(let attribute)? = from["attribute"] { return .attribute(attribute) }
    if case .string(let variable)? = from["variable"] { return .variable(feature: nil, variable: variable, path: path) }
    for (name, value) in from where readers[name] != nil {
        if case .string(let readerPath) = value { return .reader(name, path: readerPath) }
    }
    return nil
}

/// A compiled path: keys as text and indexes as whole numbers.
private func pathParts(_ value: AnyValue) -> [VariableConditionPathPart]? {
    guard case .array(let items) = value else { return nil }
    var parts: [VariableConditionPathPart] = []
    parts.reserveCapacity(items.count)
    for item in items {
        switch item {
        case .string(let key): parts.append(.key(key))
        case .int(let index): parts.append(.index(index))
        case .double(let number) where number.rounded(.towardZero) == number && abs(number) < 9_007_199_254_740_992:
            parts.append(.index(Int(number)))
        default: return nil
        }
    }
    return parts
}

/// Conditions written as text, parsed, with what the unknown check found in them for each set of
/// reader names, "" for nothing, since the check depends on nothing else. Guarded by its lock.
private final class ParsedText: @unchecked Sendable {
    let conditions: AnyValue
    var checked: [String: String] = [:]
    init(_ conditions: AnyValue) { self.conditions = conditions }
}

private let parsedConditionsLock = FeaturevisorLock()
nonisolated(unsafe) private var parsedConditionsCache: [String: ParsedText] = [:]

private enum ParsedConditions {
    /// The conditions, and the first construct they hold that nobody knows.
    case parsed(AnyValue, String?)
    case failed(Error)
    case notJSON
}

/// The readers' names, in one order whatever the order they were given in.
private func readerNames(_ readers: [String: ConditionReader]) -> String {
    readers.count < 2 ? readers.keys.first ?? "" : readers.keys.sorted().joined(separator: "\u{0}")
}

/// Conditions written as JSON text, as Core writes them by default, parsed and checked once.
/// Only text that starts like JSON is parsed, so a bare segment key stays a key. Letting the
/// texts go at the bound only costs checking them again: what was reported stays reported.
private func parsedConditions(_ text: String, readers: [String: ConditionReader]) -> ParsedConditions {
    guard let first = text.unicodeScalars.first(where: { !CharacterSet.whitespacesAndNewlines.contains($0) }),
          first == "{" || first == "[" || first == "\"" else { return .notJSON }
    let names = readerNames(readers)
    if let (parsed, checked) = parsedConditionsLock.withLock({ parsedConditionsCache[text].map { ($0, $0.checked[names]) } }) {
        if let checked { return .parsed(parsed.conditions, checked.isEmpty ? nil : checked) }
        let found = findUnsupportedCondition(parsed.conditions, readers: readers)
        parsedConditionsLock.withLock { parsed.checked[names] = found ?? "" }
        return .parsed(parsed.conditions, found)
    }
    let conditions: AnyValue
    do { conditions = try JSONDecoder().decode(AnyValue.self, from: Data(text.utf8)) }
    catch { return .failed(error) }
    let found = findUnsupportedCondition(conditions, readers: readers)
    let parsed = ParsedText(conditions)
    parsed.checked[names] = found ?? ""
    parsedConditionsLock.withLock {
        if parsedConditionsCache.count >= 1024 { parsedConditionsCache.removeAll() }
        parsedConditionsCache[text] = parsed
    }
    return .parsed(conditions, found)
}
