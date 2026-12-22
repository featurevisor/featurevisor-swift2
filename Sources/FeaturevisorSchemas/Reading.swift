import Featurevisor
import Foundation

/// How a schema whose fields can be excluded, blank or trimmed reads a value, before its rules see it.
/// One belongs to one validation or one view, and a thread at a time.
///
/// A value is read as a schema's rules see it, which is also what a form sends:
///
/// - a field that is `excluded` is not there,
/// - a field whose node says `blank: absent` is not there when it holds `null`, `NaN`, or text that is
///   empty or all white space,
/// - text whose node says `trim: true` has no white space around it,
/// - a field of a variant that the value does not say it is is not there.
///
/// Only a field can be absent, so the value itself and a list's items never are. What nothing
/// changes is the value given, which is never changed: every method answers nil for a value it reads
/// as it is. Under a `oneOf`, a value is read as the one branch that takes its kind says, and is
/// left as given where several take it, until judging it says which one did, for `settled`.
///
/// A node's mutations match the value as it is read, and can change how it is read, so the two are
/// settled together: each round reads the value given under the mutations that matched the round
/// before, until the same ones match. Lint refuses a field whose exclusion depends on itself, which
/// is all that could keep them from settling, and one round per mutation is then enough.
///
/// Values have no identity, so what JavaScript keeps by object this keeps by where the value sits in
/// the one read: a spot, one number for each path that has been walked.
final class Reading {
    private let adjust: Adjust
    private let resolve: Resolver

    private struct Step: Hashable {
        let parent: Int
        let key: PathKey
    }

    private struct Known: Hashable {
        let spot: Int
        let reference: Int
    }

    private var spots: [Step: Int] = [:]
    /// By where a value sits and the schema reference it was read through, so a value that nests through
    /// references is read once for each schema it meets, however many rounds the nodes around it take.
    private var known: [Known: (node: Node, read: AnyValue?)] = [:]
    /// By where a value sits and the `oneOf` that judged it, the branch that took it and how it read it.
    private var taken: [Known: (node: Node, branch: AnyValue, read: AnyValue?)] = [:]
    /// Whether any `oneOf` took a value as a branch read it otherwise than as given.
    private var differs = false
    private var settling = false

    /// Whether excluded fields, and those of variants the value is not, stay, so what is left out is only
    /// what holds no value, as a saved record is judged.
    private let keepExcluded: Bool

    init(_ adjust: Adjust, _ resolve: Resolver, keepExcluded: Bool = false) {
        self.adjust = adjust
        self.resolve = resolve
        self.keepExcluded = keepExcluded
    }

    // MARK: Words

    /// Whether a value says nothing was entered: `null`, `NaN`, or text that is empty or all white space.
    static func isBlank(_ value: AnyValue) -> Bool {
        switch value {
        case .null: return true
        case .string(let text): return JSON.isBlank(text)
        case .double(let double): return double.isNaN
        default: return false
        }
    }

    /// Whether a node is left out of its object, whatever its value is.
    static func isExcluded(_ node: AnyValue?) -> Bool { JSON.object(node)?["excluded"] == .bool(true) }

    /// Whether a node's own keywords change how a value is read.
    private static func readsDifferently(_ node: Node) -> Bool {
        node["excluded"] != nil || node["blank"] == .string("absent") || node["trim"] == .bool(true)
    }

    /// Whether a field holds an object: its own, a schema's it references, or a nullable one's.
    static func holdsObject(_ field: AnyValue?, _ resolve: Resolver) -> Bool {
        guard let node = Engine.resolveNode(field, resolve) else { return false }
        return Derived.isObjectNode(node) || Derived.isObjectNode(Derived.nonNullBranch(node, resolve))
    }

    /// Whether a node has a field that holds an object, which is absent when it is left with no values.
    private static func hasObjectField(_ node: Node, _ resolve: Resolver) -> Bool {
        guard let properties = JSON.object(node["properties"]) else { return false }
        return properties.values.contains { holdsObject($0, resolve) }
    }

    /// Whether a value is read otherwise than as given anywhere under a node, or can be once a
    /// mutation matches, so a schema that never does costs nothing more.
    static func readsInput(_ node: AnyValue?, _ resolve: Resolver) -> Bool {
        func holds(_ value: AnyValue?) -> Bool {
            switch value {
            case .array(let items)?: return items.contains { holds($0) }
            case .object(let object)?: return readsDifferently(object) || object.values.contains { holds($0) }
            default: return false
            }
        }
        return Views.someNode(node, resolve) { each in
            readsDifferently(each) || hasObjectField(each, resolve) || Variants.of(each, resolve) != nil
                || Views.writesOf(each, resolve).contains { holds($0.written.part) }
        }
    }

    private static func same(_ first: Node, _ second: Node) -> Bool {
        JSON.sameStorage(first, second) || JSON.same(.object(first), .object(second))
    }

    // MARK: Spots

    private func spot(_ parent: Int, _ key: PathKey) -> Int {
        let step = Step(parent: parent, key: key)
        if let spot = spots[step] { return spot }
        let spot = spots.count + 1
        spots[step] = spot
        return spot
    }

    /// The spot of a path from where the read starts, which is 0.
    private func spot(of path: [PathKey]) -> Int { path.reduce(0) { spot($0, $1) } }

    private static func isContainer(_ value: AnyValue) -> Bool {
        switch value {
        case .array, .object: return true
        default: return false
        }
    }

    // MARK: Reading

    /// A value as a node's rules read it, or nil when they read it as it is. `path` says where it sits.
    func read(_ node: AnyValue?, _ value: AnyValue, at path: [PathKey] = []) -> AnyValue? {
        read(node, value, spot: spot(of: path), depth: 0, hops: 0)
    }

    /// Reads a value at a node. `depth` counts the references followed, and `hops` the steps taken since
    /// the walk last went into the value, which a schema that is a variant of itself would take without
    /// end, so past the same limit a value is left as it is.
    private func read(_ node: AnyValue?, _ value: AnyValue, spot: Int, depth: Int, hops: Int) -> AnyValue? {
        if value == .null || hops > Engine.maxReferenceDepth { return nil }
        // Text, a number or a boolean under a node with no reference, `oneOf` or mutations reads as given, or trimmed.
        if !Reading.isContainer(value), let rules = JSON.object(node), rules["schema"] == nil, rules["oneOf"] == nil, rules["mutations"] == nil {
            guard case .string(let text) = value, rules["trim"] == .bool(true) else { return nil }
            let trimmed = JSON.trimmed(text)
            return trimmed == text ? nil : .string(trimmed)
        }
        // It was read before it was judged, so the mutations that match it now are those that did.
        if settling { return under(adjust(node, value), value, spot, depth, hops) }
        let rounds = JSON.array(JSON.object(node)?["mutations"])?.count ?? 0
        var matched = rounds > 0 ? adjust.matched(node, value) : nil
        var rules = adjust.rules(node, matched)
        for _ in 0..<rounds {
            guard let found = under(rules, value, spot, depth, hops) else { return nil }
            let next = adjust.matched(node, found)
            if next == matched { return found }
            matched = next
            rules = adjust.rules(node, next)
        }
        return under(rules, value, spot, depth, hops)
    }

    private var onLargeStack = false

    private func follow(_ reference: Node, _ value: AnyValue, _ spot: Int, _ depth: Int, _ hops: Int) -> AnyValue? {
        guard depth == Engine.stackHop, !onLargeStack, !Engine.hasRoom else { return followHere(reference, value, spot, depth, hops) }
        // Deep enough to need a stack of its own, as validating the same value does.
        onLargeStack = true
        defer { onLargeStack = false }
        var found: AnyValue?
        Engine.onLargeStack { found = self.followHere(reference, value, spot, depth, hops) }
        return found
    }

    private func followHere(_ reference: Node, _ value: AnyValue, _ spot: Int, _ depth: Int, _ hops: Int) -> AnyValue? {
        // Validating fails closed at the same depth, so nothing past it needs reading.
        guard let target = Engine.referenceOf(reference, resolve), depth < Engine.maxReferenceDepth else { return nil }
        guard Reading.isContainer(value) else { return read(.object(target), value, spot: spot, depth: depth + 1, hops: hops + 1) }
        let key = Known(spot: spot, reference: JSON.fingerprint(reference))
        // A hit is the same node, not only one with the same fingerprint.
        if let hit = known[key], Self.same(hit.node, reference) { return hit.read }
        let found = read(.object(target), value, spot: spot, depth: depth + 1, hops: hops + 1)
        known[key] = (reference, found)
        return found
    }

    /// Of an object's keys whose own object holds nothing, as a form's untouched group does, those that
    /// nothing asks for, which are not there. One that is asked for is there, and so can bring others.
    private static func notAskedFor(_ node: Node, _ value: Node, _ empty: [String]) -> [String] {
        var held = value
        for key in empty { held[key] = nil }
        var left = empty
        var before: Int
        repeat {
            before = left.count
            let required = Set(Engine.requiredKeys(node, .object(held)).map(\.key))
            left.removeAll { key in
                guard required.contains(key) else { return false }
                held[key] = value[key]
                return true
            }
        } while !left.isEmpty && left.count < before
        return left
    }

    private func fields(_ node: Node, _ value: Node, _ spot: Int, _ depth: Int) -> AnyValue? {
        let properties = JSON.object(node["properties"])
        var copy: Node?
        var empty: [String] = []
        for (key, given) in value {
            let own = properties.flatMap { JSON.entry($0, key) }
            guard let field = own ?? node["additionalProperties"], JSON.object(field) != nil else { continue }
            let absent = (!keepExcluded && Reading.isExcluded(field))
                || (Reading.isBlank(given) && Engine.resolveNode(field, resolve)?["blank"] == .string("absent"))
            var found: AnyValue?
            if !absent {
                found = read(field, given, spot: Reading.isContainer(given) ? self.spot(spot, .key(key)) : spot, depth: depth, hops: 0)
                if own != nil, case .object(let held) = found ?? given, held.isEmpty, Reading.holdsObject(field, resolve) {
                    empty.append(key)
                }
                if found == nil { continue }
            }
            if copy == nil { copy = value }
            copy![key] = absent ? nil : found
        }
        if !empty.isEmpty {
            let untouched = Reading.notAskedFor(node, copy ?? value, empty)
            if !untouched.isEmpty {
                if copy == nil { copy = value }
                for key in untouched { copy![key] = nil }
            }
        }
        return copy.map { .object($0) }
    }

    private func under(_ rules: AnyValue?, _ value: AnyValue, _ spot: Int, _ depth: Int, _ hops: Int) -> AnyValue? {
        guard let object = JSON.object(rules) else { return nil }
        if object["schema"] != nil, JSON.string(object["schema"]) != nil { return follow(object, value, spot, depth, hops) }
        if let variant = Variants.variantFor(object, value, resolve) {
            // Fields of a variant the value is not are left over from another choice, as an excluded one is.
            var own = value
            let stray = keepExcluded ? [] : Variants.strayFields(object, value, resolve)
            if !stray.isEmpty, case .object(var copy) = value {
                for key in stray { copy[key] = nil }
                own = .object(copy)
            }
            return read(.object(variant), own, spot: spot, depth: depth, hops: hops + 1) ?? (stray.isEmpty ? nil : own)
        }
        if JSON.array(object["oneOf"]) != nil {
            if let branch = Engine.soleBranch(object, value, resolve) { return read(branch, value, spot: spot, depth: depth, hops: hops + 1) }
            guard settling, let took = taken[Known(spot: spot, reference: JSON.fingerprint(object))], Self.same(took.node, object) else { return nil }
            let again = took.read ?? value
            return read(took.branch, again, spot: spot, depth: depth, hops: hops + 1) ?? took.read
        }
        switch value {
        case .string(let text):
            guard object["trim"] == .bool(true) else { return nil }
            let trimmed = JSON.trimmed(text)
            return trimmed == text ? nil : .string(trimmed)
        case .array(let list):
            guard let items = object["items"], JSON.object(items) != nil else { return nil }
            var changed: [AnyValue]?
            for (index, item) in list.enumerated() {
                let found = read(items, item, spot: Reading.isContainer(item) ? self.spot(spot, .index(index)) : spot, depth: depth, hops: 0)
                if found != nil, changed == nil { changed = list }
                if let found { changed![index] = found }
            }
            return changed.map { .array($0) }
        case .object(let fields):
            return self.fields(object, fields, spot, depth)
        default:
            return nil
        }
    }

    // MARK: What validating asks

    /// Whether the field at a path from a node, or one it sits in, is excluded, for a value already read.
    func excludes(_ node: AnyValue?, _ path: [String], _ value: AnyValue?) -> Bool {
        var current = node
        var at = value
        for part in path {
            var rules = adjust(current, at)
            var turns = 0
            while turns < Engine.maxReferenceDepth, let reference = JSON.object(rules), JSON.string(reference["schema"]) != nil {
                rules = adjust(Engine.referenceOf(reference, resolve).map { .object($0) }, at)
                turns += 1
            }
            let properties = Engine.resolveNode(rules, resolve, at)?["properties"]
            current = JSON.object(properties)?[part]
            // Neither an excluded field applies, nor one of a variant the value does not say it is.
            if Reading.isExcluded(current) { return true }
            if current == nil, let object = JSON.object(rules), Variants.ofVariant(object, part, resolve) { return true }
            at = JSON.object(at)?[part]
        }
        return false
    }

    /// Notes the branch that took a value under a `oneOf` its kind could not choose from, and the value
    /// as that branch read it, where the value sits at `path`.
    func took(_ node: Node, _ value: AnyValue, at path: [PathKey], branch: AnyValue, read: AnyValue?) {
        taken[Known(spot: spot(of: path), reference: JSON.fingerprint(node))] = (node, branch, read)
        differs = differs || read != nil
    }

    /// What validating answers with: a value already read and judged, with each branch noted reading its part.
    func settled(_ node: AnyValue?, _ value: AnyValue) -> AnyValue? {
        guard differs else { return nil }
        known = [:]
        settling = true
        let found = read(node, value, spot: 0, depth: 0, hops: 0)
        settling = false
        known = [:]
        return found
    }
}
