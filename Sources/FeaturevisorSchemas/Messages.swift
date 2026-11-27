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

    private static func apply(_ message: SchemaMessage, _ params: [String: AnyValue], _ info: MessageInfo) -> String {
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
        path.isEmpty ? "Value" : "Value at \(JSON.quote(path.map(\.description).joined(separator: ".")))"
    }

    private static func text(_ value: AnyValue?) -> String {
        value.map(formatParam) ?? "undefined"
    }

    private static func items(_ count: AnyValue?) -> String {
        JSON.number(count) == 1 ? "item" : "items"
    }

    /// The default wording of each issue, in lint's English.
    static func defaultMessage(_ code: IssueCode, _ params: [String: AnyValue], _ path: [PathKey]) -> String {
        let at = subject(path)
        switch code {
        case .type:
            return "\(at) must be \(typeName(params["type"])) (got \(text(params["received"])))."
        case .const:
            return "\(at) must equal \(JSON.stringify(params["const"]))."
        case .enum:
            // An option source's lookup knows no list to name.
            guard let listed = JSON.array(params["titles"] ?? params["options"]) else { return "\(at) is not one of its choices." }
            let names = listed.map { JSON.string($0) ?? JSON.stringify($0) }
            return "\(at) must be one of \(names.joined(separator: ", "))."
        case .minimum:
            return "\(at) must be at least \(text(params["minimum"])) (got \(text(params["value"])))."
        case .maximum:
            return "\(at) must be at most \(text(params["maximum"])) (got \(text(params["value"])))."
        case .minLength:
            return "\(at) must be at least \(text(params["minLength"])) characters long (got \(text(params["length"])))."
        case .maxLength:
            return "\(at) must be at most \(text(params["maxLength"])) characters long (got \(text(params["length"])))."
        case .pattern:
            return "\(at) does not match the expected pattern."
        case .format:
            return JSON.string(params["format"]) == "date-time"
                ? "\(at) must be a timestamp such as 2026-01-31T09:00:00Z."
                : "\(at) must be a version such as 1.2.3."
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

        if let form = sources.form[lookup.mpath.joined(separator: separator)]?[code], fits(form, listless: listless) {
            return apply(form, params, sources.info)
        }
        for scope in lookup.scopes where scope.base <= lookup.mpath.count {
            if let messages = navigate(scope.messages, lookup.mpath, from: scope.base),
               let template = JSON.string(messages[code.rawValue]),
               fits(.template(template), listless: listless) {
                return fill(template, params)
            }
        }
        if let own = lookup.own, fits(.template(own), listless: listless) { return fill(own, params) }
        if let app = sources.app[code], fits(app, listless: listless) { return apply(app, params, sources.info) }
        return defaultMessage(code, params, path)
    }
}
