import Foundation
import XCTest
@testable import Featurevisor

/// Runs conformance/sdk-package-conditions.json: matchConditions with readers, as packages call it.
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
            let f = createFeaturevisor(FeaturevisorOptions(
                datafile: datafile,
                context: fixture["context"]?.asObject() ?? [:],
                logLevel: .fatal
            ))
            let api = ConcurrencyBox<FeaturevisorModuleApi?>(nil)
            f.addModule(FeaturevisorModule(name: "package", setup: { api.value = $0 }))
            let moduleApi = try XCTUnwrap(api.value)
            let conditions = try XCTUnwrap(object["conditions"])
            let context = object["context"]?.asObject() ?? [:]
            // An absent key reads as nothing, which differs from null.
            let options = object["input"]?.asObject().map { input in
                MatchConditionsOptions(readers: ["input": { path in input[path] }])
            }
            // Twice, so a cached answer is the answer.
            for _ in 0..<2 {
                let matched = options.map { moduleApi.matchConditions(conditions, context: context, options: $0) }
                    ?? moduleApi.matchConditions(conditions, context: context)
                XCTAssertEqual(matched, object["expected"] == .bool(true), name)
            }
            withExtendedLifetime(f) {}
        }
    }
}
