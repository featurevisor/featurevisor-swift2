import Foundation

/// A package's conditions, such as a schema mutation's, as Core writes them,
/// walked as raw values. The typed `Condition` has no case for a leaf only a
/// package knows, such as `input`, so groups and those leaves are answered here,
/// and every other leaf by the instance's own engine, in the same session.
func packageConditionsAreMatched(
    _ conditions: AnyValue,
    options: EvaluateOptions,
    readers: [String: ConditionReader]
) throws -> Bool {
    switch conditions {
    case .string(let text):
        if text == "*" { return true }
        switch parsedConditions(text) {
        case .parsed(let parsed):
            return try packageConditionsAreMatched(parsed, options: options, readers: readers)
        case .failed(let error):
            // Reported on every call, as JavaScript does, and never kept.
            options.dependencies.reportDiagnostic(FeaturevisorDiagnostic(
                level: .error, code: "conditions_parse_error", message: "Error parsing conditions",
                originalError: String(describing: error), details: ["conditions": .string(text)]
            ))
            return false
        case .notJSON:
            // A bare segment key.
            return try conditionsAreMatched(.invalidToken(text), options: options)
        }
    case .array(let items):
        guard !items.isEmpty else { return false }
        for item in items where try !packageConditionsAreMatched(item, options: options, readers: readers) { return false }
        return true
    case .object(let leaf):
        if leaf["attribute"] != nil || leaf["variable"] != nil || leaf["feature"] != nil {
            guard let condition = typedCondition(.object(leaf)) else { return false }
            return try conditionsAreMatched(condition, options: options)
        }
        // A leaf only a package knows, such as `input`, is read through the package's reader.
        if let kind = leaf.keys.sorted().first(where: { readers[$0] != nil }), let reader = readers[kind] {
            return try readerLeafIsMatched(leaf, reader: reader, kind: kind, readers: readers, options: options)
        }
        if case .array(let items)? = leaf["and"] {
            guard !items.isEmpty else { return false }
            for item in items where try !packageConditionsAreMatched(item, options: options, readers: readers) { return false }
            return true
        }
        if case .array(let items)? = leaf["or"] {
            for item in items where try packageConditionsAreMatched(item, options: options, readers: readers) { return true }
            return false
        }
        if case .array(let items)? = leaf["not"] {
            guard !items.isEmpty else { return false }
            for item in items where try !packageConditionsAreMatched(item, options: options, readers: readers) { return true }
            return false
        }
        return false
    default:
        return false
    }
}

private func readerLeafIsMatched(
    _ leaf: [String: AnyValue],
    reader: ConditionReader,
    kind: String,
    readers: [String: ConditionReader],
    options: EvaluateOptions
) throws -> Bool {
    guard case .string(let op)? = leaf["operator"], case .string(let path)? = leaf[kind] else { return false }
    // `value` is always a value. `valueFrom` reads the other side, such as another input.
    var expected = leaf["value"]
    if let from = leaf["valueFrom"] {
        guard case .object(let source) = from,
              let other = source.keys.sorted().first(where: { readers[$0] != nil }),
              case .string(let otherPath)? = source[other],
              // A pattern read from a value is one nobody reviewed, so it never runs.
              !op.hasSuffix("atches") else { return false }
        expected = readers[other]?(otherPath)
    }
    let actual = reader(path)
    if expected == nil {
        // Without a value to compare, JavaScript compares with undefined, which only an absent read equals.
        if op == "equals" { return actual == nil }
        if op == "notEquals" { return actual != nil }
    }
    let regexFlags: String?
    if case .string(let flags)? = leaf["regexFlags"] { regexFlags = flags } else { regexFlags = nil }
    return try options.dependencies.evaluationData.valueIsMatched(
        actual,
        operator: op,
        expected: expected,
        regexFlags: regexFlags
    )
}

/// A leaf the instance's engine answers, as the typed condition decoding gives it.
private func typedCondition(_ value: AnyValue) -> Condition? {
    guard case .object(let leaf) = value else { return nil }
    if leaf["attribute"] != nil {
        guard case .string(let attribute)? = leaf["attribute"], case .string(let op)? = leaf["operator"] else { return nil }
        var regexFlags: String?
        if case .string(let flags)? = leaf["regexFlags"] { regexFlags = flags }
        return .predicate(ConditionPredicate(attribute: attribute, operator: op, value: leaf["value"], regexFlags: regexFlags))
    }
    if leaf["variable"] == nil, case .string(let feature)? = leaf["feature"] {
        var enabled: Bool?
        if case .bool(let flag)? = leaf["enabled"] { enabled = flag }
        var variation: VariationValue?
        if case .string(let value)? = leaf["variation"] { variation = value }
        return .feature(FeatureCondition(feature: feature, enabled: enabled, variation: variation))
    }
    guard let data = try? JSONEncoder().encode(value) else { return nil }
    return try? JSONDecoder().decode(Condition.self, from: data)
}

private let parsedConditionsLock = FeaturevisorLock()
nonisolated(unsafe) private var parsedConditionsCache: [String: AnyValue] = [:]

private enum ParsedConditions {
    case parsed(AnyValue)
    case failed(Error)
    case notJSON
}

/// Conditions written as JSON text, as Core writes them by default, parsed once.
/// Only text that starts like JSON is parsed, so a bare segment key stays a key.
private func parsedConditions(_ text: String) -> ParsedConditions {
    guard let first = text.unicodeScalars.first(where: { !CharacterSet.whitespacesAndNewlines.contains($0) }),
          first == "{" || first == "[" || first == "\"" else { return .notJSON }
    if let cached = parsedConditionsLock.withLock({ parsedConditionsCache[text] }) { return .parsed(cached) }
    let parsed: AnyValue
    do { parsed = try JSONDecoder().decode(AnyValue.self, from: Data(text.utf8)) }
    catch { return .failed(error) }
    parsedConditionsLock.withLock {
        if parsedConditionsCache.count >= 1024 { parsedConditionsCache.removeAll() }
        parsedConditionsCache[text] = parsed
    }
    return .parsed(parsed)
}
