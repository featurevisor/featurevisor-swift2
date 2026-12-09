import Foundation
import XCTest
@testable import Featurevisor

/// Runs conformance/conditions-today.json: every operator compared with a literal value, with the
/// attribute matching, not matching, of another type, missing and null. Comparisons with a literal
/// keep these answers, whatever comparisons that read their other side do.
final class ConditionsTodayConformanceTests: XCTestCase {
    private struct Fixture: Decodable {
        struct Case: Decodable {
            let name: String
            let condition: Condition
            let context: Context
            let expected: Bool
        }
        let version: Int
        let cases: [Case]
    }

    func testEveryCaseThroughTheConditionMatcher() throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: "conformance/conditions-today.json"))
        let fixture = try JSONDecoder().decode(Fixture.self, from: data)
        XCTAssertEqual(fixture.version, 1)
        XCTAssertEqual(fixture.cases.count, 168)
        let reader = InstanceEvaluationDataProvider(datafile: TestFixtures.basicDatafile(), reportDiagnostic: { _ in })
        for testCase in fixture.cases {
            XCTAssertEqual(
                reader.allConditionsAreMatched(testCase.condition, context: testCase.context),
                testCase.expected,
                testCase.name
            )
        }
    }
}
