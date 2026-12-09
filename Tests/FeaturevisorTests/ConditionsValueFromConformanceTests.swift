import Foundation
import XCTest
@testable import Featurevisor

/// Runs conformance/conditions-value-from.json: comparisons whose other side is read through
/// `valueFrom`, conditions this SDK does not know failing closed, updates applied after the
/// first evaluations, and malformed comparisons, which do not match and never fail the
/// evaluation. Each datafile is decoded as an application decodes one, so a construct
/// written for a newer release must not fail the datafile.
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
            /// Datafiles applied in turn after the first evaluations, each followed by two more.
            let updates: [Update]?
            /// Codes of warnings the case accepts any number of times, or not at all, since
            /// whether to warn is each SDK's choice.
            let tolerated: [String]?
        }
        struct Update: Decodable {
            let datafile: DatafileContent
            let replace: Bool
            let expected: [String: AnyValue]
            let diagnostics: [ExpectedDiagnostic]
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
        XCTAssertEqual(fixture.version, 3)
        XCTAssertEqual(Set(fixture.cases.map(\.name)).count, fixture.cases.count, "every case named once")
        XCTAssertEqual(
            Dictionary(grouping: fixture.cases, by: \.group).mapValues(\.count),
            ["unsupported": 11, "attribute": 46, "variable": 10, "feature": 10, "known": 5, "update": 6, "malformed": 24]
        )
        XCTAssertEqual(fixture.cases.reduce(0) { $0 + ($1.updates?.count ?? 0) }, 13)

        for testCase in fixture.cases {
            let diagnostics = ConcurrencyBox<[FeaturevisorDiagnostic]>([])
            let f = createFeaturevisor(FeaturevisorOptions(
                datafile: testCase.datafile,
                logLevel: .warn,
                onDiagnostic: { diagnostic in diagnostics.mutate { $0.append(diagnostic) } }
            ))
            defer { f.close() }

            // Diagnostics belong to the step running now: the case itself, then each of its
            // updates from the moment it is applied, its loading included.
            func check(_ name: String, type: String, context: Context, expected: [String: AnyValue], wanted: [Fixture.ExpectedDiagnostic], since start: Int) {
                // Twice, so the second answer comes from what the first left cached, and a
                // definition reports what it does not know once.
                for _ in 0..<2 {
                    let evaluation = type == "flag"
                        ? f.evaluateFlag("subject", context: context)
                        : f.evaluateVariable("subject", context: context)
                    for (field, value) in expected {
                        switch field {
                        case "enabled": XCTAssertEqual(evaluation.enabled.map(AnyValue.bool), value, "\(name): enabled")
                        case "ruleKey": XCTAssertEqual(evaluation.ruleKey.map(AnyValue.string), value, "\(name): ruleKey")
                        case "reason": XCTAssertEqual(AnyValue.string(evaluation.reason.rawValue), value, "\(name): reason")
                        case "variableValue": XCTAssertEqual(evaluation.variableValue, value, "\(name): variableValue")
                        case "variableOverrideKey":
                            XCTAssertEqual(evaluation.variableOverrideKey.map(AnyValue.string), value, "\(name): variableOverrideKey")
                        default: XCTFail("\(name): unexpected field \(field)")
                        }
                    }
                }

                let reported = Array(diagnostics.value.dropFirst(start))
                let unsupported = reported.filter { $0.code == "condition_unsupported" }
                XCTAssertEqual(unsupported.count, wanted.count, "\(name): condition_unsupported diagnostics")
                for (actual, wanted) in zip(unsupported, wanted) {
                    XCTAssertEqual(actual.code, wanted.code, name)
                    XCTAssertEqual(String(describing: actual.level), wanted.level, name)
                    for (key, value) in wanted.details {
                        XCTAssertEqual(actual.details[key], value, "\(name): details.\(key)")
                    }
                    XCTAssertNotNil(actual.details["construct"]?.asString(), "\(name): details.construct")
                }
                // Any other warning or error would let a case expecting a flag off pass for the
                // wrong reason, except the error a step expecting reason error is about and the
                // warnings the case tolerates.
                let allowsError = expected["reason"] == .string("error")
                let tolerated = Set(testCase.tolerated ?? [])
                let others = reported.filter { diagnostic in
                    diagnostic.code != "condition_unsupported"
                        && !(allowsError && diagnostic.level == .error)
                        && !(diagnostic.level == .warn && tolerated.contains(diagnostic.code))
                }
                XCTAssertTrue(others.isEmpty, "\(name): other diagnostics \(others.map(\.code))")
            }

            check(testCase.name, type: testCase.type, context: testCase.context, expected: testCase.expected, wanted: testCase.diagnostics ?? [], since: 0)
            for (index, update) in (testCase.updates ?? []).enumerated() {
                let start = diagnostics.value.count
                XCTAssertTrue(f.setDatafile(update.datafile, replace: update.replace), "\(testCase.name), update \(index + 1): loaded")
                check(
                    "\(testCase.name), update \(index + 1)",
                    type: testCase.type,
                    context: testCase.context,
                    expected: update.expected,
                    wanted: update.diagnostics,
                    since: start
                )
            }
        }
    }
}
