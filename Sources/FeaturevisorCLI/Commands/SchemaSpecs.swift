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
                    fail("Target \"\(target ?? "undefined")\" does not deliver schema \"\(schemaKey)\". Tag the schema for it, or list it in its includeSchemas.", expected: schemaKey, actual: nil)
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
            logLevel: .fatal
        ))
        let schemas = Schemas(f)
        let value = assertion["value"].map(CLIHelpers.anyToAnyValue) ?? .null
        let issues = schemas.validate(schemaKey, value).issues.map(describeIssue)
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
