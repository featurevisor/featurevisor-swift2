import Foundation
import XCTest
@testable import Featurevisor

/// Runs conformance/conditions-value-from.json: comparisons whose other side is read through
/// `valueFrom`, and conditions this SDK does not know failing closed. Each case's datafile is
/// decoded as an application decodes one, so a construct written for a newer release must not
/// fail the datafile.
final class ConditionsValueFromConformanceTests: XCTestCase {
    private struct Fixture: Decodable {
        struct Case: Decodable {
            let name: String
            let group: String
            let type: String
            let datafile: DatafileContent
            let context: Context
            let expected: [String: AnyValue]
            let diagnostics: [ExpectedDiagnostic]?
        }
        struct ExpectedDiagnostic: Decodable {
            let code: String
            let level: String
            let details: [String: AnyValue]
        }
        let version: Int
        let cases: [Case]
    }

    func testEveryCase() throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: "conformance/conditions-value-from.json"))
        let fixture = try JSONDecoder().decode(Fixture.self, from: data)
        XCTAssertEqual(fixture.version, 1)
        XCTAssertEqual(
            Dictionary(grouping: fixture.cases, by: \.group).mapValues(\.count),
            ["unsupported": 11, "attribute": 46, "variable": 10, "feature": 10, "known": 5]
        )

        for testCase in fixture.cases {
            let name = testCase.name
            let diagnostics = ConcurrencyBox<[FeaturevisorDiagnostic]>([])
            let f = createFeaturevisor(FeaturevisorOptions(
                datafile: testCase.datafile,
                logLevel: .warn,
                onDiagnostic: { diagnostic in diagnostics.mutate { $0.append(diagnostic) } }
            ))
            defer { f.close() }

            // Twice, so the second answer comes from what the first left cached, and a
            // definition reports what it does not know once.
            for _ in 0..<2 {
                let evaluation = testCase.type == "flag"
                    ? f.evaluateFlag("subject", context: testCase.context)
                    : f.evaluateVariable("subject", context: testCase.context)
                for (field, expected) in testCase.expected {
                    switch field {
                    case "enabled": XCTAssertEqual(evaluation.enabled.map(AnyValue.bool), expected, "\(name): enabled")
                    case "ruleKey": XCTAssertEqual(evaluation.ruleKey.map(AnyValue.string), expected, "\(name): ruleKey")
                    case "reason": XCTAssertEqual(AnyValue.string(evaluation.reason.rawValue), expected, "\(name): reason")
                    case "variableValue": XCTAssertEqual(evaluation.variableValue, expected, "\(name): variableValue")
                    case "variableOverrideKey":
                        XCTAssertEqual(evaluation.variableOverrideKey.map(AnyValue.string), expected, "\(name): variableOverrideKey")
                    default: XCTFail("\(name): unexpected field \(field)")
                    }
                }
            }

            let reported = diagnostics.value
            let unsupported = reported.filter { $0.code == "condition_unsupported" }
            let expected = testCase.diagnostics ?? []
            XCTAssertEqual(unsupported.count, expected.count, "\(name): condition_unsupported diagnostics")
            for (actual, wanted) in zip(unsupported, expected) {
                XCTAssertEqual(actual.code, wanted.code, name)
                XCTAssertEqual(String(describing: actual.level), wanted.level, name)
                for (key, value) in wanted.details {
                    XCTAssertEqual(actual.details[key], value, "\(name): details.\(key)")
                }
                XCTAssertNotNil(actual.details["construct"]?.asString(), "\(name): details.construct")
            }
            // Any other warning or error would let a case expecting a flag off pass for the wrong
            // reason, except the error a case expecting reason error is about.
            let allowsError = testCase.expected["reason"] == .string("error")
            let others = reported.filter { diagnostic in
                diagnostic.code != "condition_unsupported" && !(allowsError && diagnostic.level == .error)
            }
            XCTAssertTrue(others.isEmpty, "\(name): other diagnostics \(others.map(\.code))")
        }
    }
}
