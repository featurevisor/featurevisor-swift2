import Featurevisor
import Foundation

/// Validates data against the schemas a Featurevisor instance's datafile carries.
///
/// It holds no copy of them: every handle reads the current datafile when it is
/// used, so a new datafile takes effect at the next validation.
///
/// ```swift
/// let schemas = Schemas(f)
/// let result = schemas.validate("signUp", request)
/// if !result.isValid { print(result.flattened.fieldErrors) }
/// ```
public final class Schemas: @unchecked Sendable {
    private let store: Store
    private let options: SchemasOptions
    private let lock = NSLock()
    private var handles: [String: SchemaHandle] = [:]

    /// Schemas for the instance `createFeaturevisor` returns. Pass a child's context to validate instead of a child.
    public init(_ f: Featurevisor, options: SchemasOptions = SchemasOptions()) {
        self.store = Store(f)
        self.options = options
    }

    /// A schema's handle, the same one for the same key, or one with a form's
    /// messages, refinements and option sources.
    public func get(_ key: String, options handleOptions: HandleOptions? = nil) -> SchemaHandle {
        if let handleOptions {
            return SchemaHandle(store: store, instanceOptions: options, key: key, options: handleOptions)
        }
        return lock.locked {
            if let handle = handles[key] { return handle }
            let handle = SchemaHandle(store: store, instanceOptions: options, key: key, options: nil)
            // Only for a key the datafile has, so asking for keys it lacks keeps nothing.
            // Bounded, since a request can name any key.
            if store.entry(key) != nil {
                if handles.count >= 1024 { handles.removeAll() }
                handles[key] = handle
            }
            return handle
        }
    }

    /// Validates a value against a schema, as its handle's `validate` does.
    public func validate(_ key: String, _ value: AnyValue, context: Context? = nil) -> SchemaResult {
        get(key).validate(value, context: context)
    }

    /// Validates anything `Encodable` against a schema.
    public func validate<T: Encodable>(_ key: String, _ value: T, context: Context? = nil) -> SchemaResult {
        get(key).validate(value, context: context)
    }

    /// Whether a value passes a schema.
    public func isValid(_ key: String, _ value: AnyValue, context: Context? = nil) -> Bool {
        get(key).isValid(value, context: context)
    }

    /// Whether anything `Encodable` passes a schema.
    public func isValid<T: Encodable>(_ key: String, _ value: T, context: Context? = nil) -> Bool {
        get(key).isValid(value, context: context)
    }

    /// The value as the rules read it, which `validate` answers with, or a `SchemaError` with the
    /// issues found. A request's `Codable` struct comes back as the values the package works with.
    @discardableResult
    public func parse<T: Encodable>(_ key: String, _ value: T, context: Context? = nil) throws -> AnyValue {
        try get(key).parse(value, context: context) ?? .null
    }

    /// Whether a value passes a schema, waiting for every check in code.
    public func isValid(_ key: String, _ value: AnyValue, context: Context? = nil) async throws -> Bool {
        try await get(key).isValid(value, context: context)
    }

    /// Whether anything `Encodable` passes a schema, waiting for every check in code.
    public func isValid<T: Encodable>(_ key: String, _ value: T, context: Context? = nil) async throws -> Bool {
        try await get(key).isValid(value, context: context)
    }

    /// `parse`, waiting for every check in code.
    @discardableResult
    public func parse<T: Encodable>(_ key: String, _ value: T, context: Context? = nil) async throws -> AnyValue {
        try await get(key).parse(value, context: context) ?? .null
    }

    /// `parse` into a type of your own, waiting for every check in code.
    public func parse<Input: Encodable, Output: Decodable>(_ key: String, _ value: Input, as type: Output.Type, context: Context? = nil) async throws -> Output {
        try await get(key).parse(value, as: type, context: context)
    }

    /// What `parse` answers with, decoded into a type of your own, from the value as the rules read it.
    public func parse<Input: Encodable, Output: Decodable>(_ key: String, _ value: Input, as type: Output.Type, context: Context? = nil) throws -> Output {
        try get(key).parse(value, as: type, context: context)
    }

    /// The keys of the schemas the datafile carries.
    public var keys: [String] { store.keys() }

    /// Whether the datafile carries a schema.
    public func has(_ key: String) -> Bool { store.entry(key) != nil }

    /// Stops every subscription, those of its handles included, and removes the module from the Featurevisor instance.
    public func close() {
        store.close()
    }
}
