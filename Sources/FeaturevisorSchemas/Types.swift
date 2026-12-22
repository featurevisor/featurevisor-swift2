import Featurevisor
import Foundation

/// One step of an issue's path: an object key, or an array index.
public enum PathKey: Hashable, Sendable, CustomStringConvertible, Encodable {
    case key(String)
    case index(Int)

    public var description: String {
        switch self {
        case .key(let key): return key
        case .index(let index): return String(index)
        }
    }

    /// A key as text and an index as a number, as an issue's `path` is in JSON.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .key(let key): try container.encode(key)
        case .index(let index): try container.encode(index)
        }
    }

    /// The step as a value of a schema's rules or an issue's path: text for a key, a number for an index.
    var value: AnyValue {
        switch self {
        case .key(let key): return .string(key)
        case .index(let index): return .int(index)
        }
    }
}

/// What went wrong, such as `.required`, `.minLength` or `.refine`.
public struct IssueCode: RawRepresentable, Hashable, Sendable, ExpressibleByStringLiteral, CustomStringConvertible, Codable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }
    public var description: String { rawValue }

    public static let type: IssueCode = "type"
    public static let const: IssueCode = "const"
    public static let `enum`: IssueCode = "enum"
    public static let minimum: IssueCode = "minimum"
    public static let maximum: IssueCode = "maximum"
    public static let minLength: IssueCode = "minLength"
    public static let maxLength: IssueCode = "maxLength"
    public static let pattern: IssueCode = "pattern"
    public static let format: IssueCode = "format"
    public static let minItems: IssueCode = "minItems"
    public static let maxItems: IssueCode = "maxItems"
    public static let uniqueItems: IssueCode = "uniqueItems"
    public static let required: IssueCode = "required"
    public static let additionalProperties: IssueCode = "additionalProperties"
    public static let oneOf: IssueCode = "oneOf"
    public static let refine: IssueCode = "refine"
    public static let refineError: IssueCode = "refineError"
    public static let schemaNotFound: IssueCode = "schemaNotFound"
    public static let exclusiveMinimum: IssueCode = "exclusiveMinimum"
    public static let exclusiveMaximum: IssueCode = "exclusiveMaximum"
    public static let multipleOf: IssueCode = "multipleOf"

    /// Every code, in the order JavaScript lists them.
    public static let all: [IssueCode] = [
        .type, .const, .enum, .minimum, .maximum, .exclusiveMinimum, .exclusiveMaximum, .multipleOf, .minLength, .maxLength,
        .pattern, .format, .minItems, .maxItems, .uniqueItems, .required, .additionalProperties, .oneOf, .refine, .refineError,
        .schemaNotFound,
    ]
}

/// One problem with a value, with what an application needs to word it.
public struct SchemaIssue: Equatable, Sendable, CustomStringConvertible, Encodable {
    /// The message, from the form's, the schema's or the application's messages, or the default.
    public let message: String
    /// Where the issue is in the value. Empty for the value itself.
    public let path: [PathKey]
    public let code: IssueCode
    /// What a message can name, such as `minLength` and `length`, and the field's `title`.
    public let params: [String: AnyValue]
    /// The key of the schema validated, such as `signUp`.
    public let schema: String
    /// The key of the mutation that set or changed the rule, or nil when none did.
    public let mutation: String?

    /// The path as a field name with dots, such as `items.0.name`.
    public var field: String { Paths.format(path) }

    public var description: String { (path.isEmpty ? "" : "\(field): ") + "\(message) (\(code))" }

    /// An issue of your own, such as a server's finding with a code of its own, which `orderIssues` places as it places the package's.
    public init(message: String, path: [PathKey], code: IssueCode, params: [String: AnyValue] = [:], schema: String = "", mutation: String? = nil) {
        self.message = message
        self.path = path
        self.code = code
        self.params = params
        self.schema = schema
        self.mutation = mutation
    }

    /// An issue of your own from where it is, what it is and what it says, with no params and no schema, as
    /// every SDK builds one: `SchemaIssue(path: [.key("email")], code: "taken", message: "That email is registered")`.
    public init(path: [PathKey], code: IssueCode, message: String) {
        self.init(message: message, path: path, code: code)
    }

    private enum CodingKeys: String, CodingKey { case message, path, code, params, schema, mutation }

    /// As JSON in the JavaScript package's shape: `message`, `path`, `code`, `params` and `schema`, with `mutation` when one set the rule.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(message, forKey: .message)
        try container.encode(path, forKey: .path)
        try container.encode(code, forKey: .code)
        try container.encode(params, forKey: .params)
        try container.encode(schema, forKey: .schema)
        try container.encodeIfPresent(mutation, forKey: .mutation)
    }

    func with(message: String? = nil, mutation: String? = nil) -> SchemaIssue {
        SchemaIssue(message: message ?? self.message, path: path, code: code, params: params, schema: schema,
                    mutation: mutation ?? self.mutation)
    }
}

/// What validating a value found: the value to send or store when it passes, or its issues.
public struct SchemaResult: Sendable, Encodable {
    /// The value as the rules read it: without fields that are excluded or blank, and with text trimmed
    /// where the schema says, so nothing in it went unchecked. A value they read as it is comes back as
    /// it was given, and the one given never changes. Never coerces, fills in defaults or drops a key
    /// the schema allows. When the value has issues, it is the one given. Nothing for a field that is not there.
    public let value: AnyValue?
    /// The issues found, empty when the value passes.
    public let issues: [SchemaIssue]

    public var isValid: Bool { issues.isEmpty }

    /// The issues by field, for showing them next to inputs or in an error response.
    public var flattened: FlattenedIssues { FlattenedIssues(issues) }

    private enum CodingKeys: String, CodingKey { case value, issues }

    /// As JSON in Standard Schema's shape, as every SDK writes it: `{"value": ...}` when it passes and
    /// `{"issues": [...]}` when it does not, and nothing else.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if issues.isEmpty { try container.encodeIfPresent(value, forKey: .value) } else { try container.encode(issues, forKey: .issues) }
    }
}

/// What a form has yet to fill: every field required now, by dots with each row's index, such as
/// `guests.1.email`, and those of them without a value.
public struct SchemaProgress: Equatable, Sendable, Encodable {
    public let required: [String]
    public let missing: [String]

    public init(required: [String], missing: [String]) {
        self.required = required
        self.missing = missing
    }
}

/// Issues' messages grouped by field, in the shape of Zod's `flattenError`.
public struct FlattenedIssues: Equatable, Sendable, Encodable {
    /// Messages about the value as a whole.
    public let formErrors: [String]
    /// Messages by field name with dots, such as `displayName` or `items.0.name`.
    public let fieldErrors: [String: [String]]

    init(_ issues: [SchemaIssue]) {
        var form: [String] = []
        var fields: [String: [String]] = [:]
        for issue in issues {
            if issue.path.isEmpty { form.append(issue.message) }
            else { fields[issue.field, default: []].append(issue.message) }
        }
        formErrors = form
        fieldErrors = fields
    }
}

/// Thrown by `parse` when a value fails, with the issues found.
public struct SchemaError: Error, Sendable, CustomStringConvertible {
    /// The key of the schema validated, such as `signUp`.
    public let schema: String
    public let issues: [SchemaIssue]

    public var flattened: FlattenedIssues { FlattenedIssues(issues) }

    public var description: String {
        let count = issues.count == 1 ? "1 issue" : "\(issues.count) issues"
        return "\(schema): \(count). \(issues.first?.message ?? "")".trimmingCharacters(in: .whitespaces)
    }
}

/// What a message function and a translate get besides the issue: the context validation uses.
public final class MessageInfo: @unchecked Sendable {
    /// A few locks shared by every info, since one is made per validation and an object's own lock costs more than it guards.
    private static let locks = (0..<16).map { _ in NSLock() }
    private let make: @Sendable () -> Context
    private var merged: Context?

    init(_ make: @escaping @Sendable () -> Context) {
        self.make = make
    }

    /// The instance's context, with any given to the validation merged over it, merged only when read.
    public var context: Context {
        let lock = Self.locks[(ObjectIdentifier(self).hashValue >> 4) & 15]
        lock.lock()
        defer { lock.unlock() }
        if let merged { return merged }
        let context = make()
        merged = context
        return context
    }
}

/// A message: a template such as `"Use at least {minLength} characters"`, or one worded in code.
public enum Message: Sendable, ExpressibleByStringLiteral {
    case template(String)
    /// A function that answers no text passes to the next message.
    case custom(@Sendable (_ params: [String: AnyValue], _ info: MessageInfo) -> String?)

    public init(stringLiteral value: String) { self = .template(value) }
}

/// Options for every schema of a `Schemas` instance.
public struct SchemasOptions: Sendable {
    /// A message per issue code, used where neither a form nor a schema words the issue.
    public var messages: [IssueCode: Message]
    /// The last step for every issue, such as translating its message. Returning nil keeps it.
    public var translate: (@Sendable (_ issue: SchemaIssue, _ info: MessageInfo) -> String?)?

    public init(
        messages: [IssueCode: Message] = [:],
        translate: (@Sendable (_ issue: SchemaIssue, _ info: MessageInfo) -> String?)? = nil
    ) {
        self.messages = messages
        self.translate = translate
    }
}

/// What a check in code gets besides the value at its path.
public struct CheckInfo: Sendable {
    /// The whole value being validated. For a search or a lookup outside
    /// validation, the values `withInput` gave, or nil without them.
    public let input: AnyValue?
    /// The context validation uses: the instance's, with any given to the call merged over it.
    public let context: Context

    /// The value at a path in the input, such as `password` or `items.0.name`, or nil.
    public func read(_ path: String) -> AnyValue? {
        var current = input
        for step in Paths.parse(path) {
            switch (step, current) {
            case (.key(let key), .object(let object)?): current = object[key]
            case (.index(let index), .array(let array)?) where index < array.count: current = array[index]
            default: return nil
            }
        }
        return current
    }
}

/// What a check in code answers: `.pass`, or `.fail(params:)`, whose params join the issue's and fill its
/// message, such as the slug that is taken. A boolean literal is `true` for a pass and `false` for a failure.
public enum CheckAnswer: Sendable, ExpressibleByBooleanLiteral {
    case pass
    case fail(params: [String: AnyValue] = [:])

    public init(booleanLiteral value: Bool) { self = value ? .pass : .fail() }
}

/// A check in code that rules cannot express, such as whether a username is taken.
///
/// It gets the value at its path and passes with `true`. It runs after the
/// rules, and only where they found no issue at or inside its path, nor in a
/// field it reads.
///
/// ```swift
/// Refinement("passwordsMatch", path: "confirm", reads: ["password"], message: "Passwords must match") { value, info in
///     value == info.read("password")
/// }
/// ```
public struct Refinement: Sendable {
    enum Check: Sendable {
        case sync(@Sendable (AnyValue, CheckInfo) throws -> CheckAnswer)
        case async(@Sendable (AnyValue, CheckInfo) async throws -> CheckAnswer)
    }

    public let key: String
    /// Its path, such as `confirm`, `items[].name` or `labels.*`. Empty for the whole value.
    public let path: String
    /// The fields besides its own it reads, so their issues hold it back.
    public let reads: [String]
    /// Its message, a template that schema messages for its key can replace.
    public let message: String?
    let check: Check

    /// A check that answers at once. One that throws reports `refineError`.
    public init(
        _ key: String,
        path: String = "",
        reads: [String] = [],
        message: String? = nil,
        check: @escaping @Sendable (_ value: AnyValue, _ info: CheckInfo) throws -> Bool
    ) {
        self.key = key
        self.path = path
        self.reads = reads
        self.message = message
        self.check = .sync { value, info in try check(value, info) ? .pass : .fail() }
    }

    /// A check that answers at once with a `CheckAnswer`, so a failure can give params for its message.
    public static func answering(
        _ key: String,
        path: String = "",
        reads: [String] = [],
        message: String? = nil,
        _ answer: @escaping @Sendable (_ value: AnyValue, _ info: CheckInfo) throws -> CheckAnswer
    ) -> Refinement {
        Refinement(key, path: path, reads: reads, message: message, made: .sync(answer))
    }

    /// A check that answers later with a `CheckAnswer`, so a failure can give params for its message.
    public static func answeringLater(
        _ key: String,
        path: String = "",
        reads: [String] = [],
        message: String? = nil,
        _ answer: @escaping @Sendable (_ value: AnyValue, _ info: CheckInfo) async throws -> CheckAnswer
    ) -> Refinement {
        Refinement(key, path: path, reads: reads, message: message, made: .async(answer))
    }

    private init(_ key: String, path: String, reads: [String], message: String?, made: Check) {
        self.key = key
        self.path = path
        self.reads = reads
        self.message = message
        self.check = made
    }

    /// A check that answers later, such as one asking a server. Only the asynchronous `validate` waits for it.
    public init(
        _ key: String,
        path: String = "",
        reads: [String] = [],
        message: String? = nil,
        asyncCheck: @escaping @Sendable (_ value: AnyValue, _ info: CheckInfo) async throws -> Bool
    ) {
        self.key = key
        self.path = path
        self.reads = reads
        self.message = message
        self.check = .async { value, info in try await asyncCheck(value, info) ? .pass : .fail() }
    }
}

/// Choices for a field that come from the application, such as cities from a service.
///
/// `search` suggests them as a person types, and `lookup` checks a value when
/// validating, which fails with `enum` when it finds nothing.
public struct OptionSource: Sendable {
    enum Lookup: Sendable {
        case sync(@Sendable (AnyValue, CheckInfo) throws -> AnyValue?)
        case async(@Sendable (AnyValue, CheckInfo) async throws -> AnyValue?)
    }

    public let key: String
    /// The field it serves, such as `city`, or `tags[]` for a list's items.
    public let path: String
    /// The fields besides its own it reads, such as a country for cities.
    public let reads: [String]
    /// The message when a lookup finds nothing.
    public let message: String?
    let search: (@Sendable (String, CheckInfo) async throws -> [AnyValue])?
    let lookup: Lookup?

    /// A source whose `lookup` answers at once with the choice for a value: nil,
    /// `.null` or `false` for none, and an object for what it says about the
    /// choice, such as its `title`. `search` returns values, or objects with a `value`.
    public init(
        _ key: String,
        path: String,
        reads: [String] = [],
        message: String? = nil,
        search: (@Sendable (_ query: String, _ info: CheckInfo) async throws -> [AnyValue])? = nil,
        lookup: (@Sendable (_ value: AnyValue, _ info: CheckInfo) throws -> AnyValue?)? = nil
    ) {
        self.key = key
        self.path = path
        self.reads = reads
        self.message = message
        self.search = search
        self.lookup = lookup.map { .sync($0) }
    }

    /// A source whose lookup answers later, such as one asking a server.
    public init(
        _ key: String,
        path: String,
        reads: [String] = [],
        message: String? = nil,
        search: (@Sendable (_ query: String, _ info: CheckInfo) async throws -> [AnyValue])? = nil,
        asyncLookup: @escaping @Sendable (_ value: AnyValue, _ info: CheckInfo) async throws -> AnyValue?
    ) {
        self.key = key
        self.path = path
        self.reads = reads
        self.message = message
        self.search = search
        self.lookup = .async(asyncLookup)
    }
}

/// A form's messages written as a schema's `messages` are: a key holding a message is an issue code, and a
/// key holding a map is a field, so `["address": ["city": ["minLength": "Too short"]]]` words the same field
/// as `"address.city"` written out. An item is `[]` at any index, and an open object's values are `*`.
public indirect enum FormMessage: Sendable, ExpressibleByStringLiteral, ExpressibleByDictionaryLiteral {
    case message(Message)
    case fields([String: FormMessage])

    public init(stringLiteral value: String) { self = .message(.template(value)) }

    public init(dictionaryLiteral elements: (String, FormMessage)...) {
        self = .fields(Dictionary(elements, uniquingKeysWith: { _, new in new }))
    }
}

/// What a form brings to a schema's handle: its own messages by field, refinements, and option sources.
public struct HandleOptions: Sendable {
    /// Messages by field path, then issue code, such as `["password": ["minLength": "Use 8 characters or more"]]`.
    /// An empty path is the value itself, `items[].name` every item's name, and `labels.*` every value of an open object.
    public var messages: [String: [IssueCode: Message]]
    /// The same messages written as a schema's `messages` are, nested by field, which `messages` takes written out.
    /// Both can be given, and the nested ones win where they word the same thing.
    public var nestedMessages: [String: FormMessage]
    public var refine: [Refinement]
    public var optionSources: [OptionSource]

    public init(
        messages: [String: [IssueCode: Message]] = [:],
        nestedMessages: [String: FormMessage] = [:],
        refine: [Refinement] = [],
        optionSources: [OptionSource] = []
    ) {
        self.messages = messages
        self.nestedMessages = nestedMessages
        self.refine = refine
        self.optionSources = optionSources
    }
}

/// The HTML validation attributes a field's rules imply, such as `required` and `maxlength`. Nil when the rules do not set one.
public struct FieldConstraints: Equatable, Sendable, Encodable {
    /// Whether an input left empty fails the rules.
    public var required = false
    public var minLength: Int?
    public var maxLength: Int?
    public var min: Double?
    public var max: Double?
    /// 1 for an integer.
    public var step: Double?
    /// Whether the field is a list, as a multiple select is.
    public var multiple = false
    /// The fewest items a list takes, for a counter such as "1 of 3 at least".
    public var minItems: Int?
    /// The most items a list takes, so an add button can stop there.
    public var maxItems: Int?

    public init() {}

    private enum CodingKeys: String, CodingKey { case required, minLength, maxLength, min, max, step, multiple, minItems, maxItems }

    /// As JSON in the JavaScript package's shape, leaving out what is unset.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if required { try container.encode(true, forKey: .required) }
        try container.encodeIfPresent(minLength, forKey: .minLength)
        try container.encodeIfPresent(maxLength, forKey: .maxLength)
        try container.encodeIfPresent(min, forKey: .min)
        try container.encodeIfPresent(max, forKey: .max)
        try container.encodeIfPresent(step, forKey: .step)
        if multiple { try container.encode(true, forKey: .multiple) }
        try container.encodeIfPresent(minItems, forKey: .minItems)
        try container.encodeIfPresent(maxItems, forKey: .maxItems)
    }
}

/// A choice a field allows, as its value with what the schema says about it, such as its `title`.
public struct SchemaOption: Equatable, Sendable, Encodable {
    public let value: AnyValue
    /// What the schema or the source says about the choice, `value` included.
    public let fields: [String: AnyValue]

    init(value: AnyValue, entry: Node?) {
        var fields = entry ?? [:]
        fields["value"] = value
        self.value = value
        self.fields = fields
    }

    /// Its `title`, or nil without one.
    public var title: String? { JSON.string(fields["title"]) }

    public subscript(field: String) -> AnyValue? { fields[field] }

    /// As JSON the way the JavaScript package's option is: `value` with everything else the schema says about it.
    public func encode(to encoder: Encoder) throws {
        try fields.encode(to: encoder)
    }

    public static func == (lhs: SchemaOption, rhs: SchemaOption) -> Bool {
        JSON.same(.object(lhs.fields), .object(rhs.fields))
    }
}

/// What a field's rules say it renders as, for choosing an input. A struct with static members, as `IssueCode` is,
/// so a value a later release adds is not a breaking change for a `switch`.
public struct RenderAs: RawRepresentable, Hashable, Sendable {
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }

    public static let text = RenderAs(rawValue: "text")
    public static let date = RenderAs(rawValue: "date")
    public static let dateTime = RenderAs(rawValue: "date-time")
    public static let version = RenderAs(rawValue: "version")
    public static let number = RenderAs(rawValue: "number")
    public static let boolean = RenderAs(rawValue: "boolean")
    public static let select = RenderAs(rawValue: "select")
    public static let multiselect = RenderAs(rawValue: "multiselect")
    public static let object = RenderAs(rawValue: "object")
    public static let list = RenderAs(rawValue: "list")

    /// Every kind, in the order JavaScript lists them.
    public static let all: [RenderAs] = [.text, .date, .dateTime, .version, .number, .boolean, .select, .multiselect, .object, .list]
}

/// Groups any list of issues by field, such as the package's with a server's own, in the shape of Zod's `flattenError`.
public func flattenIssues(_ issues: [SchemaIssue]) -> FlattenedIssues { FlattenedIssues(issues) }
