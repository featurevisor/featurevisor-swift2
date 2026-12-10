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

    /// A dependency's failure, such as a cycle, fails the whole call, which answers the call's
    /// default, as in JavaScript.
    func testADependencyFailureAnswersTheCallsDefault() throws {
        let (seen, after) = (ConcurrencyBox<[String]>([]), ConcurrencyBox<[String]>([]))
        let (f, _, diagnostics) = try setup([recorder(seen, after)])

        XCTAssertEqual(f.getVariation("cyclic", [:], OverrideOptions(defaultVariationValue: "fallback")), "fallback")
        XCTAssertEqual(f.getVariable("cyclic", "limit", [:], OverrideOptions(defaultVariableValue: .int(9))), .int(9))
        XCTAssertNil(f.getVariation("cyclic"))

        XCTAssertEqual(after.value, [])
        XCTAssertEqual(seen.value, ["variation cyclic error application", "variable cyclic error application", "variation cyclic error application"])
        XCTAssertEqual(diagnostics.value, ["evaluation_error", "evaluation_error", "evaluation_error"])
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

    // MARK: Lessons of the other ports that already held

    /// A module changes options and evaluations by returning them. What it gets is its own copy,
    /// so a change it keeps reaches no one: the contract's rule that a module never writes into the
    /// ones it gets (JavaScript `7bbb9503` and `0bd8f8ca`) holds by Swift's value semantics.
    func testAModuleThatChangesWhatItGetsWithoutReturningItChangesNothing() throws {
        let contexts = ConcurrencyBox<[String]>([])
        let (f, _, _) = try setup([
            FeaturevisorModule(
                name: "keeper",
                beforeEvaluation: { options in
                    var mine = options
                    mine.dependencies.context["region"] = .string("eu")
                    mine.featureKey = "loop"
                    _ = mine
                    return options
                },
                afterEvaluation: { evaluation, _ in
                    var mine = evaluation
                    mine.enabled = false
                    mine.reason = .error
                    _ = mine
                    return evaluation
                },
                observeEvaluation: { _, options in
                    contexts.mutate { $0.append(options.context["region"]?.asString() ?? "none") }
                }
            ),
        ])

        let evaluations = f.getFeatureEvaluations([:], ["paid", "plain"])
        let flag = f.evaluateFlag("paid")

        XCTAssertEqual(evaluations["paid"]?.enabled, true)
        XCTAssertEqual(flag.enabled, true)
        XCTAssertEqual(flag.reason, .rule)
        XCTAssertEqual(flag.key, "paid")
        XCTAssertTrue(contexts.value.allSatisfy { $0 == "none" }, "\(contexts.value)")
    }

    /// A dependency that cannot be evaluated, such as one reading a variable at an unsafe path,
    /// fails the call that asked for it with one `evaluation_error`, and is seen through it.
    func testANestedRequirementThatFailsFailsTheCallOnceAndIsSeenThroughIt() throws {
        let (seen, after) = (ConcurrencyBox<[String]>([]), ConcurrencyBox<[String]>([]))
        let (f, _, diagnostics) = try setup([recorder(seen, after)])

        XCTAssertFalse(f.isEnabled("top"))

        XCTAssertEqual(diagnostics.value, ["evaluation_error"])
        XCTAssertEqual(seen.value, ["variable obj variable_default dependency", "flag top error application"])
    }

    /// Each phase reads the membership when it starts, so a module a diagnostic handler adds while
    /// the evaluation runs, or one another module adds in `beforeEvaluation`, sees that evaluation
    /// after and observes it.
    func testAModuleAddedWhileAnEvaluationRunsSeesItAfterAndObservesIt() throws {
        let (seen, after) = (ConcurrencyBox<[String]>([]), ConcurrencyBox<[String]>([]))
        let instance = ConcurrencyBox<Featurevisor?>(nil)
        let late = recorder(seen, after, name: "late")
        let (f, _, _) = try setup(level: .warn, onDiagnostic: { diagnostic in
            if diagnostic.code == "deprecated_feature" { instance.value?.addModule(late) }
        })
        instance.value = f

        XCTAssertTrue(f.isEnabled("old"))
        XCTAssertEqual(after.value, ["flag old"])
        XCTAssertEqual(seen.value, ["flag old rule application"])

        let (seenToo, afterToo) = (ConcurrencyBox<[String]>([]), ConcurrencyBox<[String]>([]))
        let added = ConcurrencyBox(false)
        let addedModule = recorder(seenToo, afterToo, name: "added")
        f.addModule(FeaturevisorModule(name: "adder", beforeEvaluation: { options in
            if !added.value {
                added.value = true
                instance.value?.addModule(addedModule)
            }
            return options
        }))
        XCTAssertTrue(f.isEnabled("paid"))
        XCTAssertEqual(afterToo.value, ["flag paid"])
        XCTAssertEqual(seenToo.value, ["flag paid rule application"])
    }

    /// A package evaluation is named by the request, whatever a module's `beforeEvaluation` puts in
    /// the options' `entry`, and its conditions read as the entry's own.
    func testAPackageEvaluationIsNamedByTheRequestWhateverAModuleReturns() throws {
        let (seen, after) = (ConcurrencyBox<[String]>([]), ConcurrencyBox<[String]>([]))
        let entries = ConcurrencyBox<[String]>([])
        let (_, api, _) = try setup([
            FeaturevisorModule(name: "renamer", beforeEvaluation: { options in
                var next = options
                if options.type == .entry { next.entry = DependencyEntry(type: "other", key: "renamed") }
                return next
            }, afterEvaluation: { evaluation, options in
                if options.type == .entry { entries.mutate { $0.append("\(options.entry?.type ?? "nil") \(options.entry?.key ?? "nil")") } }
                return evaluation
            }),
            recorder(seen, after),
        ])

        let evaluation = api.evaluate(PackageEvaluationRequest(type: "test", key: "entry")) { scope in
            PackageAnswer(reason: try scope.matchConditions(.array([.object(["feature": .string("paid")])])) ? "on" : "off")
        }

        XCTAssertEqual(evaluation.key, "entry")
        XCTAssertEqual(evaluation.typeName, "test")
        XCTAssertEqual(entries.value, ["test entry"])
        XCTAssertEqual(seen.value, ["flag paid rule dependency", "test entry on application"])
    }

    /// A module's name is held while its setup runs, so a module of the name its setup adds, or a
    /// diagnostic handler adds meanwhile, is refused as a duplicate and never sets up (JavaScript
    /// `a4dc75d2`).
    func testHoldsAModulesNameWhileItsSetupRunsSoNothingAddedMeanwhileCanTakeIt() throws {
        let setups = ConcurrencyBox<[String]>([])
        let instance = ConcurrencyBox<Featurevisor?>(nil)
        let only: @Sendable (String) -> FeaturevisorModule = { name in
            FeaturevisorModule(name: "only", setup: { _ in setups.mutate { $0.append(name) } })
        }
        let (f, _, diagnostics) = try setup(onDiagnostic: { diagnostic in
            if diagnostic.code == "custom" { instance.value?.addModule(only("handler")) }
        })
        instance.value = f

        let remove = f.addModule(FeaturevisorModule(name: "only", setup: { api in
            setups.mutate { $0.append("first") }
            instance.value?.addModule(only("second"))
            api.reportDiagnostic(FeaturevisorDiagnostic(level: .error, code: "custom", message: "custom"))
        }))

        XCTAssertEqual(setups.value, ["first"])
        XCTAssertEqual(diagnostics.value, ["duplicate_module", "custom", "duplicate_module"])
        XCTAssertNotNil(remove)
    }

    /// Eight threads adding modules of one name add one, and report the others as duplicates, even
    /// while the one added is still in its setup.
    func testOneModuleNameIsAddedOnceAcrossThreads() {
        let duplicates = ConcurrencyBox(0)
        let f = createFeaturevisor(FeaturevisorOptions(logLevel: .error, onDiagnostic: { diagnostic in
            if diagnostic.code == "duplicate_module" { duplicates.mutate { $0 += 1 } }
        }))
        defer { f.close() }
        let added = ConcurrencyBox(0)
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            let module = FeaturevisorModule(name: "same", setup: { _ in usleep(2000) })
            if f.addModule(module) != nil { added.mutate { $0 += 1 } }
        }
        XCTAssertEqual(added.value, 1)
        XCTAssertEqual(duplicates.value, 7)
    }

    /// Merges into an instance's or a child's context from many threads all land.
    func testContextMergesFromManyThreadsAllLand() {
        let f = createFeaturevisor(FeaturevisorOptions(context: ["userId": .string("user-1")], logLevel: .fatal))
        defer { f.close() }
        let child = f.spawn(["child": .bool(true)])
        DispatchQueue.concurrentPerform(iterations: 64) { index in
            f.setContext(["k\(index)": .int(index)])
            child.setContext(["c\(index)": .int(index)])
        }
        let context = f.getContext()
        XCTAssertEqual(context.count, 65)
        XCTAssertEqual(child.getContext().keys.filter { $0.hasPrefix("c") && $0 != "child" }.count, 64)
        XCTAssertEqual(context["k63"], .int(63))
    }

    /// A context of nothing still has a memo, so a dependency read twice in one evaluation is
    /// observed once, as with any other context.
    func testAnEmptyContextStillHasAMemo() throws {
        let (seen, after) = (ConcurrencyBox<[String]>([]), ConcurrencyBox<[String]>([]))
        let (f, _, _) = try setup([recorder(seen, after)], context: [:])

        XCTAssertTrue(f.isEnabled("twice"))

        XCTAssertEqual(seen.value, ["flag paid rule dependency", "flag twice rule application"])
        XCTAssertEqual(after.value, ["flag paid", "flag twice"])
    }
}
