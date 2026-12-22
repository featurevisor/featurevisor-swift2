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
    do { return try packageConditionsMatch(conditions, options: options, readers: readers) }
    catch is InvalidSelector { return false }
}

/// What a condition's `valueFrom` reads: an attribute of the context, or a global or feature's
/// variable through the session, with sticky values and modules. Nil is no value, which is not
/// null, and so is a source nobody knows.
func packageRead(_ source: AnyValue, options: EvaluateOptions) throws -> AnyValue? {
    guard case .object(let from) = source, case .source(let read)? = conditionRead(from, readers: [:]) else { return nil }
    return try readConditionSide(read, options: options)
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
    case .object(let object):
        let leaf = PackageLeaf(object)
        if leaf.kind.contains(.attribute) { return try attributeLeafIsMatched(leaf, options: options, readers: readers) }
        if leaf.kind.contains(.variable) || leaf.kind.contains(.feature) {
            guard let condition = typedLeaf(leaf, readers: readers) else { return false }
            switch condition {
            case .condition(let condition):
                return try matchCondition(condition, options: options)
            case .reads(let left, let op, let name, let path):
                return try readerIsMatched(try readConditionSide(left, options: options), operator: op, reader: name, path: path, readers: readers)
            }
        }
        if !leaf.kind.isDisjoint(with: .groups) {
            guard let items = leaf.items else { return false }
            if leaf.kind.contains(.and) {
                guard !items.isEmpty else { return false }
                for item in items where try !packageConditionsMatchParsed(item, options: options, readers: readers) { return false }
                return true
            }
            if leaf.kind.contains(.or) {
                for item in items where try packageConditionsMatchParsed(item, options: options, readers: readers) { return true }
                return false
            }
            guard !items.isEmpty else { return false }
            for item in items where try !packageConditionsMatchParsed(item, options: options, readers: readers) { return true }
            return false
        }
        // A leaf only a package knows, such as `input`, is read through the package's reader. The
        // unknown check leaves its reader's key as the one key a reader's comparison does not take.
        if let kind = leaf.outsideKey, let reader = readers[kind] {
            return try readerLeafIsMatched(leaf, reader: reader, readers: readers, options: options)
        }
        return false
    default:
        return false
    }
}

/// One object of a package's conditions, read in one pass over its keys, so no key is looked up.
/// The unknown check has passed it, so each key is one its kind takes, or its reader's own. Text
/// fields keep their text, nil when they hold something else, and `kind` says which are there.
/// Noncopyable, since Swift copied the whole struct, retaining every field, each time one was
/// built and read.
private struct PackageLeaf: ~Copyable {
    /// The groups and kinds its keys name.
    var kind: KeyRole = []
    var attribute: String?
    var variable: String?
    var feature: String?
    var `operator`: String?
    var regexFlags: String?
    var variation: String?
    var enabled: Bool?
    /// Absent differs from null.
    var value: AnyValue?
    var valueFrom: [String: AnyValue]?
    var path: AnyValue?
    /// A group's items.
    var items: [AnyValue]?
    /// The key a reader's comparison does not take, its reader's own, with its text.
    var outsideKey: String?
    var outsideText: String?

    init(_ object: [String: AnyValue]) {
        var kind: KeyRole = []
        var attribute: String?, variable: String?, feature: String?, op: String?, regexFlags: String?
        var variation: String?, enabled: Bool?, value: AnyValue?, valueFrom: [String: AnyValue]?
        var path: AnyValue?, items: [AnyValue]?, outsideKey: String?, outsideText: String?
        for (key, field) in object {
            let role = keyRole(key)
            if !role.contains(.inReader) {
                outsideKey = key
                outsideText = field.text
            }
            if role.contains(.attribute) {
                kind.insert(.attribute)
                attribute = field.text
            } else if role.contains(.operator) {
                op = field.text
            } else if role.contains(.value) {
                value = field
            } else if role.contains(.variable) {
                kind.insert(.variable)
                variable = field.text
            } else if role.contains(.feature) {
                kind.insert(.feature)
                feature = field.text
            } else if role.contains(.valueFrom) {
                if case .object(let from) = field { valueFrom = from }
            } else if role.contains(.regexFlags) {
                regexFlags = field.text
            } else if role.contains(.path) {
                path = field
            } else if role.contains(.enabled) {
                if case .bool(let flag) = field { enabled = flag }
            } else if role.contains(.variation) {
                variation = field.text
            } else if !role.isDisjoint(with: .groups) {
                kind.formUnion(role)
                if case .array(let list) = field { items = list }
            }
        }
        self.kind = kind
        self.attribute = attribute
        self.variable = variable
        self.feature = feature
        self.operator = op
        self.regexFlags = regexFlags
        self.variation = variation
        self.enabled = enabled
        self.value = value
        self.valueFrom = valueFrom
        self.path = path
        self.items = items
        self.outsideKey = outsideKey
        self.outsideText = outsideText
    }
}

private extension AnyValue {
    /// The value's text, or nil when it is not text.
    var text: String? {
        if case .string(let text) = self { return text }
        return nil
    }
}

/// An attribute compared with a value, or with what `valueFrom` reads: another attribute, a
/// variable or one of the package's readers. The comparison is answered as a datafile's is,
/// without building a condition for it.
private func attributeLeafIsMatched(
    _ leaf: borrowing PackageLeaf,
    options: EvaluateOptions,
    readers: [String: ConditionReader]
) throws -> Bool {
    var valueFrom: ConditionSource?
    if let from = leaf.valueFrom {
        switch conditionRead(from, readers: readers) {
        case .source(.attribute(let attribute))?: valueFrom = .attribute(attribute)
        case .source(let read)?:
            guard let attribute = leaf.attribute, let op = leaf.operator else { return false }
            return try readIsMatched(resolvePath(options.dependencies.context, attribute), operator: op, valueFrom: read, options: options)
        case .reader(let name, let path)?:
            guard let attribute = leaf.attribute, let op = leaf.operator else { return false }
            return try readerIsMatched(resolvePath(options.dependencies.context, attribute), operator: op, reader: name, path: path, readers: readers)
        case nil: return false
        }
    }
    guard let attribute = leaf.attribute, let op = leaf.operator else { return false }
    return options.dependencies.evaluationData.predicateIsMatched(
        ConditionPredicate(attribute: attribute, operator: op, value: leaf.value, regexFlags: leaf.regexFlags, valueFrom: valueFrom),
        context: options.dependencies.context
    )
}

/// What one side of a comparison reads, compared with what one of the package's readers answers.
/// Nothing on the other side is read when this side is missing, since nothing can match.
private func readerIsMatched(
    _ value: AnyValue?,
    operator op: String,
    reader name: String,
    path: String,
    readers: [String: ConditionReader]
) throws -> Bool {
    try readsAreMatched(value, value == nil ? nil : readers[name]?(path), operator: op)
}

private func readerLeafIsMatched(
    _ leaf: borrowing PackageLeaf,
    reader: ConditionReader,
    readers: [String: ConditionReader],
    options: EvaluateOptions
) throws -> Bool {
    guard let op = leaf.operator, let path = leaf.outsideText else { return false }
    let regexFlags = leaf.regexFlags
    let actual = reader(path)
    // `value` is always a value. `valueFrom` reads the other side, such as another input.
    guard let from = leaf.valueFrom else {
        return try readerValueIsMatched(actual, operator: op, expected: leaf.value, regexFlags: regexFlags, options: options)
    }
    guard let read = conditionRead(from, readers: readers) else { return false }
    guard case .reader(let other, let otherPath) = read else {
        // An attribute, a variable or a feature's variable is read as any comparison reads them,
        // with the safe rule for a missing side.
        guard case .source(let source) = read else { return false }
        return try readIsMatched(actual, operator: op, valueFrom: source, options: options)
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

/// A variable or feature leaf of a package's conditions.
private enum PackageComparison {
    /// A comparison the instance's engine answers, as it would in a datafile.
    case condition(Condition)
    /// A variable compared with what one of the package's readers answers.
    case reads(ConditionRead, operator: String, reader: String, path: String)
}

/// A variable or feature comparison built from a leaf the unknown check has passed, or nil for
/// one written wrongly.
private func typedLeaf(_ leaf: borrowing PackageLeaf, readers: [String: ConditionReader]) -> PackageComparison? {
    if leaf.kind.contains(.variable) {
        // What `valueFrom` reads: a source a datafile could name, or else one of the readers.
        var valueFrom: ConditionSource?
        var reader: (name: String, path: String)?
        if let from = leaf.valueFrom {
            switch conditionRead(from, readers: readers) {
            case .source(.attribute(let attribute))?: valueFrom = .attribute(attribute)
            case .source(.variable(let feature, let variable, let path))?: valueFrom = .variable(feature: feature, variable: variable, path: path)
            case .reader(let name, let path)?: reader = (name, path)
            case nil: return nil
            }
        }
        guard let variable = leaf.variable, let op = leaf.operator else { return nil }
        var feature: FeatureKey?
        if leaf.kind.contains(.feature) {
            guard let key = leaf.feature else { return nil }
            feature = key
        }
        var path: [VariableConditionPathPart]?
        if let value = leaf.path {
            guard let parts = pathParts(value) else { return nil }
            path = parts
        }
        if let reader {
            return .reads(.variable(feature: feature, variable: variable, path: path), operator: op, reader: reader.name, path: reader.path)
        }
        return .condition(.variable(VariableCondition(
            feature: feature, variable: variable, path: path, operator: op,
            value: leaf.value, regexFlags: leaf.regexFlags, valueFrom: valueFrom
        )))
    }
    guard let feature = leaf.feature else { return nil }
    return .condition(.feature(FeatureCondition(feature: feature, enabled: leaf.enabled, variation: leaf.variation)))
}

/// What a `valueFrom` reads: a source a datafile could name, or one of the package's readers.
private enum PackageRead {
    case source(ConditionRead)
    case reader(String, path: String)
}

/// What a `valueFrom` the unknown check has passed reads, or nil for one written wrongly. The
/// check leaves `{ attribute }`, `{ variable, path? }`, `{ feature, variable, path? }` or one
/// reader's key, so one pass over the keys tells them apart, and only a reader is looked up.
private func conditionRead(_ from: [String: AnyValue], readers: [String: ConditionReader]) -> PackageRead? {
    var attribute: String?, variable: String?, feature: AnyValue?, path: AnyValue?
    var reader: (name: String, value: AnyValue)?
    for (key, value) in from {
        let role = keyRole(key)
        if role.contains(.attribute) {
            if case .string(let text) = value { attribute = text }
        } else if role.contains(.variable) {
            if case .string(let text) = value { variable = text }
        } else if role.contains(.feature) {
            feature = value
        } else if role.contains(.path) {
            path = value
        } else {
            reader = (key, value)
        }
    }
    var parts: [VariableConditionPathPart]?
    if let path {
        guard let compiled = pathParts(path) else { return nil }
        parts = compiled
    }
    if case .string(let feature)? = feature {
        guard let variable else { return nil }
        return .source(.variable(feature: feature, variable: variable, path: parts))
    }
    if let attribute { return .source(.attribute(attribute)) }
    if let variable { return .source(.variable(feature: nil, variable: variable, path: parts)) }
    if let reader, readers[reader.name] != nil, case .string(let readerPath) = reader.value {
        return .reader(reader.name, path: readerPath)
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

/// Conditions written as text, and the names of the readers they were checked with.
private struct CheckedText: Hashable {
    let text: String
    let readers: String
}

/// Text conditions, parsed, with the first construct they hold that nobody knows, for each set of
/// reader names, since the check depends on nothing else. One lookup finds both. Guarded by its
/// lock, and bounded, since text a package makes up at run time could otherwise grow it with every
/// call: at the bound it starts over, which only costs parsing and checking again.
private let parsedConditionsLock = FeaturevisorLock()
let parsedConditionsBound = 1024
nonisolated(unsafe) private var parsedConditionsCache: [CheckedText: (conditions: AnyValue, construct: String?)] = [:]

/// How many texts and sets of readers the parse cache holds, for tests.
func parsedConditionsCount() -> Int { parsedConditionsLock.withLock { parsedConditionsCache.count } }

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

/// The first character of text that is not whitespace or a line break. Printable ASCII, which
/// conditions and segment keys start with, is neither, so only other text asks `CharacterSet`.
private func firstVisibleScalar(_ text: String) -> Unicode.Scalar? {
    if let byte = text.utf8.first, byte > 0x20, byte < 0x80 { return Unicode.Scalar(byte) }
    return text.unicodeScalars.first(where: { !CharacterSet.whitespacesAndNewlines.contains($0) })
}

/// Conditions written as JSON text, as Core writes them by default, parsed and checked once for
/// each set of readers. Only text that starts like JSON is parsed, so a bare segment key stays a key.
private func parsedConditions(_ text: String, readers: [String: ConditionReader]) -> ParsedConditions {
    guard let first = firstVisibleScalar(text), first == "{" || first == "[" || first == "\"" else { return .notJSON }
    let key = CheckedText(text: text, readers: readerNames(readers))
    if let cached = parsedConditionsLock.withLock({ parsedConditionsCache[key] }) {
        return .parsed(cached.conditions, cached.construct)
    }
    let conditions: AnyValue
    do { conditions = try JSONDecoder().decode(AnyValue.self, from: Data(text.utf8)) }
    catch { return .failed(error) }
    let found = findUnsupportedCondition(conditions, readers: readers)
    parsedConditionsLock.withLock {
        if parsedConditionsCache.count >= parsedConditionsBound { parsedConditionsCache.removeAll() }
        parsedConditionsCache[key] = (conditions, found)
    }
    return .parsed(conditions, found)
}
