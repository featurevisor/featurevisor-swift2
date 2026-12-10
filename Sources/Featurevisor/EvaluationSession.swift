import Foundation

public struct DependencyOf: Codable, Hashable, Sendable {
    public let type: EvaluationType
    public let featureKey: FeatureKey?
    public let variableKey: VariableKey?
    /// A package's entry asking, such as type `schema` and key `signUp`, when
    /// `type` is `.entry`.
    public let entry: DependencyEntry?

    public init(type: EvaluationType, featureKey: FeatureKey? = nil, variableKey: VariableKey? = nil) {
        self.type = type
        self.featureKey = featureKey
        self.variableKey = variableKey
        self.entry = nil
    }

    /// A package's entry asking, such as `DependencyOf(entry: DependencyEntry(type: "schema", key: "signUp"))`.
    public init(entry: DependencyEntry) {
        self.type = .entry
        self.featureKey = nil
        self.variableKey = nil
        self.entry = entry
    }

    init(_ options: EvaluateOptions) {
        if options.type == .entry {
            self.init(entry: options.entry ?? DependencyEntry(type: "package"))
            return
        }
        self.init(
            type: options.type,
            featureKey: options.globalVariable ? nil : options.featureKey,
            variableKey: options.variableKey
        )
    }
}

/// A package's entry, such as a schema, whose conditions read features and variables.
public struct DependencyEntry: Codable, Hashable, Sendable {
    public let type: String
    public let key: String?

    public init(type: String, key: String? = nil) {
        self.type = type
        self.key = key
    }
}

enum DependencyOperand: Sendable {
    case flag(Bool)
    case variation(VariationValue?)
    /// Nil when the variable has no value, which differs from null.
    case variable(VariableValue?)
}

struct RequirementCycleError: LocalizedError {
    var errorDescription: String? { "Circular evaluation requirement" }
}

struct RequirementEvaluationError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// Retain providers until the root request ends. A bare ObjectIdentifier could
// otherwise be reused after a module replaces a provider.
struct DependencyMemoKey: Hashable {
    let identity: DependencyOf
    let requester: DependencyOf?
    let purpose: String
    let evaluationData: InstanceEvaluationDataProvider
    let modulesManager: ModulesManager

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.purpose == rhs.purpose && lhs.identity == rhs.identity && lhs.requester == rhs.requester
            && lhs.evaluationData === rhs.evaluationData && lhs.modulesManager === rhs.modulesManager
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(purpose)
        hasher.combine(identity)
        hasher.combine(requester)
        hasher.combine(ObjectIdentifier(evaluationData))
        hasher.combine(ObjectIdentifier(modulesManager))
    }
}

private struct MemoInput {
    // Swift value trees make this an owned copy on write snapshot.
    let context: Context
    let stickyFeaturesToken: UUID
    let stickyVariablesToken: UUID
    let sourceGeneration: String?
    let modulesRevision: UInt64

    init(_ dependencies: EvaluateDependencies) {
        context = dependencies.context
        stickyFeaturesToken = dependencies.stickyFeaturesToken
        stickyVariablesToken = dependencies.stickyVariablesToken
        sourceGeneration = dependencies.stickySource?.current()?.generation
        modulesRevision = dependencies.modulesManager.getRevision()
    }

    /// `nodes` counts the context's values compared, for tests that hold the comparison's cost.
    func matches(_ other: Self, nodes: inout Int) -> Bool {
        stickyFeaturesToken == other.stickyFeaturesToken
            && stickyVariablesToken == other.stickyVariablesToken
            && sourceGeneration == other.sourceGeneration
            && modulesRevision == other.modulesRevision
            && sameContext(context, other.context, nodes: &nodes)
    }
}

/// Whether two copies of a dictionary or an array share their storage, so they hold the same
/// values without looking at any. Inside one session every context is a copy on write copy of
/// one storage, so this answers nearly every comparison at once, as JavaScript's identity check
/// does. Both are one word, the reference to their storage, in every Swift release so far. Were
/// that to change, the size check fails and the walk compares them by value, which is right and
/// slower.
@inline(__always)
private func sameStorage<T>(_ lhs: T, _ rhs: T) -> Bool {
    MemoryLayout<T>.size == MemoryLayout<UInt>.size
        && withUnsafeBytes(of: lhs) { $0.load(as: UInt.self) } == withUnsafeBytes(of: rhs) { $0.load(as: UInt.self) }
}

/// Whether two contexts hold the same values, by what they hold, at any depth and size: doubles
/// by their bits, so -0 differs from 0 and a NaN or an infinity equals itself. Were a context
/// left out of the memo, a dependency read twice would be evaluated and observed twice. Shared
/// storage is checked first, for the whole context and for each list and object in it, so the
/// walk visits only what a module changed. It keeps its own list rather than recursing, so a
/// deep context cannot exhaust a stack.
func sameContext(_ lhs: Context, _ rhs: Context, nodes: inout Int) -> Bool {
    guard lhs.count == rhs.count else { return false }
    if sameStorage(lhs, rhs) { return true }
    var pending: [(AnyValue, AnyValue)] = []
    for (key, value) in lhs {
        nodes += 1
        guard let other = rhs[key], sameShallow(value, other, &pending) else { return false }
    }
    while let (left, right) = pending.popLast() {
        switch (left, right) {
        case (.array(let first), .array(let second)):
            for index in first.indices {
                nodes += 1
                if !sameShallow(first[index], second[index], &pending) { return false }
            }
        case (.object(let first), .object(let second)):
            for (key, value) in first {
                nodes += 1
                guard let other = second[key], sameShallow(value, other, &pending) else { return false }
            }
        default:
            return false
        }
    }
    return true
}

/// Compares two values' scalars, and their containers' sizes, leaving what the containers
/// hold to compare later. An integer and a double are never the same, so they never share a memo entry.
private func sameShallow(_ lhs: AnyValue, _ rhs: AnyValue, _ pending: inout [(AnyValue, AnyValue)]) -> Bool {
    switch (lhs, rhs) {
    case (.string(let first), .string(let second)): return first == second
    case (.int(let first), .int(let second)): return first == second
    case (.double(let first), .double(let second)): return first.bitPattern == second.bitPattern
    case (.bool(let first), .bool(let second)): return first == second
    case (.null, .null): return true
    case (.array(let first), .array(let second)):
        guard first.count == second.count else { return false }
        if !first.isEmpty, !sameStorage(first, second) { pending.append((lhs, rhs)) }
        return true
    case (.object(let first), .object(let second)):
        guard first.count == second.count else { return false }
        if !first.isEmpty, !sameStorage(first, second) { pending.append((lhs, rhs)) }
        return true
    default:
        return false
    }
}

final class EvaluationSession: @unchecked Sendable {
    // A request is evaluated synchronously. Dependency storage, including its
    // lock, is needed only once that request actually hands off to a dependency.
    private var root: DependencyOf?
    private var rootCurrent: DependencyOf?
    private var storage: DependencySessionStorage?
    private var completedWork = (snapshots: 0, keys: 0, entries: 0, nodes: 0)

    var hasDependencyStorage: Bool { storage != nil }
    var workCounts: (snapshots: Int, keys: Int, entries: Int, nodes: Int) {
        storage?.workCounts ?? completedWork
    }

    func beginRoot(_ identity: DependencyOf) -> Bool {
        guard root == nil else { return false }
        root = identity
        rootCurrent = identity
        completedWork = (0, 0, 0, 0)
        return true
    }

    func endRoot() {
        if let storage { completedWork = storage.workCounts }
        storage?.endRoot()
        storage = nil
        root = nil
        rootCurrent = nil
    }

    private func dependencyStorage() -> DependencySessionStorage {
        if let storage { return storage }
        let next = DependencySessionStorage()
        if let root {
            _ = next.beginRoot(root)
            if let rootCurrent { next.updateCurrent(rootCurrent) }
        }
        storage = next
        return next
    }

    func current() -> DependencyOf? { storage?.current() ?? rootCurrent }
    func updateCurrent(_ identity: DependencyOf) {
        if let storage { storage.updateCurrent(identity) }
        else if root != nil { rootCurrent = identity }
    }
    func withCurrent<T>(_ identity: DependencyOf, _ body: () throws -> T) rethrows -> T {
        let previous = current()
        updateCurrent(identity)
        defer { if let previous { updateCurrent(previous) } }
        return try body()
    }
    func recordRequirementFailure(_ error: RequirementEvaluationError) {
        dependencyStorage().recordRequirementFailure(error)
    }
    func throwIfFatal() throws { try storage?.throwIfFatal() }
    /// Lets a package evaluation's next condition answer after one that failed, as each call fails alone.
    func clearFatal() { storage?.clearFatal() }
    func segment<T>(_ key: String, evaluate: () throws -> T) throws -> T {
        try dependencyStorage().segment(key, evaluate: evaluate)
    }
    func read(
        _ identity: DependencyOf,
        dependencies: EvaluateDependencies,
        purpose: String = "condition",
        evaluate: (DependencyOf) -> DependencyOperand
    ) throws -> DependencyOperand {
        try dependencyStorage().read(identity, dependencies: dependencies, purpose: purpose, evaluate: evaluate)
    }
}

private final class DependencySessionStorage {
    private struct Frame {
        let identity: DependencyOf
        var current: DependencyOf
    }

    private struct Entry {
        let input: MemoInput
        let value: DependencyOperand
    }

    private let lock = FeaturevisorLock()
    private var frames: [Frame] = []
    private var memo: [DependencyMemoKey: [Entry]] = [:]
    private var inputSnapshot: MemoInput?
    private var activeSegments = Set<String>()
    private var cycleDetected = false
    private var requirementFailure: RequirementEvaluationError?
    // Internal work counts support deterministic regression guards.
    private var snapshotBuilds = 0
    private var keyBuilds = 0
    private var entryStores = 0
    private var comparedNodes = 0
    var workCounts: (snapshots: Int, keys: Int, entries: Int, nodes: Int) {
        lock.withLock { (snapshotBuilds, keyBuilds, entryStores, comparedNodes) }
    }

    func beginRoot(_ identity: DependencyOf) -> Bool {
        lock.withLock {
            guard frames.isEmpty else { return false }
            frames.append(Frame(identity: identity, current: identity))
            snapshotBuilds = 0
            keyBuilds = 0
            entryStores = 0
            comparedNodes = 0
            return true
        }
    }

    func endRoot() {
        lock.withLock {
            activeSegments.removeAll()
            frames.removeAll()
            memo.removeAll()
            inputSnapshot = nil
            cycleDetected = false
            requirementFailure = nil
        }
    }

    func current() -> DependencyOf? { lock.withLock { frames.last?.current } }

    func updateCurrent(_ identity: DependencyOf) {
        lock.withLock {
            guard !frames.isEmpty else { return }
            frames[frames.count - 1].current = identity
        }
    }

    func withCurrent<T>(_ identity: DependencyOf, _ body: () throws -> T) rethrows -> T {
        let previous = current()
        updateCurrent(identity)
        defer { if let previous { updateCurrent(previous) } }
        return try body()
    }

    func recordRequirementFailure(_ error: RequirementEvaluationError) {
        lock.withLock { requirementFailure = error }
    }

    func clearFatal() {
        lock.withLock {
            cycleDetected = false
            requirementFailure = nil
        }
    }

    func throwIfFatal() throws {
        let fatal = lock.withLock { (cycleDetected, requirementFailure) }
        if fatal.0 { throw RequirementCycleError() }
        if let error = fatal.1 { throw error }
    }

    func segment<T>(_ key: String, evaluate: () throws -> T) throws -> T {
        try lock.withLock {
            if activeSegments.contains(key) {
                cycleDetected = true
                throw RequirementCycleError()
            }
            guard activeSegments.count + frames.count - 1 < 256, !StackGuard.exhausted else {
                throw RequirementEvaluationError(message: "Evaluation dependency depth exceeded")
            }
            activeSegments.insert(key)
        }
        defer { _ = lock.withLock { activeSegments.remove(key) } }
        return try evaluate()
    }

    func read(
        _ identity: DependencyOf,
        dependencies: EvaluateDependencies,
        purpose: String = "condition",
        evaluate: (DependencyOf) -> DependencyOperand
    ) throws -> DependencyOperand {
        let parent = current()
        let key = DependencyMemoKey(
            identity: identity, requester: parent, purpose: purpose,
            evaluationData: dependencies.evaluationData,
            modulesManager: dependencies.modulesManager
        )
        let input = MemoInput(dependencies)
        var selectedInput = input
        let cached: DependencyOperand? = try lock.withLock {
            keyBuilds += 1
            if frames.count + activeSegments.count > 256 || StackGuard.exhausted {
                cycleDetected = true
                throw RequirementEvaluationError(message: "Evaluation dependency depth exceeded")
            }
            if frames.contains(where: { $0.identity == identity || $0.current == identity }) {
                cycleDetected = true
                throw RequirementCycleError()
            }
            if let entry = memo[key]?.first(where: { $0.input.matches(input, nodes: &comparedNodes) }) { return entry.value }
            if let snapshot = inputSnapshot, snapshot.matches(input, nodes: &comparedNodes) {
                selectedInput = snapshot
            } else {
                inputSnapshot = input
                snapshotBuilds += 1
            }
            frames.append(Frame(identity: identity, current: identity))
            return nil
        }
        if let cached { return cached }
        defer { lock.withLock { _ = frames.popLast() } }
        let result = evaluate(parent ?? identity)
        try throwIfFatal()
        var nodes = 0
        let unchanged = selectedInput.matches(MemoInput(dependencies), nodes: &nodes)
        lock.withLock {
            comparedNodes += nodes
            if unchanged {
                memo[key, default: []].append(Entry(input: selectedInput, value: result))
                entryStores += 1
            }
        }
        return result
    }
}
