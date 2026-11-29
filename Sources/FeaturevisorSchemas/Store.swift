import Featurevisor
import Foundation

/// What a `Schemas` instance reads through its Featurevisor instance: the
/// module API, and schemas compiled by the entry the datafile holds, so a
/// datafile that changes one compiles it again and references resolve at call time.
final class Store: Resolver, @unchecked Sendable {
    static let section = "schemas"
    private static let name = "@featurevisor/schemas"

    let f: Featurevisor
    let api: FeaturevisorModuleApi
    private let removeModule: FeaturevisorUnsubscribe?
    private let lock = NSLock()
    private var compiled: [String: (entry: AnyValue, validate: Validator)] = [:]
    private var reported = Set<String>()

    /// Featurevisor instances whose schemas module holds the package's name, which only one module on an instance can.
    nonisolated(unsafe) private static var named: [ObjectIdentifier: Int] = [:]
    private static let namedLock = NSLock()
    private let holdsName: Bool

    init(_ f: Featurevisor) {
        self.f = f
        let captured = Captured()
        let identifier = ObjectIdentifier(f)
        let takesName = Store.namedLock.locked { () -> Bool in
            if Store.named[identifier] != nil { return false }
            Store.named[identifier] = 1
            return true
        }
        // A module without evaluation hooks costs evaluations nothing.
        var remove = f.addModule(FeaturevisorModule(name: takesName ? Store.name : nil, setup: { captured.api = $0 }))
        var holds = takesName
        if remove == nil && takesName {
            // A module of the same name was added by hand.
            Store.namedLock.locked { _ = Store.named.removeValue(forKey: identifier) }
            holds = false
            remove = f.addModule(FeaturevisorModule(setup: { captured.api = $0 }))
        }
        self.holdsName = holds
        self.removeModule = remove
        self.api = captured.api ?? FeaturevisorModuleApi(getRevision: { "unknown" }, onDiagnostic: { _, _ in {} }, reportDiagnostic: { _ in })
    }

    private final class Captured: @unchecked Sendable {
        var api: FeaturevisorModuleApi?
    }

    func close() {
        removeModule?()
        if holdsName {
            let identifier = ObjectIdentifier(f)
            Store.namedLock.locked { _ = Store.named.removeValue(forKey: identifier) }
        }
    }

    /// The entry as the datafile holds it, or nil.
    func entry(_ key: String) -> Node? {
        JSON.object(api.getEntry(Store.section, key))
    }

    func keys() -> [String] {
        api.getEntryKeys(Store.section).sorted()
    }

    /// What changes when the schema does, through the schemas it references too, since its hash covers them.
    func version(_ key: String) -> AnyValue? {
        guard let node = entry(key) else { return nil }
        return node["hash"] ?? .object(node)
    }

    func node(_ key: String) -> Node? {
        entry(key)
    }

    /// The schema's node and validator, compiled once per entry. Compiling reads only the nodes
    /// of the schemas it references, so a schema that references itself compiles.
    func resolve(_ key: String) -> (node: Node, validate: Validator)? {
        guard let node = entry(key) else { return nil }
        let entry = AnyValue.object(node)
        if let cached = lock.locked({ compiled[key] }), Store.sameEntry(cached.entry, entry) {
            return (node, cached.validate)
        }
        let validate = Engine.compileNode(entry, self)
        lock.locked { compiled[key] = (entry, validate) }
        return (node, validate)
    }

    /// Whether a datafile still holds the entry a schema compiled from: by its hash, which Core writes, or else by value.
    private static func sameEntry(_ first: AnyValue, _ second: AnyValue) -> Bool {
        if case .string(let hash)? = JSON.object(first)?["hash"], case .string(let other)? = JSON.object(second)?["hash"] {
            return hash == other
        }
        return first == second
    }

    /// Runs the body in the schema's package evaluation, so modules see it as they see a
    /// getter, and its conditions read the context they leave. Conditions read through
    /// the SDK, so a segment means in a schema what it means in a flag.
    func evaluate<T>(_ key: String, context: Context?, _ body: (_ context: Context, _ match: @escaping Matcher) -> T) -> T {
        api.evaluate(PackageEvaluationRequest(type: "schema", key: key, context: context ?? [:])) { scope in
            body(scope.context) { conditions, input in scope.matchConditions(conditions, readers: ["input": input]) }
        }
    }

    func unsupportedPattern(_ pattern: String) {
        guard lock.locked({ reported.insert("pattern " + pattern).inserted }) else { return }
        api.reportDiagnostic(FeaturevisorModuleReportedDiagnostic(
            level: .error,
            code: "schema_pattern_unsupported",
            message: "Pattern \(JSON.quote(pattern)) does not compile in Swift, so it fails every value.",
            details: ["pattern": .string(pattern)]
        ))
    }

    func mutationFailed(_ schema: String, _ error: Error) {
        guard lock.locked({ reported.insert("mutation " + schema).inserted }) else { return }
        api.reportDiagnostic(FeaturevisorModuleReportedDiagnostic(
            level: .error,
            code: "schema_mutation_error",
            message: "A mutation of schema \(JSON.quote(schema)) cannot be applied, so the rules it changes fail every value.",
            details: ["schemaKey": .string(schema), "error": .string(String(describing: error))]
        ))
    }

    func referenceTooDeep(_ schema: String) {
        guard lock.locked({ reported.insert("depth " + schema).inserted }) else { return }
        api.reportDiagnostic(FeaturevisorModuleReportedDiagnostic(
            level: .error,
            code: "schema_reference_depth",
            message: "Schema \(JSON.quote(schema)) follows references more than \(Engine.maxReferenceDepth) deep, so it fails the value. A schema that references itself must read deeper into the value each time.",
            details: ["schemaKey": .string(schema)]
        ))
    }

    /// Reports `schema_not_found` once per key.
    func reportMissing(_ key: String) {
        guard lock.locked({ reported.insert("missing " + key).inserted }) else { return }
        api.reportDiagnostic(FeaturevisorModuleReportedDiagnostic(
            level: .warn,
            code: "schema_not_found",
            message: "Schema \"\(key)\" is not in the datafile. Check that a target delivers it.",
            details: ["schemaKey": .string(key)]
        ))
    }

    /// A field inside a schema: its node, and the message path and messages around it.
    struct Location {
        var node: AnyValue
        var mpath: [String]
        /// Schema messages of the nodes on the way, not the field's own, which validating it adds.
        var scopes: [Messages.Scope]
        /// The field's value in a view's values.
        var value: AnyValue?
        /// Whether the object the field sits in requires it, after that object's mutations in a view.
        var required: Bool
    }

    /// The node of an array's items when it has no `items`, which holds strings only. One value, as in JavaScript.
    private static let stringItems = AnyValue.object(["type": .string("string")])

    /// How a view walks: its values, from which step they apply, and what applies a node's matching mutations.
    struct Walk {
        var value: AnyValue?
        var from: Int
        var adjust: (AnyValue?, AnyValue?) -> AnyValue?
    }

    /// Follows a path from a node, through references, `properties`, array items
    /// and the values an open object allows. It stops at `oneOf`, and gives nil
    /// for a path the schema does not describe. In a view, each node on the way,
    /// and each schema it references, has its matching mutations applied for the
    /// value there.
    static func locate(_ resolve: Resolver, _ root: AnyValue, _ steps: [Paths.Step], mpath start: [String] = [],
                       scopes startScopes: [Messages.Scope] = [], walk: Walk? = nil) -> Location? {
        var node: AnyValue = root
        var value = walk?.value
        var required = false
        var mpath = start
        var scopes = startScopes

        for (index, step) in steps.enumerated() {
            let adjust = walk.flatMap { index >= $0.from ? $0.adjust : nil }
            // The node's messages, then those of each schema it references, at the same depth.
            var seen = Set<String>()
            var resolved: AnyValue? = adjust.map { $0(node, value) } ?? node
            var current: Node
            while true {
                guard let map = JSON.object(resolved) else { return nil }
                current = map
                if let messages = JSON.object(map["messages"]) { scopes.append(Messages.Scope(messages: messages, base: mpath.count)) }
                guard let key = JSON.string(map["schema"]) else { break }
                guard seen.insert(key).inserted else { return nil }
                let target: AnyValue? = resolve.node(key).map { .object($0) }
                resolved = adjust.map { $0(target, value) } ?? target
            }
            if JSON.array(current["oneOf"]) != nil { return nil }
            let inView = walk.map { index >= $0.from } ?? false

            switch step {
            case .key(let key):
                required = false
                if let property = JSON.object(current["properties"])?[key] {
                    node = property
                    mpath.append(key)
                    required = (JSON.array(current["required"]) ?? []).contains(.string(key))
                } else if let additional = current["additionalProperties"], JSON.object(additional) != nil {
                    node = additional
                    mpath.append("*")
                } else {
                    return nil
                }
                if inView { value = JSON.object(value)?[key] }
            case .values:
                required = false
                guard let additional = current["additionalProperties"], JSON.object(additional) != nil else { return nil }
                node = additional
                mpath.append("*")
                // `*` names no one value.
                if inView { value = nil }
            case .index(let at):
                required = false
                guard JSON.string(current["type"]) == "array" else { return nil }
                node = current["items"] ?? stringItems
                mpath.append("[]")
                if inView { value = JSON.array(value).flatMap { at < $0.count ? $0[at] : nil } }
            case .items:
                required = false
                guard JSON.string(current["type"]) == "array" else { return nil }
                node = current["items"] ?? stringItems
                mpath.append("[]")
                if inView { value = nil }
            }
        }
        return Location(node: node, mpath: mpath, scopes: scopes, value: value, required: required)
    }
}

extension NSLock {
    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
