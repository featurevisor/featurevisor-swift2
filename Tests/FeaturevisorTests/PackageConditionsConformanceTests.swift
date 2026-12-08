import Foundation
import XCTest
@testable import Featurevisor

/// Runs conformance/sdk-package-conditions.json: conditions in a package evaluation, as packages answer them.
final class PackageConditionsConformanceTests: XCTestCase {
    func testEveryCase() throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: "conformance/sdk-package-conditions.json"))
        let fixture = try JSONDecoder().decode([String: AnyValue].self, from: data)
        XCTAssertEqual(fixture["kind"], .string("featurevisor.sdk-package-conditions"))
        XCTAssertEqual(fixture["schemaVersion"], .int(1))
        let datafile = try DatafileContent.fromData(JSONEncoder().encode(try XCTUnwrap(fixture["datafile"])))
        let cases = try XCTUnwrap(fixture["cases"]?.asArray())
        XCTAssertFalse(cases.isEmpty)

        for testCase in cases {
            let object = try XCTUnwrap(testCase.asObject())
            let name = object["name"]?.asString() ?? ""
            // As written, and as JSON text, which Core writes. Conditions already written as
            // text, or a segment key, are passed as they are.
            let conditions = try XCTUnwrap(object["conditions"])
            let text: AnyValue
            if case .string = conditions {
                text = conditions
            } else {
                text = .string(try XCTUnwrap(String(data: JSONEncoder().encode(conditions), encoding: .utf8)))
            }
            for (form, conditions) in [("as written", conditions), ("as text", text)] {
                try check(object, conditions: conditions, name: "\(name), \(form)", datafile: datafile, context: fixture["context"]?.asObject() ?? [:])
            }
        }
    }

    private func check(
        _ object: [String: AnyValue],
        conditions: AnyValue,
        name: String,
        datafile: DatafileContent,
        context instanceContext: Context
    ) throws {
        // Any warning or error other than an unknown construct failed the case for another reason.
        let others = ConcurrencyBox<[String]>([])
        let f = createFeaturevisor(FeaturevisorOptions(
            datafile: datafile,
            context: instanceContext,
            logLevel: .warn,
            onDiagnostic: { diagnostic in
                if diagnostic.code != "condition_unsupported" {
                    others.mutate { $0.append("\(diagnostic.level) \(diagnostic.code)") }
                }
            }
        ))
        defer { f.close() }
        if let added = object["module"]?.asObject()?["context"]?.asObject() {
            // A module whose beforeEvaluation merges this context over every evaluation's.
            f.addModule(FeaturevisorModule(name: "context", beforeEvaluation: { options in
                var merged = options
                merged.dependencies.context.merge(added) { _, new in new }
                return merged
            }))
        }
        let api = ConcurrencyBox<FeaturevisorModuleApi?>(nil)
        f.addModule(FeaturevisorModule(name: "package", setup: { api.value = $0 }))
        let moduleApi = try XCTUnwrap(api.value)
        let context = object["context"]?.asObject() ?? [:]
        // An absent key reads as nothing, which differs from null.
        var readers: [String: ConditionReader] = [:]
        if let input = object["input"]?.asObject() { readers["input"] = { path in input[path] } }
        // Twice, so a cached answer is the answer, each in a package evaluation as a package makes one.
        for _ in 0..<2 {
            let matched = moduleApi.evaluate(PackageEvaluationRequest(type: "schema", key: "subject", context: context)) { scope in
                scope.matchConditions(conditions, readers: readers)
            }
            XCTAssertEqual(matched, object["expected"] == .bool(true), name)
        }
        XCTAssertEqual(others.value, [], "\(name): other warnings and errors")
    }
}
