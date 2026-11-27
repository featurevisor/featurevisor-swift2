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
    private var listeners: [UUID: FeaturevisorUnsubscribe] = [:]

    /// Schemas for the instance `createFeaturevisor` returns. Pass a child's context to validate instead of a child.
    public init(_ f: Featurevisor, options: SchemasOptions = SchemasOptions()) {
        self.store = Store(f)
        self.options = options
    }

    /// A schema's handle, the same one for the same key.
    public subscript(key: String) -> SchemaHandle {
        lock.locked {
            if let handle = handles[key] { return handle }
            let handle = SchemaHandle(store: store, instanceOptions: options, schemas: self, key: key, options: nil)
            handles[key] = handle
            return handle
        }
    }

    /// A schema's handle with a form's messages, refinements and option sources.
    public func handle(_ key: String, options handleOptions: HandleOptions? = nil) -> SchemaHandle {
        guard let handleOptions else { return self[key] }
        return SchemaHandle(store: store, instanceOptions: options, schemas: self, key: key, options: handleOptions)
    }

    public func validate(_ key: String, _ value: AnyValue, context: Context? = nil) -> ValidationResult {
        self[key].validate(value, context: context)
    }

    public func validate<T: Encodable>(_ key: String, _ value: T, context: Context? = nil) -> ValidationResult {
        self[key].validate(value, context: context)
    }

    public func isValid(_ key: String, _ value: AnyValue, context: Context? = nil) -> Bool {
        self[key].isValid(value, context: context)
    }

    public func isValid<T: Encodable>(_ key: String, _ value: T, context: Context? = nil) -> Bool {
        self[key].isValid(value, context: context)
    }

    /// The value, or a `SchemaValidationError` with the issues found.
    @discardableResult
    public func parse<T: Encodable>(_ key: String, _ value: T, context: Context? = nil) throws -> T {
        try self[key].parse(value, context: context)
    }

    /// The keys of the schemas the datafile carries.
    public var keys: [String] { store.keys() }

    /// Whether the datafile carries a schema.
    public func has(_ key: String) -> Bool { store.entry(key) != nil }

    /// Calls back on every datafile the Featurevisor instance accepts, until closed.
    func listen(_ callback: @escaping @Sendable () -> Void) -> FeaturevisorUnsubscribe {
        let id = UUID()
        let stop = store.f.on(.datafileSet) { _ in callback() }
        lock.locked { listeners[id] = stop }
        return { [weak self] in
            let stop = self?.lock.locked { self?.listeners.removeValue(forKey: id) } ?? nil
            stop?()
        }
    }

    /// Stops every subscription and removes the module from the Featurevisor instance.
    public func close() {
        let stops = lock.locked { () -> [FeaturevisorUnsubscribe] in
            defer { listeners.removeAll() }
            return Array(listeners.values)
        }
        for stop in stops { stop() }
        store.close()
    }
}
