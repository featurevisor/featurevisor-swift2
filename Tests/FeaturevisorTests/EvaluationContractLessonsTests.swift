import Foundation
import XCTest
@testable import Featurevisor

/// The evaluation contract's later rules, and what the other ports taught, held in Swift: a failure
/// while evaluating, a new evaluation a module returns, failures in nested evaluations, diagnostics
/// every subscriber gets, the membership each phase reads, and state shared between threads.
final class EvaluationContractLessonsTests: XCTestCase {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private static let datafileJSON = """
    {
      "schemaVersion": "4", "revision": "1", "segments": {},
      "features": {
        "paid": { "hash": "f1", "bucketBy": "userId", "traffic": [{ "key": "everyone", "conditions": "*", "percentage": 100000 }] },
        "plain": {
          "hash": "f2", "bucketBy": "userId",
          "variations": [{ "value": "control" }, { "value": "treatment" }],
          "variablesSchema": { "limit": { "type": "integer", "defaultValue": 5 } },
          "traffic": [{ "key": "everyone", "conditions": "*", "percentage": 100000, "allocation": [{ "variation": "treatment", "range": [0, 100000] }] }]
        },
        "cyclic": {
          "hash": "f3", "bucketBy": "userId",
          "variations": [{ "value": "control" }, { "value": "treatment" }],
          "variablesSchema": { "limit": { "type": "integer", "defaultValue": 5 } },
          "traffic": [{ "key": "self", "conditions": [{ "feature": "cyclic" }], "percentage": 100000, "allocation": [{ "variation": "treatment", "range": [0, 100000] }] }]
        },
        "old": { "hash": "f4", "bucketBy": "userId", "deprecated": true, "traffic": [{ "key": "everyone", "conditions": "*", "percentage": 100000 }] },
        "loop": { "hash": "f5", "bucketBy": "userId", "traffic": [{ "key": "self", "conditions": [{ "feature": "loop" }], "percentage": 100000 }] },
        "unsafe": {
          "hash": "f6", "bucketBy": "userId",
          "traffic": [{ "key": "x", "conditions": [{ "variable": "obj", "path": ["__proto__"], "operator": "equals", "value": 1 }], "percentage": 100000 }]
        },
        "top": { "hash": "f7", "bucketBy": "userId", "traffic": [{ "key": "x", "conditions": [{ "feature": "unsafe" }], "percentage": 100000 }] },
        "twice": {
          "hash": "f8", "bucketBy": "userId",
          "traffic": [
            { "key": "first", "conditions": [{ "feature": "paid" }, { "attribute": "country", "operator": "equals", "value": "de" }], "percentage": 100000 },
            { "key": "second", "conditions": [{ "feature": "paid" }], "percentage": 100000 }
          ]
        }
      },
      "variables": {
        "theme": { "hash": "v1", "type": "string", "defaultValue": "light" },
        "obj": { "hash": "v2", "type": "object", "defaultValue": { "a": 1 } }
      }
    }
    """

    /// The instances a test made, kept until it ends, since the module API holds its instance weakly.
    private var instances: [Featurevisor] = []

    override func tearDown() {
        for f in instances { f.close() }
        instances = []
        super.tearDown()
    }

    /// An instance with the modules, a package module last, the API it gets, and the codes of the
    /// diagnostics at `level` and above.
    private func setup(
        _ modules: [FeaturevisorModule] = [],
        context: Context = ["userId": .string("user-1")],
        level: LogLevel = .error,
        onDiagnostic: (@Sendable (FeaturevisorDiagnostic) -> Void)? = nil
    ) throws -> (f: Featurevisor, api: FeaturevisorModuleApi, diagnostics: ConcurrencyBox<[String]>) {
        let diagnostics = ConcurrencyBox<[String]>([])
        let f = createFeaturevisor(FeaturevisorOptions(
            datafile: try DatafileContent.fromJSON(Self.datafileJSON),
            context: context,
            logLevel: level,
            onDiagnostic: { diagnostic in
                diagnostics.mutate { $0.append(diagnostic.code) }
                onDiagnostic?(diagnostic)
            }
        ))
        instances.append(f)
        for module in modules { f.addModule(module) }
        let box = ConcurrencyBox<FeaturevisorModuleApi?>(nil)
        f.addModule(FeaturevisorModule(name: "package", setup: { box.value = $0 }))
        return (f, try XCTUnwrap(box.value), diagnostics)
    }

    /// A module that records `type key reason source` for each observation and `type key` for
    /// each evaluation its `afterEvaluation` gets.
    private func recorder(_ seen: ConcurrencyBox<[String]>, _ after: ConcurrencyBox<[String]>, name: String = "recorder") -> FeaturevisorModule {
        FeaturevisorModule(
            name: name,
            afterEvaluation: { evaluation, _ in
                after.mutate { $0.append("\(evaluation.typeName) \(evaluation.key ?? "nil")") }
                return evaluation
            },
            observeEvaluation: { evaluation, options in
                seen.mutate { $0.append("\(evaluation.typeName) \(evaluation.key ?? "nil") \(evaluation.reason.rawValue) \(options.source.rawValue)") }
            }
        )
    }

    private func count(_ code: String, _ diagnostics: ConcurrencyBox<[String]>) -> Int {
        diagnostics.value.filter { $0 == code }.count
    }

    // MARK: A failure while evaluating

    /// An evaluation that fails while evaluating, as when a module's bucket key hook throws, never
    /// reaches `afterEvaluation`, keeps the call's default, and is reported once, a variation or a
    /// variable whose flag failed included (JavaScript `634f35df` and `447301bf`).
    func testAFailureWhileEvaluatingSkipsAfterEvaluationKeepsTheDefaultAndReportsOnce() throws {
        for hook in ["bucketKey", "bucketValue"] {
            let (seen, after) = (ConcurrencyBox<[String]>([]), ConcurrencyBox<[String]>([]))
            var failing = FeaturevisorModule(name: "bucketing")
            if hook == "bucketKey" {
                failing.bucketKey = { _ in throw Failure("bucket key failed") }
            } else {
                failing.bucketValue = { _ in throw Failure("bucket value failed") }
            }
            let (f, _, diagnostics) = try setup([failing, recorder(seen, after)])

            XCTAssertFalse(f.isEnabled("paid"), hook)
            XCTAssertEqual(f.getVariation("plain", [:], OverrideOptions(defaultVariationValue: "fallback")), "fallback", hook)
            XCTAssertEqual(f.getVariable("plain", "limit", [:], OverrideOptions(defaultVariableValue: .int(9))), .int(9), hook)
            let detailed = f.evaluateVariation("plain", options: OverrideOptions(defaultVariationValue: "fallback"))
            XCTAssertEqual(detailed.reason, .error, hook)
            XCTAssertEqual(detailed.variationValue, "fallback", hook)
            XCTAssertEqual(detailed.error, hook == "bucketKey" ? "bucket key failed" : "bucket value failed")
            XCTAssertNil(f.getVariation("plain"), hook)

            XCTAssertEqual(after.value, [], hook)
            XCTAssertEqual(seen.value, [
                "flag paid error application",
                "variation plain error application",
                "variable plain error application",
                "variation plain error application",
                "variation plain error application",
            ], hook)
            XCTAssertEqual(diagnostics.value, Array(repeating: "evaluation_error", count: 5), hook)
        }
    }

    /// A dependency's failure, such as a cycle, fails the whole call, which keeps no default, as in
    /// JavaScript.
    func testADependencyFailureKeepsNoDefault() throws {
        let (seen, after) = (ConcurrencyBox<[String]>([]), ConcurrencyBox<[String]>([]))
        let (f, _, diagnostics) = try setup([recorder(seen, after)])

        XCTAssertNil(f.getVariation("cyclic", [:], OverrideOptions(defaultVariationValue: "fallback")))
        XCTAssertNil(f.getVariable("cyclic", "limit", [:], OverrideOptions(defaultVariableValue: .int(9))))

        XCTAssertEqual(after.value, [])
        XCTAssertEqual(seen.value, ["variation cyclic error application", "variable cyclic error application"])
        XCTAssertEqual(diagnostics.value, ["evaluation_error", "evaluation_error"])
    }

    // MARK: A new evaluation a module returns

    /// A new evaluation a module returns without naming what it read keeps the key of what was
    /// evaluated, before the next module or an observer sees it (JavaScript `3ca2d333`). Swift's
    /// key follows the field that names the entry, so that field is filled in.
    func testANewEvaluationAModuleReturnsKeepsItsKeyBeforeAnythingSeesIt() throws {
        let (seen, after) = (ConcurrencyBox<[String]>([]), ConcurrencyBox<[String]>([]))
        let renamer = FeaturevisorModule(name: "renamer", afterEvaluation: { evaluation, _ in
            var fresh = Evaluation(type: evaluation.type, reason: evaluation.reason)
            fresh.enabled = evaluation.enabled
            fresh.variableValue = evaluation.variableValue
            fresh.details = evaluation.details
            return fresh
        })
        let (f, api, _) = try setup([renamer, recorder(seen, after)])

        let flag = f.evaluateFlag("paid")
        let variable = f.evaluateVariable("plain", "limit")
        let global = f.evaluateVariable("theme")
        let answer = api.evaluate(PackageEvaluationRequest(type: "test", key: "entry")) { _ in PackageAnswer(reason: "answered") }

        XCTAssertEqual([flag.key, variable.key, global.key, answer.key], ["paid", "plain", "theme", "entry"])
        XCTAssertEqual(flag.featureKey, "paid")
        XCTAssertNil(global.featureKey)
        XCTAssertEqual(answer.entry, DependencyEntry(type: "test", key: "entry"))
        XCTAssertEqual(after.value, ["flag paid", "variable plain", "variable theme", "test entry"])
        XCTAssertEqual(seen.value, [
            "flag paid rule application",
            "variable plain variable_default application",
            "variable theme variable_default application",
            "test entry answered application",
        ])
    }

    // MARK: Nested failures

    /// A composition that cannot be read, nested in another, fails the outer variable with one
    /// `evaluation_error`, and the variable that holds it is seen through what read it.
    func testANestedCompositionThatCannotBeReadFailsTheOuterCallOnce() throws {
        let seen = ConcurrencyBox<[String]>([])
        let codes = ConcurrencyBox<[String]>([])
        let f = createFeaturevisor(FeaturevisorOptions(
            datafile: try DatafileContent.fromJSON("""
            {"schemaVersion": "4", "revision": "1", "segments": {}, "features": {},
             "variables": {
               "base": {"hash": "b", "type": "string", "defaultValue": "x"},
               "inner": {"hash": "i", "type": "object", "compose": [{"key": "__proto__", "variable": "base"}]},
               "outer": {"hash": "o", "type": "object", "compose": [{"key": "a", "variable": "inner"}]}}}
            """),
            logLevel: .error,
            onDiagnostic: { diagnostic in codes.mutate { $0.append("\(diagnostic.code) \(diagnostic.details["variableKey"]?.asString() ?? "")") } },
            modules: [FeaturevisorModule(name: "observer", observeEvaluation: { evaluation, options in
                seen.mutate { $0.append("\(evaluation.typeName) \(evaluation.key ?? "nil") \(evaluation.reason.rawValue) \(options.source.rawValue)") }
            })]
        ))
        defer { f.close() }

        let evaluation = f.evaluateVariable("outer")

        XCTAssertEqual(evaluation.reason, .error)
        XCTAssertEqual(evaluation.error, "Invalid composition property")
        XCTAssertEqual(codes.value, ["evaluation_error outer"])
        XCTAssertEqual(seen.value, ["variable outer error application"])
    }

    // MARK: Diagnostics

    /// A failed condition in `read`, and in the module API's `matchConditions`, reaches every
    /// diagnostic subscriber, the calling module's own included, with no module named, as in
    /// JavaScript and as a failed `evaluate` does.
    func testReadAndMatchConditionsFailuresReachTheCallingModuleToo() throws {
        let heard = ConcurrencyBox<[FeaturevisorDiagnostic]>([])
        let (_, api, diagnostics) = try setup()
        api.onDiagnostic({ diagnostic in heard.mutate { $0.append(diagnostic) } }, options: FeaturevisorModuleDiagnosticOptions(logLevel: .error))
        let cycle: AnyValue = .array([.object(["feature": .string("loop")])])

        XCTAssertFalse(api.read(PackageEvaluationRequest(type: "test", key: "entry")) { scope in scope.matchConditions(cycle) })
        XCTAssertFalse(api.matchConditions(cycle, options: MatchConditionsOptions(type: "test", key: "entry")))

        XCTAssertEqual(diagnostics.value, ["evaluation_error", "evaluation_error"])
        XCTAssertEqual(heard.value.map(\.code), ["evaluation_error", "evaluation_error"])
        XCTAssertEqual(heard.value.map(\.module), [nil, nil])
        XCTAssertEqual(heard.value.map(\.originalError), ["Circular evaluation requirement", "Circular evaluation requirement"])
        XCTAssertEqual(heard.value.map(\.details), Array(repeating: ["type": .string("test"), "key": .string("entry")], count: 2))
    }
}
