import Featurevisor
import FeaturevisorSchemas
import Foundation
import XCTest

/// Runs conformance/schemas-validation.json, the cases every schemas package passes.
final class SchemasConformanceTests: XCTestCase {
    private static func holdsCollidingKeys(_ any: Any) -> Bool {
        if let object = any as? NSDictionary {
            let keys = object.allKeys.compactMap { $0 as? String }
            return Set(keys).count != keys.count || object.allValues.contains(where: holdsCollidingKeys)
        }
        if let list = any as? [Any] { return list.contains(where: holdsCollidingKeys) }
        return false
    }

    /// The cases whose JSON holds two keys that Swift's strings cannot tell apart.
    private static func collidingCases(_ data: Data) throws -> Set<Int> {
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let cases = try XCTUnwrap(fixture["cases"] as? [Any])
        return Set(cases.indices.filter { holdsCollidingKeys(cases[$0]) })
    }

    func testEveryCase() throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: "conformance/schemas-validation.json"))
        let fixture = try JSONDecoder().decode([String: AnyValue].self, from: data)
        XCTAssertEqual(fixture["kind"], .string("featurevisor.schemas-validation"))
        XCTAssertEqual(fixture["schemaVersion"], .int(3))
        let cases = try XCTUnwrap(fixture["cases"]?.asArray())
        XCTAssertFalse(cases.isEmpty)

        // Swift's dictionaries take two keys that differ only in how a letter is composed for one, so a case
        // that holds such keys cannot be written as values. Foundation's reader keeps them apart.
        let colliding = try Self.collidingCases(Data(contentsOf: URL(fileURLWithPath: "conformance/schemas-validation.json")))
        for (index, testCase) in cases.enumerated() {
            if colliding.contains(index) { continue }
            let object = try XCTUnwrap(testCase.asObject())
            let name = object["name"]?.asString() ?? ""
            let datafile: AnyValue = .object([
                "schemaVersion": .string("4"),
                "revision": .string("1"),
                "segments": object["segments"] ?? .object([:]),
                "features": .object([:]),
                "variables": object["variables"] ?? .object([:]),
                "schemas": try XCTUnwrap(object["schemas"]),
            ])
            let diagnostics = Diagnostics()
            let f = createFeaturevisor(FeaturevisorOptions(
                datafile: try DatafileContent.fromData(JSONEncoder().encode(datafile)),
                context: object["context"]?.asObject() ?? [:],
                // Errors reach onDiagnostic only at their own level or below.
                logLevel: .error,
                onDiagnostic: { diagnostic in diagnostics.append(diagnostic.code) }
            ))
            let schemas = Schemas(f)
            let expected = (object["issues"]?.asArray() ?? []).map(canonical).sorted()

            // What a value that passes answers with: what a view reads of it, or else what judging it adds.
            var answer = object["value"] ?? .null
            for key in ["payload", "validated"] { if let wanted = object[key] { answer = wanted } }
            // Twice, so a compiled schema answers as a fresh one does.
            for _ in 0..<2 {
                let result = schemas.validate(object["schema"]?.asString() ?? "", object["value"] ?? .null)
                if expected.isEmpty {
                    XCTAssertEqual(result.value.map(canonical), canonical(answer), "\(name): validated value")
                    let parsed = try schemas.parse(object["schema"]?.asString() ?? "", object["value"] ?? .null)
                    XCTAssertEqual(canonical(parsed), canonical(answer), "\(name): parsed value")
                }
                if let payload = object["payload"] {
                    let view = schemas.get(object["schema"]?.asString() ?? "").withInput(object["value"] ?? .null)
                    XCTAssertEqual(view.payload.map(canonical), canonical(payload), "\(name): payload")
                }
                let actual = result.issues.map { issue -> String in
                    var portable: [String: AnyValue] = [
                        "code": .string(issue.code.rawValue),
                        "path": .array(issue.path.map { part in
                            switch part {
                            case .key(let key): return .string(key)
                            case .index(let index): return .int(index)
                            }
                        }),
                        "params": .object(issue.params),
                    ]
                    if let mutation = issue.mutation { portable["mutation"] = .string(mutation) }
                    return canonical(.object(portable))
                }.sorted()
                XCTAssertEqual(actual, expected, name)
            }
            // The error diagnostics the case reports, each once, when it gives them.
            if let wanted = object["diagnostics"]?.asArray() {
                XCTAssertEqual(diagnostics.codes.sorted(), wanted.compactMap { $0.asString() }.sorted(), name)
            }
        }
    }
}

/// Diagnostic codes, collected from whichever thread reports them.
final class Diagnostics: @unchecked Sendable {
    private let lock = NSLock()
    private var collected: [String] = []

    func append(_ code: String) {
        lock.lock()
        collected.append(code)
        lock.unlock()
    }

    var codes: [String] {
        lock.lock()
        defer { lock.unlock() }
        return collected
    }
}

/// JSON text with keys sorted and numbers by value, so values compare by what they mean.
func canonical(_ value: AnyValue) -> String {
    switch value {
    case .object(let object):
        return "{" + object.keys.sorted().map { "\"\($0)\":" + canonical(object[$0]!) }.joined(separator: ",") + "}"
    case .array(let items):
        return "[" + items.map(canonical).joined(separator: ",") + "]"
    case .int(let int):
        return String(Double(int))
    case .double(let double):
        return String(double)
    case .string(let string):
        return "\"" + string.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    case .bool(let bool):
        return bool ? "true" : "false"
    case .null:
        return "null"
    }
}
