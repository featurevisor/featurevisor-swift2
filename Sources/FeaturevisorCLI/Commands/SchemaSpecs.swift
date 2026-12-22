import Foundation
import Featurevisor
import FeaturevisorSchemas

extension TestCommand {
    /// A schema spec: each assertion validates its value with FeaturevisorSchemas against
    /// the datafile its environment and Target build, under its context, as the JavaScript
    /// CLI does, so a test proves what applications see.
    func runSchemaTest(
        schemaKey: String,
        test: [String: Any],
        options: CLIOptions,
        datafileCache: [String: DatafileContent]
    ) -> TestExecutionResult {
        guard var assertions = test["assertions"] as? [[String: Any]] else {
            return TestExecutionResult(ok: false, passed: 0, failed: 1, assertions: [[:]], reports: [AssertionReport(description: "assertion", passed: false, messages: ["test must contain a nonempty assertions array"])])
        }
        if !options.targets.isEmpty {
            assertions = assertions.filter { assertion in
                guard let target = assertion["target"] as? String else { return true }
                return options.targets.contains(target)
            }
            if assertions.isEmpty { return TestExecutionResult(ok: true, passed: 0, failed: 0, assertions: [], reports: []) }
        }

        var passed = 0
        var failed = 0
        var reports: [AssertionReport] = []
        for assertion in assertions {
            let description = assertion["description"] as? String ?? "assertion"
            var messages: [String] = []
            var errors: [[String: Any]] = []
            func fail(_ message: String, type: String = "schema", expected: Any?, actual: Any?) {
                messages.append("=> \(message)")
                errors.append(["message": message, "type": type, "path": [Any](), "expected": expected ?? NSNull(), "actual": actual ?? NSNull()])
            }

            let environment = assertion["environment"] as? String
            let target = assertion["target"] as? String
            if let datafile = datafileCache[datafileCacheKeyForAssertion(assertion, datafileCache: datafileCache)] {
                if datafile.section("schemas")?[schemaKey] == nil {
                    fail(undeliveredMessage(schemaKey, environment: environment, target: target, datafile: datafile), expected: schemaKey, actual: nil)
                    checkConstraints(assertion, found: [], fail: fail)
                } else {
                    compare(schemaKey, assertion: assertion, datafile: datafile, fail: fail)
                }
            } else {
                fail(missingDatafileMessage(environment, target), type: "datafile", expected: "datafile", actual: nil)
            }

            if errors.isEmpty { passed += 1 } else { failed += 1 }
            reports.append(AssertionReport(description: description, passed: errors.isEmpty, messages: messages, errors: errors))
        }
        return TestExecutionResult(ok: failed == 0, passed: passed, failed: failed, assertions: assertions, reports: reports)
    }

    private func compare(
        _ schemaKey: String,
        assertion: [String: Any],
        datafile: DatafileContent,
        fail: (String, String, Any?, Any?) -> Void
    ) {
        let f = createFeaturevisor(FeaturevisorOptions(
            datafile: datafile,
            context: CLIHelpers.parseContext(assertion["context"] as? [String: Any]),
            logLevel: .fatal,
            stickyFeatures: CLIHelpers.anyToSticky(assertion["stickyFeatures"]),
            stickyVariables: CLIHelpers.anyToStickyVariables(assertion["stickyVariables"])
        ))
        let schemas = Schemas(f)
        let value = assertion["value"].map(CLIHelpers.anyToAnyValue) ?? .null
        let issues = schemas.validate(schemaKey, value).issues.map(describeIssue)
        // What a form reads at each expected field, through `withInput`, compared once validated.
        var found: [[String: AnyValue]?] = []
        if let expected = assertion["expectedConstraints"] as? [Any] {
            let view = schemas.get(schemaKey).withInput(value)
            found = expected.map { constraintsAt(view, value, ($0 as? [String: Any])?["path"]) }
        }
        // The fields the view leaves out, by path, when the assertion lists them.
        var excluded: [String] = []
        if assertion["expectedExcluded"] != nil {
            excludedPaths(schemas.get(schemaKey).withInput(value), value, [], into: &excluded)
        }
        schemas.close()
        f.close()

        let valid = issues.isEmpty
        if let expected = assertion["expectedToBeValid"] as? Bool, expected != valid {
            let message = valid
                ? "Expected the value to be invalid, and it is valid."
                : "Expected the value to be valid, and it has \(issues.count == 1 ? "an issue" : "\(issues.count) issues"):\n"
                    + issues.map { "       \(compactJSON($0))" }.joined(separator: "\n")
            fail(message, "schema", expected, valid)
        }

        if let expectedIssues = assertion["expectedIssues"] as? [Any] {
            // Each expected issue pairs with one issue found, and every issue found must be expected.
            var left = issues
            var missing: [Any] = []
            for expected in expectedIssues {
                let fields = (expected as? [String: Any]).map { $0.mapValues(CLIHelpers.anyToAnyValue) } ?? [:]
                if let index = left.firstIndex(where: { matchesIssue(fields, $0) }) {
                    left.remove(at: index)
                } else {
                    missing.append(expected)
                }
            }
            if !missing.isEmpty || !left.isEmpty {
                let lines = missing.map { "       missing: \(compactJSON(CLIHelpers.anyToAnyValue($0)))" }
                    + left.map { "       unexpected: \(compactJSON($0))" }
                fail("The issues differ from expectedIssues:\n" + lines.joined(separator: "\n"), "schema",
                     expectedIssues, issues.map(foundationValue))
            }
        }
        checkConstraints(assertion, found: found, fail: fail)
        if let expected = assertion["expectedExcluded"] as? [Any] {
            let wanted = expected.map { compactJSON(CLIHelpers.anyToAnyValue($0)) }
            let missing = wanted.filter { !excluded.contains($0) }
            let unexpected = excluded.filter { !wanted.contains($0) }
            if !missing.isEmpty || !unexpected.isEmpty {
                let lines = missing.map { "       missing: \($0)" } + unexpected.map { "       unexpected: \($0)" }
                fail("The excluded fields differ from expectedExcluded:\n" + lines.joined(separator: "\n"), "schema", expected, excluded)
            }
        }
    }

    /// Walks a view's value for the fields it leaves out: for an object, the handle's fields in order, then the
    /// value's own keys beside them. An excluded field is recorded and not entered, and a list walks its rows.
    private func excludedPaths(_ handle: SchemaHandle, _ value: AnyValue, _ path: [AnyValue], into found: inout [String]) {
        switch value {
        case .object(let object):
            let known = handle.fields.map(\.name)
            let keys = known + object.keys.sorted().filter { !known.contains($0) }
            for key in keys {
                let child = handle.fieldNamed(key)
                let own = path + [.string(key)]
                if child.excluded {
                    found.append(compactJSON(.array(own)))
                    continue
                }
                if let inner = object[key], inner != .null { excludedPaths(child, inner, own, into: &found) }
            }
        case .array(let rows) where handle.renderAs == .list:
            for (index, row) in rows.enumerated() where row != .null {
                excludedPaths(handle.field(index), row, path + [.int(index)], into: &found)
            }
        default:
            break
        }
    }

    /// Why an assertion's datafile lacks the schema it tests, for each way it can.
    private func undeliveredMessage(_ schemaKey: String, environment: String?, target: String?, datafile: DatafileContent) -> String {
        if let target, !target.isEmpty {
            if datafile.schemaVersion == "2" {
                return "Target \"\(target)\" builds datafiles with schema \"2\", which carry no schemas. Test schema \"\(schemaKey)\" without a target, or with one that builds schema \"4\"."
            }
            return "Target \"\(target)\" does not deliver schema \"\(schemaKey)\". Tag the schema for it, or list it in its includeSchemas."
        }
        // A datafile without a target carries every schema, so this one could not be read.
        let where_ = "The datafile" + (environment.flatMap { $0.isEmpty ? nil : " for environment \"\($0)\"" } ?? "")
        return "\(where_) lacks schema \"\(schemaKey)\", since its file could not be read. Run lint to see why."
    }

    /// Whether each step of a path leads somewhere, so a misspelt one does not read as a field with no
    /// constraints. Text is a key the value holds, a field the object lists, or a key whose values the schema
    /// describes. A number is a row the value holds, or any row of a list, since a form can add it.
    private func namesField(_ view: SchemaHandle, _ value: AnyValue, _ path: [AnyValue]) -> Bool {
        var at = view
        var held: AnyValue? = value
        for step in path {
            if case .string(let key) = step {
                var child: AnyValue?
                if case .object(let object)? = held { child = object[key] }
                let next = at.fieldNamed(key)
                if child == nil, !at.fields.contains(where: { $0.name == key }), next.renderAs == nil { return false }
                at = next
                held = child
            } else {
                guard let index = step.asInt(), index >= 0, index <= 999_999_999 else { return false }
                var row: AnyValue?
                if case .array(let rows)? = held, index < rows.count { row = rows[index] }
                if row == nil, at.renderAs != .list, at.renderAs != .multiselect { return false }
                at = at.field(index)
                held = row
            }
        }
        return true
    }

    /// A field's constraints as a form reads them from a view: the object holding it lists them by
    /// key, so a row's field reads its row's, and the value itself has its own.
    private func constraintsAt(_ view: SchemaHandle, _ value: AnyValue, _ path: Any?) -> [String: AnyValue]? {
        guard let path = (path as? [Any])?.map(CLIHelpers.anyToAnyValue) else { return [:] }
        guard namesField(view, value, path) else { return nil }
        func plain(_ constraints: FieldConstraints) -> [String: AnyValue] {
            var map: [String: AnyValue] = [:]
            if constraints.required { map["required"] = .bool(true) }
            if let value = constraints.minLength { map["minLength"] = .int(value) }
            if let value = constraints.maxLength { map["maxLength"] = .int(value) }
            if let value = constraints.min { map["min"] = .double(value) }
            if let value = constraints.max { map["max"] = .double(value) }
            if let value = constraints.step { map["step"] = .double(value) }
            if constraints.multiple { map["multiple"] = .bool(true) }
            if let value = constraints.minItems { map["minItems"] = .int(value) }
            if let value = constraints.maxItems { map["maxItems"] = .int(value) }
            return map
        }
        // The value itself, which an object's constraints, listed by field, are not about.
        guard let last = path.last else { return view.renderAs == .object ? [:] : plain(view.constraints) }
        // A row has no constraints of its own, only its fields do.
        guard case .string(let name) = last else { return [:] }
        // The handle is reached by walking keys and indexes, never by joining them with dots.
        var parent = view
        for step in path.dropLast() {
            if case .string(let key) = step { parent = parent.fieldNamed(key) } else if let index = step.asInt() { parent = parent.field(index) }
        }
        return parent.fieldConstraints[SchemaHandle.path(forKey: name)].map(plain) ?? [:]
    }

    /// The constraints a spec can expect, in the order a failure lists them, whatever order the spec wrote them in.
    private static let constraintMembers = ["required", "minLength", "maxLength", "min", "max", "step", "multiple", "minItems", "maxItems"]

    /// Compares the constraints an assertion expects with what a form reads, with `undefined` for one the field does not have.
    private func checkConstraints(_ assertion: [String: Any], found: [[String: AnyValue]?], fail: (String, String, Any?, Any?) -> Void) {
        guard let expected = assertion["expectedConstraints"] as? [Any], !expected.isEmpty else { return }
        var lines: [String] = []
        for (index, item) in expected.enumerated() {
            let entry = (item as? [String: Any]) ?? [:]
            let read: [String: AnyValue]? = index < found.count ? found[index] : [:]
            guard let actual = read else {
                lines.append("       \(compactJSON(CLIHelpers.anyToAnyValue(entry["path"] as Any))) names no field")
                continue
            }
            let members = Self.constraintMembers.filter { entry[$0] != nil }
            for member in members {
                let want = CLIHelpers.anyToAnyValue(entry[member] as Any)
                var got = actual[member]
                if member == "required", got == nil { got = .bool(false) }
                if let got, jsonEqual(got, want) { continue }
                let path = compactJSON(CLIHelpers.anyToAnyValue(entry["path"] as Any))
                lines.append("       \(path) \(member): expected \(compactJSON(want)), found \(got.map(compactJSON) ?? "undefined")")
            }
        }
        if !lines.isEmpty {
            fail("The constraints differ from expectedConstraints:\n" + lines.joined(separator: "\n"), "schema", expected, found.map { $0.map { foundationValue(.object($0)) } ?? NSNull() })
        }
    }

    private func missingDatafileMessage(_ environment: String?, _ target: String?) -> String {
        guard let environment, !environment.isEmpty else {
            if let target { return "datafile not found for target \"\(target)\"" }
            return "No datafile without an environment. When the project configures environments, add environment to the assertion."
        }
        return "datafile not found for environment \"\(environment)\"" + (target.map { " and target \"\($0)\"" } ?? "")
    }
}

/// An issue as a test result shows it, without the schema key every issue repeats.
private func describeIssue(_ issue: SchemaIssue) -> AnyValue {
    var fields: [(String, AnyValue)] = [
        ("path", .array(issue.path.map { key in
            switch key {
            case .key(let name): return .string(name)
            case .index(let index): return .int(index)
            }
        })),
        ("code", .string(issue.code.rawValue)),
    ]
    if let mutation = issue.mutation { fields.append(("mutation", .string(mutation))) }
    fields.append(("message", .string(issue.message)))
    fields.append(("params", .object(issue.params)))
    return .object(Dictionary(uniqueKeysWithValues: fields))
}

/// Whether an issue has every field an expected issue gives, params by JSON equality.
private func matchesIssue(_ expected: [String: AnyValue], _ actual: AnyValue) -> Bool {
    guard case .object(let issue) = actual else { return false }
    if let path = expected["path"], !jsonEqual(path, issue["path"] ?? .null) { return false }
    for field in ["code", "mutation", "message"] {
        if let value = expected[field], value != (issue[field] ?? .null) { return false }
    }
    if case .object(let params)? = expected["params"] {
        guard case .object(let actualParams)? = issue["params"] else { return params.isEmpty }
        for (name, value) in params {
            guard let other = actualParams[name], jsonEqual(value, other) else { return false }
        }
    }
    return true
}

/// JSON equality, with numbers equal by value, as JavaScript compares them.
private func jsonEqual(_ left: AnyValue, _ right: AnyValue) -> Bool {
    switch (left, right) {
    case (.int(let a), .double(let b)), (.double(let b), .int(let a)): return Double(a) == b
    case (.array(let a), .array(let b)): return a.count == b.count && zip(a, b).allSatisfy(jsonEqual)
    case (.object(let a), .object(let b)):
        return a.count == b.count && a.allSatisfy { key, value in b[key].map { jsonEqual(value, $0) } ?? false }
    default: return left == right
    }
}

/// An issue's JSON, with its fields in the order the JavaScript CLI writes them.
private func compactJSON(_ value: AnyValue) -> String {
    guard case .object(let fields) = value, fields["code"] != nil else { return encoded(value) }
    let order = ["path", "code", "mutation", "message", "params"]
    let parts = order.compactMap { key in fields[key].map { "\(encoded(.string(key))):\(encoded($0))" } }
    return "{" + parts.joined(separator: ",") + "}"
}

private func encoded(_ value: AnyValue) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
}

/// A value as JSONSerialization holds it, for the report.
private func foundationValue(_ value: AnyValue) -> Any {
    switch value {
    case .string(let string): return string
    case .int(let int): return int
    case .double(let double): return double
    case .bool(let bool): return bool
    case .array(let items): return items.map(foundationValue)
    case .object(let fields): return fields.mapValues(foundationValue)
    case .null: return NSNull()
    }
}
