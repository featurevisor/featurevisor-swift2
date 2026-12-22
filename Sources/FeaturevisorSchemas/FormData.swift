import Featurevisor
import Foundation

/// Reads the names and texts a browser posts by a schema's types, as `fromFormData` takes them.
enum FormData {
    /// The one kind every listed value has, so `enum: [1, 2]` reads as a number, or nil.
    private static func listedType(_ values: [AnyValue]) -> String? {
        var kind: String?
        for value in values where value != .null {
            let each: String
            switch value {
            case .string: each = "string"
            case .bool: each = "boolean"
            case .int, .double: each = "number"
            default: return nil
            }
            if kind != nil, kind != each { return nil }
            kind = each
        }
        return kind == "number" || kind == "boolean" ? kind : nil
    }

    /// The type the rules a field's text is read by say: a nullable field's are its other branch's.
    private static func fieldType(_ node: AnyValue?, _ resolve: Resolver) -> String? {
        guard let resolved = Engine.resolveNode(node, resolve) else { return nil }
        if let type = JSON.string(resolved["type"]) { return type }
        if let options = JSON.array(resolved["enum"]) { return listedType(options) }
        if let constant = resolved["const"] { return listedType([constant]) }
        if JSON.array(resolved["oneOf"]) != nil, let branch = Derived.nonNullBranch(resolved, resolve) { return JSON.string(branch["type"]) }
        return nil
    }

    /// The names and texts of a raw `application/x-www-form-urlencoded` body, in the order posted.
    static func pairs(_ body: String) -> [URLQueryItem] {
        func decode(_ part: Substring.UTF8View) -> String {
            var bytes: [UInt8] = []
            bytes.reserveCapacity(part.count)
            var iterator = part.makeIterator()
            func hex(_ byte: UInt8?) -> UInt8? {
                switch byte {
                case let b? where b >= 0x30 && b <= 0x39: return b - 0x30
                case let b? where b >= 0x41 && b <= 0x46: return b - 0x37
                case let b? where b >= 0x61 && b <= 0x66: return b - 0x57
                default: return nil
                }
            }
            var pending: [UInt8] = []
            while let byte = pending.isEmpty ? iterator.next() : pending.removeFirst() {
                if byte == 0x2B { bytes.append(0x20) }
                else if byte == 0x25 {
                    let high = iterator.next()
                    guard let h = hex(high) else { bytes.append(byte); if let high { pending.append(high) }; continue }
                    let low = iterator.next()
                    guard let l = hex(low) else { bytes.append(byte); pending.append(high!); if let low { pending.append(low) }; continue }
                    bytes.append(h << 4 | l)
                } else { bytes.append(byte) }
            }
            return String(decoding: bytes, as: UTF8.self)
        }
        var items: [URLQueryItem] = []
        for pair in body.utf8.split(separator: 0x26, omittingEmptySubsequences: true) {
            let at = pair.firstIndex(of: 0x3D)
            let name = decode(at.map { pair[..<$0] } ?? pair)
            let value = at.map { decode(pair[pair.index(after: $0)...]) } ?? ""
            items.append(URLQueryItem(name: name, value: value))
        }
        return items
    }

    /// How many steps a name can have, since a request chooses its names.
    private static let maxSteps = 256

    /// The largest whole number a double holds exactly.
    private static let maxSafeInteger = 9_007_199_254_740_991.0

    /// Whether text is a sign and digits, so `55.000` or `1e3` stay text an `integer` refuses.
    private static func spellsInteger(_ text: String) -> Bool {
        var bytes = Array(text.utf8)[...]
        if bytes.first == 0x2B || bytes.first == 0x2D { bytes = bytes.dropFirst() }
        return !bytes.isEmpty && bytes.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
    }

    /// Whether text spells a number as JavaScript's `Number` does: `[+-]?([0-9]+\.?[0-9]*|\.[0-9]+)([eE][+-]?[0-9]+)?`, all of it.
    private static func spellsNumber(_ text: String) -> Bool {
        var bytes = text.utf8.makeIterator()
        var next = bytes.next()
        func digits() -> Int {
            var count = 0
            while let byte = next, byte >= 0x30 && byte <= 0x39 { count += 1; next = bytes.next() }
            return count
        }
        if next == 0x2B || next == 0x2D { next = bytes.next() }
        let whole = digits()
        if next == 0x2E {
            next = bytes.next()
            let fraction = digits()
            if whole == 0 && fraction == 0 { return false }
        } else if whole == 0 {
            return false
        }
        if next == 0x65 || next == 0x45 {
            next = bytes.next()
            if next == 0x2B || next == 0x2D { next = bytes.next() }
            if digits() == 0 { return false }
        }
        return next == nil
    }

    /// Text from a form, read by the type it fills.
    private static func readText(_ raw: String, _ type: String?) -> AnyValue {
        switch type {
        case "integer", "number":
            let text = JSON.trimmed(raw)
            guard type == "integer" ? spellsInteger(text) : spellsNumber(text), let number = Double(text) else { return .string(raw) }
            // One a number cannot hold stays the text it was, which its rules refuse, rather than another number.
            let whole = number.isFinite && number.rounded() == number
            let held = type == "integer" && whole ? abs(number) <= maxSafeInteger : number.isFinite
            guard held else { return .string(raw) }
            return whole && abs(number) <= maxSafeInteger ? .int(Int(number)) : .double(number)
        case "boolean":
            if raw == "on" || raw == "true" { return .bool(true) }
            if raw == "false" { return .bool(false) }
            return .string(raw)
        default:
            return .string(raw)
        }
    }

    /// What is read so far: a value, a list, or an object. A class, so a value is set where it goes without
    /// copying what is around it. A list is its rows by index, then those `[]` or a repeated name add, in
    /// the order they were posted, and numbers its rows from 0 once everything is read, so a form that
    /// removed a row reads the rest.
    private final class Draft {
        var leaf: AnyValue?
        var indexed: [Int: Draft]?
        var added: [Draft] = []
        var map: [String: Draft]?

        init(leaf: AnyValue) { self.leaf = leaf }
        init(list: Void) { self.indexed = [:] }
        init(map: Void) { self.map = [:] }

        var isList: Bool { indexed != nil }
        var isContainer: Bool { indexed != nil || map != nil }

        /// A list's rows in index order, then those added.
        var rows: [Draft] { (indexed ?? [:]).sorted { $0.key < $1.key }.map(\.value) + added }

        func child(_ step: Paths.Step) -> Draft? {
            switch step {
            case .index(let index): return indexed?[index] ?? map?[String(index)]
            case .key(let key): return map?[key]
            case .values: return map?["*"]
            case .items: return nil
            }
        }

        func put(_ step: Paths.Step, _ draft: Draft) {
            switch step {
            case .index(let index):
                if indexed != nil { indexed![index] = draft } else if map != nil { map![String(index)] = draft }
            case .key(let key): map?[key] = draft
            case .values: map?["*"] = draft
            case .items: if indexed != nil { added.append(draft) }
            }
        }
    }

    /// Sets a value at a path, making the objects and lists on the way. With `keep`, an existing value stays.
    private static func set(_ root: Draft, _ steps: [Paths.Step], _ value: Draft, keep: Bool = false) {
        var container = root
        for (index, step) in steps.enumerated() {
            let last = index == steps.count - 1
            let child: () -> Draft = {
                if !last, steps[index + 1] == .items || { if case .index = steps[index + 1] { return true } else { return false } }() { return Draft(list: ()) }
                return Draft(map: ())
            }
            if case .items = step {
                guard container.isList else { return }
                if last { container.put(step, value) } else {
                    let made = child()
                    container.put(step, made)
                    container = made
                }
                continue
            }
            if last {
                if !keep || container.child(step) == nil { container.put(step, value) }
            } else {
                let existing = container.child(step)
                let next = existing?.isContainer == true ? existing! : child()
                container.put(step, next)
                container = next
            }
        }
    }

    /// Keeps the row an empty input sits in, so a row whose inputs were all empty is still posted.
    private static func keepRow(_ root: Draft, _ steps: [Paths.Step], _ node: AnyValue?, _ resolve: Resolver) {
        guard let node else { return }
        for end in stride(from: steps.count - 1, through: 0, by: -1) {
            guard case .index = steps[end] else { continue }
            let row = Array(steps[...end])
            if let located = Store.locate(resolve, node, row), Derived.isObjectNode(Engine.resolveNode(located.node, resolve)) {
                set(root, row, Draft(map: ()), keep: true)
                return
            }
        }
    }

    /// A value to look a variant up in: its text, number and boolean fields, which is all a constant is.
    private static func shallow(_ draft: Draft) -> AnyValue {
        .object((draft.map ?? [:]).compactMapValues { $0.leaf })
    }

    /// What a draft says as a value, settled by nothing.
    private static func plain(_ draft: Draft) -> AnyValue {
        if let leaf = draft.leaf { return leaf }
        if draft.isList { return .array(draft.rows.map(plain)) }
        return .object((draft.map ?? [:]).mapValues(plain))
    }

    /// A schema's identity where nodes have none: the hash the build wrote, or what it holds.
    private static func identity(_ rules: Node) -> String {
        if let hash = JSON.string(rules["hash"]) { return hash }
        return identities.value(rules) { "\u{0}\(JSON.fingerprint(.object(rules)))" }
    }

    private static let identities = JSON.NodeMemo<String>()

    /// Settles a value read from a form by its schema. A row of objects no input named reads as `{}`,
    /// so every row keeps its index, while other lists close their gaps. An unchecked box reads as
    /// `false`, and a required list with nothing chosen as `[]`, since neither sends anything. That holds
    /// at every depth, so an object nothing was sent for holds them too, unless it is one of the objects
    /// around it, as in a schema that references itself. An optional one is filled only when that is all
    /// it requires, so one that needs a text field stays absent. `above` names those objects.
    private static func settle(_ node: AnyValue?, _ draft: Draft, _ resolve: Resolver, above: [String] = [], absent: Bool = false, depth: Int = 0) -> AnyValue {
        let at = shallow(draft)
        let rules = Engine.resolveNode(node, resolve, at).flatMap { Derived.nonNullBranch($0, resolve, at) }
        if draft.isList {
            let items = rules?["type"] == .string("array") ? rules?["items"] : nil
            guard depth < Engine.maxValueDepth else { return plain(draft) }
            return .array(draft.rows.map { settle(items, $0, resolve, above: above, depth: depth + 1) })
        }
        guard let fields = draft.map, let rules, depth < Engine.maxValueDepth else { return plain(draft) }
        let own = identity(rules)
        if absent && above.contains(own) { return plain(draft) }
        let inside = above + [own]
        let properties = JSON.object(rules["properties"]) ?? [:]
        let required = (JSON.array(rules["required"]) ?? []).compactMap(JSON.string)
        var value: Node = [:]
        for (key, field) in fields {
            value[key] = settle(JSON.entry(properties, key) ?? rules["additionalProperties"], field, resolve, above: inside, depth: depth + 1)
        }
        for key in JSON.sorted(properties.keys) where value[key] == nil {
            switch fieldType(properties[key], resolve) {
            case "boolean": value[key] = .bool(false)
            case "array" where required.contains(key): value[key] = .array([])
            case "object":
                let filled = JSON.object(settle(properties[key], Draft(map: ()), resolve, above: inside, absent: true, depth: depth + 1)) ?? [:]
                // An optional object is filled only when what it fills in is all it needs, so one with a
                // required text field nobody sent stays absent rather than failing.
                let needs = Engine.resolveNode(properties[key], resolve).flatMap { Derived.nonNullBranch($0, resolve) }?["required"]
                if !filled.isEmpty, required.contains(key) || JSON.array(needs) == nil
                    || (JSON.array(needs) ?? []).allSatisfy({ name in JSON.string(name).map { filled[$0] != nil } ?? false }) {
                    value[key] = .object(filled)
                }
            default: break
            }
        }
        return .object(value)
    }

    /// Reads names and texts in the order a browser posts them by a schema's types: names such as
    /// `address.city` or `items[0].name` nest, a name given several times fills an array field, an
    /// empty string is absent, or `null` for a nullable field, numbers and booleans are read from their
    /// text, and names the schema does not describe are left out, as is any that would reach an object's
    /// prototype. A list's rows come in index order, numbered from 0, so a form that removed a row reads
    /// the rest in order, and every row posted stays: a row whose inputs were all empty is an empty
    /// object, and an empty string named by its index in a list of values is an empty string.
    static func read(_ node: AnyValue?, _ data: [URLQueryItem], _ resolve: Resolver) -> AnyValue {
        let result = Draft(map: ())
        for item in data {
            let raw = item.value ?? ""
            var steps = Paths.parse(item.name)
            if steps.isEmpty || steps.count > maxSteps || steps.contains(where: { if case .key(let key) = $0 { return unsafeKeys.contains(key) } else { return false } }) { continue }
            guard let node, var field = Store.locate(resolve, node, steps) else { continue }

            if raw.isEmpty {
                // Clearing a nullable field is how a form sets it to null.
                if Derived.takesNull(field.node, resolve) && fieldType(field.node, resolve) != "array" {
                    set(result, steps, Draft(leaf: .null))
                } else if case .index? = steps.last, !Derived.isObjectNode(Engine.resolveNode(field.node, resolve)) {
                    // A list's item is a value, so an empty one keeps its place.
                    set(result, steps, Draft(leaf: .string("")))
                } else {
                    keepRow(result, steps, node, resolve)
                }
                continue
            }

            // A name given several times, or written `tags[]`, fills an array field.
            if Engine.resolveNode(field.node, resolve)?["type"] == .string("array"), steps.last != .items {
                steps.append(.items)
                guard let items = Store.locate(resolve, node, steps) else { continue }
                field = items
            }
            set(result, steps, Draft(leaf: readText(raw, fieldType(field.node, resolve))))
        }
        return settle(node, result, resolve)
    }

    /// Keys that lead to an object's prototype, which no name a form posts may reach.
    private static let unsafeKeys: Set<String> = ["__proto__", "prototype", "constructor"]
}
