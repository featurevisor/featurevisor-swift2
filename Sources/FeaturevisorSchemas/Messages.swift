import Featurevisor
import Foundation

/// How issues are worded: the form's messages, then the schema's, then the application's, then the default.
enum Messages {
    /// Messages from a schema's `messages`, for issues below `base`, the depth of the node carrying them.
    struct Scope {
        let messages: Node
        let base: Int
    }

    /// Where an issue's message is looked for: the field's message path, with `[]`
    /// for items and `*` for an open object's values, the schema messages around
    /// it, the field's title and an issue entry's own message.
    struct Lookup {
        var mpath: [String]
        var scopes: [Scope]
        var title: String? = nil
        var own: String? = nil
    }

    /// What wording an instance and a form bring, for one validation.
    struct Sources {
        /// A form's messages by message path, joined.
        let form: [String: [IssueCode: SchemaMessage]]
        let app: [IssueCode: SchemaMessage]
        let info: MessageInfo
    }

    static let separator = "\u{1F}"

    /// A form's messages by their message path, joined, as `choose` looks them up.
    static func formMessages(_ messages: [String: [IssueCode: SchemaMessage]]) -> [String: [IssueCode: SchemaMessage]] {
        var byPath: [String: [IssueCode: SchemaMessage]] = [:]
        for (field, codes) in messages {
            byPath[Paths.messagePath(field).joined(separator: separator), default: [:]].merge(codes) { _, new in new }
        }
        return byPath
    }

    /// A form's messages in both shapes as one map by message path, joined: the nested ones read as
    /// `field` reads a path, so `address.city` written out and `address` holding `city` word one field.
    static func formMessages(_ messages: [String: [IssueCode: SchemaMessage]], nested: [String: FormMessage]) -> [String: [IssueCode: SchemaMessage]] {
        var byPath = formMessages(messages)
        func walk(_ tree: [String: FormMessage], _ path: String) {
            var codes: [IssueCode: SchemaMessage] = [:]
            var fields: [(String, [String: FormMessage])] = []
            for (name, value) in tree {
                switch value {
                case .message(let message): codes[IssueCode(rawValue: name)] = message
                case .fields(let inner): fields.append((name, inner))
                }
            }
            if !codes.isEmpty { byPath[Paths.messagePath(path).joined(separator: separator), default: [:]].merge(codes) { _, new in new } }
            for (name, inner) in fields.sorted(by: { JSON.precedes($0.0, $1.0) }) { walk(inner, path.isEmpty ? name : "\(path).\(name)") }
        }
        walk(nested, "")
        return byPath
    }

    private static func navigate(_ messages: Node, _ steps: [String], from: Int) -> Node? {
        var node: AnyValue = .object(messages)
        for step in steps[from...] {
            guard case .object(let object) = node, let next = object[step] else { return nil }
            node = next
        }
        return JSON.object(node)
    }

    private static func formatParam(_ value: AnyValue) -> String {
        switch value {
        case .array(let items): return items.map(formatParam).joined(separator: ", ")
        case .string(let string): return string
        case .null: return "null"
        case .bool(let bool): return bool ? "true" : "false"
        case .int, .double: return JSON.text(value)
        case .object: return JSON.stringify(value)
        }
    }

    /// Fills `{name}` from params. Lists are joined with commas, and `{{` and `}}` write braces.
    static func fill(_ template: String, _ params: [String: AnyValue]) -> String {
        var out = ""
        var index = template.startIndex
        while index < template.endIndex {
            let character = template[index]
            let next = template.index(after: index)
            if character == "{", next < template.endIndex, template[next] == "{" {
                out.append("{")
                index = template.index(after: next)
            } else if character == "}", next < template.endIndex, template[next] == "}" {
                out.append("}")
                index = template.index(after: next)
            } else if character == "{", let close = template[next...].firstIndex(where: { $0 == "}" || $0 == "{" }), template[close] == "}" {
                let name = String(template[next..<close])
                // A name the params lack fills nothing, as `undefined` does in JavaScript.
                if let value = params[name] { out += formatParam(value) }
                index = template.index(after: close)
            } else {
                out.append(character)
                index = next
            }
        }
        return out
    }

    /// What a message says, or nil for a function that answers no text, which the next message then words.
    private static func apply(_ message: SchemaMessage, _ params: [String: AnyValue], _ info: MessageInfo) -> String? {
        switch message {
        case .template(let template): return fill(template, params)
        case .custom(let format): return format(params, info)
        }
    }

    private static func typeName(_ type: AnyValue?) -> String {
        switch JSON.string(type) {
        case "string": return "a string"
        case "integer": return "an integer"
        case "number": return "a number"
        case "boolean": return "a boolean"
        case "object": return "an object"
        case "array": return "an array"
        case "primitive": return "a string, number, boolean or null"
        default: return type.map(formatParam) ?? "undefined"
        }
    }

    private static func subject(_ path: [PathKey]) -> String {
        path.isEmpty ? "Value" : "Value at \(JSON.quote(Paths.format(path)))"
    }

    private static func text(_ value: AnyValue?) -> String {
        value.map(formatParam) ?? "undefined"
    }

    private static func items(_ count: AnyValue?) -> String {
        JSON.number(count) == 1 ? "item" : "items"
    }

    private static func characters(_ count: AnyValue?) -> String {
        JSON.number(count) == 1 ? "character" : "characters"
    }

    private static let formats: [String: String] = [
        "date": "a date such as 2026-01-31",
        "date-time": "a timestamp such as 2026-01-31T09:00:00Z",
        "semver": "a version such as 1.2.3",
    ]

    /// What a value of each type is to someone filling in a form.
    private static let kinds: [String: String] = ["string": "text", "integer": "a whole number", "number": "a number", "boolean": "yes or no"]

    /// The choices an `enum` names, or nil for none, as for an option source or a list read from a table
    /// with no entry: their titles when every one has one, since those are what a person picks from.
    private static func choices(_ params: [String: AnyValue]) -> String? {
        guard let listed = JSON.array(params["titles"] ?? params["options"]), !listed.isEmpty else { return nil }
        return listed.map { JSON.string($0) ?? JSON.stringify($0) }.joined(separator: ", ")
    }

    /// The default wording for a field that has a title: what is wrong, in the words of the form it is
    /// in. What was found stays in the issue's params, since whoever typed it can see it.
    private static func titledMessage(_ title: String, _ code: IssueCode, _ params: [String: AnyValue]) -> String? {
        switch code {
        case .type:
            return JSON.string(params["type"]).flatMap { kinds[$0] }.map { "\(title) must be \($0)." } ?? "\(title) is not valid."
        case .const:
            // A box that has to be ticked.
            return params["const"] == .bool(true) ? "\(title) is required." : "\(title) must be \(params["const"].map(formatParam) ?? "")."
        case .enum:
            return choices(params).map { "\(title) must be one of \($0)." } ?? "\(title) is not one of its choices."
        case .minimum: return "\(title) must be at least \(text(params["minimum"]))."
        case .maximum: return "\(title) must be at most \(text(params["maximum"]))."
        case .exclusiveMinimum: return "\(title) must be more than \(text(params["exclusiveMinimum"]))."
        case .exclusiveMaximum: return "\(title) must be less than \(text(params["exclusiveMaximum"]))."
        case .multipleOf: return "\(title) must be a multiple of \(text(params["multipleOf"]))."
        case .minLength: return "\(title) must be at least \(text(params["minLength"])) \(characters(params["minLength"])) long."
        case .maxLength: return "\(title) must be at most \(text(params["maxLength"])) \(characters(params["maxLength"])) long."
        case .pattern: return "\(title) is not in the expected format."
        case .format: return "\(title) must be \(JSON.string(params["format"]).flatMap { formats[$0] } ?? "undefined")."
        case .minItems: return "\(title) must have at least \(text(params["minItems"])) \(items(params["minItems"]))."
        case .maxItems: return "\(title) must have at most \(text(params["maxItems"])) \(items(params["maxItems"]))."
        case .uniqueItems: return "\(title) must not have the same item twice."
        case .required: return "\(title) is required."
        case .oneOf, .refine: return "\(title) is not valid."
        case .refineError: return "\(title) could not be checked."
        default: return nil
        }
    }

    /// The default wording of each issue: a titled field's own, or else lint's English, which names the
    /// path and what was found for whoever wrote the code.
    static func defaultMessage(_ code: IssueCode, _ params: [String: AnyValue], _ path: [PathKey], _ mpath: [String]) -> String {
        // A schema's own title names the whole form, not a field in it.
        if !mpath.isEmpty, case .string(let title)? = params["title"], let titled = titledMessage(title, code, params) { return titled }
        let at = subject(path)
        switch code {
        case .type:
            return "\(at) must be \(typeName(params["type"])) (got \(text(params["received"])))."
        case .const:
            return "\(at) must equal \(JSON.stringify(params["const"]))."
        case .enum:
            // An option source's lookup knows no list to name.
            return choices(params).map { "\(at) must be one of \($0)." } ?? "\(at) is not one of its choices."
        case .minimum:
            return "\(at) must be at least \(text(params["minimum"])) (got \(text(params["value"])))."
        case .maximum:
            return "\(at) must be at most \(text(params["maximum"])) (got \(text(params["value"])))."
        case .exclusiveMinimum:
            return "\(at) must be more than \(text(params["exclusiveMinimum"])) (got \(text(params["value"])))."
        case .exclusiveMaximum:
            return "\(at) must be less than \(text(params["exclusiveMaximum"])) (got \(text(params["value"])))."
        case .multipleOf:
            return "\(at) must be a multiple of \(text(params["multipleOf"])) (got \(text(params["value"])))."
        case .minLength:
            return "\(at) must be at least \(text(params["minLength"])) \(characters(params["minLength"])) long (got \(text(params["length"])))."
        case .maxLength:
            return "\(at) must be at most \(text(params["maxLength"])) \(characters(params["maxLength"])) long (got \(text(params["length"])))."
        case .pattern:
            return "\(at) does not match the expected pattern."
        case .format:
            return "\(at) must be \(JSON.string(params["format"]).flatMap { formats[$0] } ?? "undefined")."
        case .minItems:
            return "\(at) must have at least \(text(params["minItems"])) \(items(params["minItems"])) (got \(text(params["count"])))."
        case .maxItems:
            return "\(at) must have at most \(text(params["maxItems"])) \(items(params["maxItems"])) (got \(text(params["count"])))."
        case .uniqueItems:
            return "\(at) must not repeat items (item \(text(params["index"])) repeats an earlier one)."
        case .required:
            return "\(at) is required."
        case .additionalProperties:
            return "\(at) is not allowed."
        case .oneOf:
            return JSON.number(params["matches"]) == 0
                ? "\(at) does not match any of the allowed shapes."
                : "\(at) must match exactly one of the allowed shapes (matched \(text(params["matches"])))."
        case .refine:
            return "\(at) is not valid."
        case .refineError:
            return "\(at) could not be checked."
        case .schemaNotFound:
            if let field = params["field"] {
                return "Field \(JSON.stringify(field)) was not found in schema \(JSON.stringify(params["schema"]))."
            }
            return "Schema \(JSON.stringify(params["schema"])) was not found."
        default:
            return "\(at) is not valid."
        }
    }

    private static func fits(_ message: SchemaMessage, listless: Bool) -> Bool {
        guard listless, case .template(let template) = message else { return true }
        return !template.contains("{options}") && !template.contains("{titles}")
    }

    /// The message an issue carries, the first of: a check's own message, the
    /// form's for the field, the schema's from the outside in, an issue entry's
    /// own, the application's for the code, and the default. A message is for
    /// the field it names, never for fields inside it.
    static func choose(
        _ code: IssueCode,
        _ params: [String: AnyValue],
        _ path: [PathKey],
        _ lookup: Lookup,
        _ sources: Sources,
        own ownMessage: String?
    ) -> String {
        if let ownMessage { return fill(ownMessage, params) }
        // An option source's `enum` names no list, so a wording that fills one in is passed over.
        let listless = code == .enum && params["options"] == nil && params["titles"] == nil

        if !sources.form.isEmpty, let form = sources.form[lookup.mpath.joined(separator: separator)]?[code], fits(form, listless: listless),
           let said = apply(form, params, sources.info) {
            return said
        }
        for scope in lookup.scopes where scope.base <= lookup.mpath.count {
            if let messages = navigate(scope.messages, lookup.mpath, from: scope.base),
               let template = JSON.string(messages[code.rawValue]),
               fits(.template(template), listless: listless) {
                return fill(template, params)
            }
        }
        if let own = lookup.own, fits(.template(own), listless: listless) { return fill(own, params) }
        if let app = sources.app[code], fits(app, listless: listless), let said = apply(app, params, sources.info) { return said }
        return defaultMessage(code, params, path, lookup.mpath)
    }
}
