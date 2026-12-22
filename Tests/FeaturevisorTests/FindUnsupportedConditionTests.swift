import XCTest
@testable import Featurevisor

final class FindUnsupportedConditionTests: XCTestCase {
    private final class Held: @unchecked Sendable { var api: FeaturevisorModuleApi? }

    func testNamesAConstructTheSDKDoesNotKnowWithoutReportingIt() throws {
        let held = Held()
        let diagnostics = Held2()
        let f = createFeaturevisor(FeaturevisorOptions(
            datafile: try DatafileContent.fromJSON(#"{"schemaVersion":"4","revision":"1","segments":{},"features":{}}"#),
            logLevel: .debug,
            onDiagnostic: { diagnostics.codes.append($0.code) }
        ))
        _ = f.addModule(FeaturevisorModule(setup: { held.api = $0 }))
        let api = try XCTUnwrap(held.api)
        let readers: [String: ConditionReader] = ["input": { _ in nil }]
        let within = try JSONDecoder().decode(AnyValue.self, from: Data(#"[{"attribute":"plan","operator":"within","value":[1,2]}]"#.utf8))
        let age = try JSONDecoder().decode(AnyValue.self, from: Data(#"[{"input":"age","operator":"equals","value":1}]"#.utf8))

        XCTAssertEqual(api.findUnsupportedCondition(within), "operator within")
        XCTAssertEqual(api.findUnsupportedCondition(age), "comparison input, operator, value")
        XCTAssertNil(api.findUnsupportedCondition(age, readers: readers))
        XCTAssertEqual(api.findUnsupportedCondition(.string(#"{"and":["dutch",{"attribute":"plan","operator":"within","value":[]}]}"#)), "operator within")
        XCTAssertNil(api.findUnsupportedCondition(.string("dutch")))
        XCTAssertNil(api.findUnsupportedCondition(.string("*")))
        XCTAssertTrue(diagnostics.codes.filter { $0 == "condition_unsupported" }.isEmpty)
    }

    private final class Held2: @unchecked Sendable { var codes: [String] = [] }
}
