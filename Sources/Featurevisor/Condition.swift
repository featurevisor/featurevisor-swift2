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
    /// An object written for a newer release, kept as it was written: a comparison of a kind, with
    /// a key, an operator or a `valueFrom` source this SDK does not know. Its whole conditions
    /// block does not match, even under `not`, and reports `condition_unsupported`.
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
            // Every key is looked at, so nothing a newer release writes is dropped silently.
            if unsupportedConstruct(in: fields, readers: nil) != nil {
                self = .unsupported(try container.decode(AnyValue.self))
                return
            }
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
            return
        }

        self = .list(try container.decode([Condition].self))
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

public struct ConditionPredicate: Codable, Equatable, Sendable {
    public var attribute: String
    public var `operator`: String
    public var value: AnyValue?
    public var regexFlags: String?

    private enum CodingKeys: String, CodingKey {
        case attribute, `operator`, value, regexFlags
    }

    public init(attribute: String, operator op: String, value: AnyValue? = nil, regexFlags: String? = nil) {
        self.attribute = attribute
        self.operator = op
        self.value = value
        self.regexFlags = regexFlags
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
