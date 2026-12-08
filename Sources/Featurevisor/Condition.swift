import Foundation

public indirect enum Condition: Codable, Equatable, Sendable {
    case all
    case null
    case invalid
    case feature(FeatureCondition)
    case variable(VariableCondition)
    case invalidToken(String)
    case predicate(ConditionPredicate)
    case and([Condition])
    case or([Condition])
    case not([Condition])
    case list([Condition])
    /// An object kept as it was written. Written for a newer release, with a comparison of a kind,
    /// a key, an operator or a `valueFrom` source this SDK does not know, its whole conditions
    /// block does not match, even under `not`, and reports `condition_unsupported`. A known shape
    /// written wrongly, such as with a path that is not compiled, fails the evaluation that
    /// reaches it.
    case unsupported(AnyValue)

    private enum CodingKeys: String, CodingKey {
        case and, or, not
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()

        if container.decodeNil() {
            self = .null
            return
        }

        if let token = try? container.decode(String.self) {
            self = token == "*" ? .all : .invalidToken(token)
            return
        }

        if let fields = try? decoder.container(keyedBy: ConditionKey.self) {
            // Every key is looked at, so nothing a newer release writes is dropped silently. A
            // shape this SDK does not know is kept as written, so only its own conditions fail
            // closed. A known one written wrongly, such as an uncompiled path, is kept too, and
            // fails the evaluation that reaches it. Either way the datafile still loads.
            do {
                guard unsupportedConstruct(in: fields, readers: nil) == nil else { throw ConditionUnsupported() }
                self = try Condition(known: fields)
            } catch {
                self = .unsupported(try container.decode(AnyValue.self))
            }
            return
        }

        self = .list(try container.decode([Condition].self))
    }

    /// An object whose keys the unknown check has passed, decoded into its case.
    private init(known fields: KeyedDecodingContainer<ConditionKey>) throws {
        if fields.contains(ConditionKey("and")) {
            self = .and(try fields.decode([Condition].self, forKey: ConditionKey("and")))
        } else if fields.contains(ConditionKey("or")) {
            self = .or(try fields.decode([Condition].self, forKey: ConditionKey("or")))
        } else if fields.contains(ConditionKey("not")) {
            self = .not(try fields.decode([Condition].self, forKey: ConditionKey("not")))
        } else if fields.contains(ConditionKey("attribute")) {
            self = .predicate(try ConditionPredicate(fields: fields))
        } else if fields.contains(ConditionKey("variable")) {
            self = .variable(try VariableCondition(fields: fields))
        } else {
            self = .feature(try FeatureCondition(fields: fields))
        }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .null:
            var container = encoder.singleValueContainer()
            try container.encodeNil()
        case .invalid:
            var container = encoder.singleValueContainer()
            try container.encode(["or": [Condition]()])
        case .feature(let value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case .variable(let value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case .all:
            var container = encoder.singleValueContainer()
            try container.encode("*")
        case .invalidToken(let token):
            var container = encoder.singleValueContainer()
            try container.encode(token)
        case .predicate(let predicate):
            var container = encoder.singleValueContainer()
            try container.encode(predicate)
        case .list(let items):
            var container = encoder.singleValueContainer()
            try container.encode(items)
        case .and(let items):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(items, forKey: .and)
        case .or(let items):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(items, forKey: .or)
        case .not(let items):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(items, forKey: .not)
        case .unsupported(let raw):
            var container = encoder.singleValueContainer()
            try container.encode(raw)
        }
    }
}

private struct ConditionUnsupported: Error {}

/// Where one side of a comparison is read: what a comparison's `valueFrom` names instead of a
/// literal `value`, such as `{ "attribute": "billingCountry" }` or
/// `{ "feature": "freeShipping", "variable": "threshold" }`.
public enum ConditionSource: Codable, Equatable, Sendable {
    /// An attribute of the context, with dots into objects.
    case attribute(String)
    /// A global variable, or a feature's variable when `feature` is given, read through its
    /// getter, with its compiled path.
    case variable(feature: FeatureKey? = nil, variable: VariableKey, path: [VariableConditionPathPart]? = nil)
    /// What a package's reader, such as `input`, answers for a path. Only a package's own
    /// conditions read it.
    case reader(String, path: String)

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: ConditionKey.self)
        let path = try fields.decodeIfPresent([VariableConditionPathPart].self, forKey: ConditionKey("path"))
        if let feature = try fields.decodeIfPresent(String.self, forKey: ConditionKey("feature")) {
            self = .variable(feature: feature, variable: try fields.decode(String.self, forKey: ConditionKey("variable")), path: path)
        } else if let attribute = try fields.decodeIfPresent(String.self, forKey: ConditionKey("attribute")) {
            self = .attribute(attribute)
        } else if let variable = try fields.decodeIfPresent(String.self, forKey: ConditionKey("variable")) {
            self = .variable(variable: variable, path: path)
        } else if fields.allKeys.count == 1, let key = fields.allKeys.first,
                  let readerPath = try? fields.decode(String.self, forKey: key) {
            self = .reader(key.stringValue, path: readerPath)
        } else {
            throw DecodingError.dataCorrupted(DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "Invalid valueFrom"
            ))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: ConditionKey.self)
        switch self {
        case .attribute(let attribute):
            try fields.encode(attribute, forKey: ConditionKey("attribute"))
        case .variable(let feature, let variable, let path):
            try fields.encodeIfPresent(feature, forKey: ConditionKey("feature"))
            try fields.encode(variable, forKey: ConditionKey("variable"))
            try fields.encodeIfPresent(path, forKey: ConditionKey("path"))
        case .reader(let name, let path):
            try fields.encode(path, forKey: ConditionKey(name))
        }
    }
}

public struct ConditionPredicate: Codable, Equatable, Sendable {
    public var attribute: String
    public var `operator`: String
    public var value: AnyValue?
    public var regexFlags: String?
    /// Where the other side is read instead of `value`, such as another attribute or a variable.
    public var valueFrom: ConditionSource?

    private enum CodingKeys: String, CodingKey {
        case attribute, `operator`, value, regexFlags, valueFrom
    }

    public init(
        attribute: String,
        operator op: String,
        value: AnyValue? = nil,
        regexFlags: String? = nil,
        valueFrom: ConditionSource? = nil
    ) {
        self.attribute = attribute
        self.operator = op
        self.value = value
        self.regexFlags = regexFlags
        self.valueFrom = valueFrom
    }


    public init(from decoder: Decoder) throws {
        try self.init(fields: decoder.container(keyedBy: ConditionKey.self))
    }

    /// From the container a condition was checked in, so each object is opened once.
    init(fields: KeyedDecodingContainer<ConditionKey>) throws {
        attribute = try fields.decode(String.self, forKey: ConditionKey("attribute"))
        `operator` = try fields.decode(String.self, forKey: ConditionKey("operator"))
        value = try decodedValue(fields)
        regexFlags = try fields.decodeIfPresent(String.self, forKey: ConditionKey("regexFlags"))
        valueFrom = try fields.decodeIfPresent(ConditionSource.self, forKey: ConditionKey("valueFrom"))
    }
}

/// A comparison's `value`, null when it is written as null and nil when it is absent.
func decodedValue(_ fields: KeyedDecodingContainer<ConditionKey>) throws -> AnyValue? {
    let key = ConditionKey("value")
    guard fields.contains(key) else { return nil }
    return try fields.decodeIfPresent(AnyValue.self, forKey: key) ?? .null
}

extension FeatureCondition {
    /// From the container a condition was checked in, so each object is opened once.
    init(fields: KeyedDecodingContainer<ConditionKey>) throws {
        self.init(
            feature: try fields.decode(String.self, forKey: ConditionKey("feature")),
            enabled: try fields.decodeIfPresent(Bool.self, forKey: ConditionKey("enabled")),
            variation: try fields.decodeIfPresent(String.self, forKey: ConditionKey("variation"))
        )
    }
}
