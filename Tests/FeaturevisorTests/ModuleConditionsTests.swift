import Foundation
import XCTest
@testable import Featurevisor

/// matchConditions on the module API, as the JavaScript SDK's moduleConditions.spec.ts pins it.
final class ModuleConditionsTests: XCTestCase {
    private let datafile = #"""
    {"schemaVersion":"4","revision":"1",
     "segments":{
       "dutch":{"hash":"d1","conditions":[{"attribute":"country","operator":"equals","value":"nl"}]},
       "payingDutch":{"hash":"p1","conditions":{"and":["dutch",{"feature":"paid"}]}}},
     "features":{"paid":{"hash":"f1","bucketBy":"userId","traffic":[{"key":"everyone","conditions":"*","percentage":100000}]}},
     "variables":{}}
    """#

    /// The instance is kept for the test, since a module API holds it weakly.
    private var instance: Featurevisor?

    private func setup(_ modules: [FeaturevisorModule] = []) throws -> (FeaturevisorModuleApi, ConcurrencyBox<[String]>) {
        let diagnostics = ConcurrencyBox<[String]>([])
        let f = createFeaturevisor(FeaturevisorOptions(
            datafile: try DatafileContent.fromJSON(datafile),
            context: ["country": .string("nl")],
            logLevel: .error,
            onDiagnostic: { diagnostic in diagnostics.mutate { $0.append(diagnostic.code) } }
        ))
        instance = f
        for module in modules { f.addModule(module) }
        let api = ConcurrencyBox<FeaturevisorModuleApi?>(nil)
        f.addModule(FeaturevisorModule(name: "@featurevisor/schemas", setup: { api.value = $0 }))
        return (try XCTUnwrap(api.value), diagnostics)
    }

    private func json(_ text: String) throws -> AnyValue {
        try JSONDecoder().decode(AnyValue.self, from: Data(text.utf8))
    }

    func testAnswersAttributesSegmentsAndFeatureLeavesWithTheInstancesEngine() throws {
        let (api, diagnostics) = try setup()
        XCTAssertTrue(api.matchConditions(.string("*")))
        XCTAssertTrue(api.matchConditions(try json(#"[{"attribute":"country","operator":"equals","value":"nl"}]"#)))
        XCTAssertFalse(api.matchConditions(.string("dutch"), context: ["country": .string("de")]))
        XCTAssertTrue(api.matchConditions(.string("payingDutch")))
        XCTAssertFalse(api.matchConditions(try json(#"{"not":[{"feature":"paid"}]}"#)))
        // Conditions as JSON text, as Core writes them by default.
        XCTAssertTrue(api.matchConditions(.string(#"["dutch"]"#)))
        XCTAssertEqual(diagnostics.value, [])
    }

    func testReadsLeavesOnlyThePackageKnowsThroughItsReaders() throws {
        let (api, _) = try setup()
        let value = ConcurrencyBox<[String: AnyValue]>(["accountType": .string("business"), "password": .string("a"), "confirm": .string("a")])
        let readers = MatchConditionsOptions(readers: ["input": { path in value.value[path] }])

        XCTAssertTrue(api.matchConditions(try json(#"{"and":["dutch",{"input":"accountType","operator":"equals","value":"business"}]}"#), options: readers))
        let same = try json(#"{"input":"confirm","operator":"equals","valueFrom":{"input":"password"}}"#)
        XCTAssertTrue(api.matchConditions(same, options: readers))
        value.mutate { $0["confirm"] = .string("b") }
        XCTAssertFalse(api.matchConditions(same, options: readers))
        // `value` is always a value, even an object naming a reader.
        value.mutate { $0["confirm"] = .string("a") }
        XCTAssertFalse(api.matchConditions(try json(#"{"input":"confirm","operator":"equals","value":{"input":"password"}}"#), options: readers))
        // A pattern read from a value never runs.
        XCTAssertFalse(api.matchConditions(try json(#"{"input":"confirm","operator":"matches","valueFrom":{"input":"password"}}"#), options: readers))
        // An attribute on the other side is read from the context, and a source nobody knows never matches.
        XCTAssertFalse(api.matchConditions(try json(#"{"input":"confirm","operator":"equals","valueFrom":{"attribute":"country"}}"#), options: readers))
        XCTAssertTrue(api.matchConditions(try json(#"{"input":"confirm","operator":"notEquals","valueFrom":{"attribute":"country"}}"#), options: readers))
        XCTAssertFalse(api.matchConditions(try json(#"{"not":[{"input":"confirm","operator":"equals","valueFrom":{"session":"country"}}]}"#), options: readers))
        // Without a reader for its kind, a leaf does not match.
        XCTAssertFalse(api.matchConditions(try json(#"{"input":"accountType","operator":"equals","value":"business"}"#)))
        // Absent differs from null.
        XCTAssertTrue(api.matchConditions(try json(#"{"input":"missing","operator":"notExists"}"#), options: readers))
        XCTAssertFalse(api.matchConditions(try json(#"{"input":"missing","operator":"isNull"}"#), options: readers))
        // Without a value to compare, JavaScript compares with undefined, which only an absent read equals.
        value.mutate { $0["nothing"] = .null }
        XCTAssertTrue(api.matchConditions(try json(#"{"input":"missing","operator":"equals"}"#), options: readers))
        XCTAssertFalse(api.matchConditions(try json(#"{"input":"nothing","operator":"equals"}"#), options: readers))
        XCTAssertTrue(api.matchConditions(try json(#"{"input":"nothing","operator":"notEquals"}"#), options: readers))
        XCTAssertFalse(api.matchConditions(try json(#"{"input":"nothing","operator":"equals","valueFrom":{"input":"missing"}}"#), options: readers))
        // A list compared with nothing neither includes it nor leaves it out.
        value.mutate { $0["tags"] = .array([.string("a"), .null]) }
        XCTAssertFalse(api.matchConditions(try json(#"{"input":"tags","operator":"includes"}"#), options: readers))
        XCTAssertFalse(api.matchConditions(try json(#"{"input":"tags","operator":"notIncludes"}"#), options: readers))
    }

    func testFeatureLeavesReachModulesAsDependenciesOfThePackagesEntry() throws {
        let seen = ConcurrencyBox<[String]>([])
        let observer = FeaturevisorModule(name: "observer", afterEvaluation: { evaluation, options in
            let entry = options.dependencyOf?.entry
            seen.mutate { $0.append("\(evaluation.featureKey ?? "") for \(entry?.type ?? "") \(entry?.key ?? "")") }
            return evaluation
        })
        let (api, _) = try setup([observer])
        XCTAssertTrue(api.matchConditions(try json(#"[{"feature":"paid"}]"#), options: MatchConditionsOptions(type: "schema", key: "signUp")))
        XCTAssertEqual(seen.value, ["paid for schema signUp"])
    }

    func testEvaluateRunsTheModulesForTheEntryAsAGetterDoesAndAnswersInOneSession() throws {
        let before = ConcurrencyBox<[String]>([])
        let after = ConcurrencyBox<[String]>([])
        let geo = FeaturevisorModule(
            name: "geo",
            beforeEvaluation: { options in
                if options.type == .entry, let entry = options.entry {
                    let country = options.dependencies.context["country"]?.asString() ?? ""
                    before.mutate { $0.append("\(entry.type) \(entry.key ?? "") \(country)") }
                }
                // A module that adds context, as one reading a request's country would.
                var updated = options
                updated.dependencies.context["country"] = .string("nl")
                return updated
            },
            afterEvaluation: { evaluation, options in
                let parent = options.dependencyOf
                after.mutate { $0.append("\(evaluation.featureKey ?? "") for \(parent?.type.rawValue ?? "") \(parent?.entry?.type ?? "") \(parent?.entry?.key ?? "")") }
                return evaluation
            }
        )
        let (api, _) = try setup([geo])

        let result = api.evaluate(PackageEvaluationRequest(type: "schema", key: "signUp", context: ["country": .string("de")])) { scope in
            [
                scope.context["country"]?.asString() ?? "",
                String(scope.matchConditions(.string("dutch"))),
                String(scope.matchConditions(try! json(#"[{"feature":"paid"}]"#))),
                String(scope.matchConditions(.string("payingDutch"))),
            ]
        }

        XCTAssertEqual(result, ["nl", "true", "true", "true"])
        XCTAssertEqual(before.value, ["schema signUp de"])
        // The feature is read once in the evaluation's session, for the entry.
        XCTAssertEqual(after.value, ["paid for entry schema signUp"])
    }

    func testAConditionThatCannotBeAnsweredReportsEvaluationErrorAndDoesNotMatch() throws {
        // A segment that requires itself cannot be answered.
        let cyclic = #"{"schemaVersion":"4","revision":"2","segments":{"loop":{"hash":"l1","conditions":{"and":["loop",{"feature":"paid"}]}}},"features":{"paid":{"hash":"f1","bucketBy":"userId","traffic":[{"key":"everyone","conditions":"*","percentage":100000}]}},"variables":{}}"#
        let diagnostics = ConcurrencyBox<[String]>([])
        let f = createFeaturevisor(FeaturevisorOptions(
            datafile: try DatafileContent.fromJSON(cyclic),
            logLevel: .error,
            onDiagnostic: { diagnostic in diagnostics.mutate { $0.append(diagnostic.code) } }
        ))
        let api = ConcurrencyBox<FeaturevisorModuleApi?>(nil)
        f.addModule(FeaturevisorModule(name: "@featurevisor/schemas", setup: { api.value = $0 }))
        XCTAssertFalse(try XCTUnwrap(api.value).matchConditions(.string("loop"), options: MatchConditionsOptions(type: "schema", key: "signUp")))
        XCTAssertEqual(diagnostics.value, ["evaluation_error"])
    }

    func testJSONTextThatDoesNotParseIsReportedOnEveryCall() throws {
        let (api, diagnostics) = try setup()
        XCTAssertFalse(api.matchConditions(.string(#"{"attribute":"#)))
        XCTAssertFalse(api.matchConditions(.string(#"{"attribute":"#)))
        XCTAssertEqual(diagnostics.value, ["conditions_parse_error", "conditions_parse_error"])
    }

    func testAModuleWithoutHooksTakesNoPartInEvaluations() throws {
        let (_, _) = try setup()
        let f = try XCTUnwrap(instance)
        let calls = ConcurrencyBox(0)
        f.addModule(FeaturevisorModule(name: "observer", afterEvaluation: { evaluation, _ in
            calls.mutate { $0 += 1 }
            return evaluation
        }))
        XCTAssertTrue(f.isEnabled("paid"))
        // The schemas module has no hooks, so only the observer runs, once.
        XCTAssertEqual(calls.value, 1)
    }
}
