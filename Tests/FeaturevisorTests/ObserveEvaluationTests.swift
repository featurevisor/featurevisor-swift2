import Foundation
import XCTest
@testable import Featurevisor

/// The evaluation contract: every evaluation, a getter's or a package's, runs `beforeEvaluation`,
/// the evaluation, `afterEvaluation` and `observeEvaluation` once each. These hold what no fixture does.
final class ObserveEvaluationTests: XCTestCase {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private struct Seen: Equatable, CustomStringConvertible {
        let type: String
        let key: String?
        let reason: String
        let source: ObserveEvaluationOptions.Source
        var description: String { "\(type) \(key ?? "nil") \(reason) \(source.rawValue)" }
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
        "checkout": { "hash": "f3", "bucketBy": "userId", "traffic": [{ "key": "paying", "conditions": [{ "feature": "paid" }], "percentage": 100000 }] },
        "beta": {
          "hash": "f4", "bucketBy": "userId",
          "traffic": [{ "key": "light", "conditions": [{ "variable": "theme", "operator": "equals", "value": "light" }], "percentage": 100000 }]
        },
        "loop": { "hash": "f5", "bucketBy": "userId", "traffic": [{ "key": "self", "conditions": [{ "feature": "loop" }], "percentage": 100000 }] },
        "looping": { "hash": "f6", "bucketBy": "userId", "traffic": [{ "key": "loops", "conditions": [{ "feature": "loop" }], "percentage": 100000 }] },
        "b": { "hash": "f8", "bucketBy": "userId", "traffic": [{ "key": "r", "conditions": [{ "feature": "paid" }], "percentage": 100000 }] },
        "c": { "hash": "f9", "bucketBy": "userId", "traffic": [{ "key": "r", "conditions": [{ "feature": "paid" }], "percentage": 100000 }] },
        "a": { "hash": "f10", "bucketBy": "userId", "traffic": [{ "key": "r", "conditions": [{ "feature": "b" }, { "feature": "c" }], "percentage": 100000 }] },
        "twice": {
          "hash": "f7", "bucketBy": "userId",
          "traffic": [
            { "key": "first", "conditions": [{ "feature": "paid" }, { "attribute": "country", "operator": "equals", "value": "de" }], "percentage": 100000 },
            { "key": "second", "conditions": [{ "feature": "paid" }], "percentage": 100000 }
          ]
        }
      },
      "variables": { "theme": { "hash": "v1", "type": "string", "defaultValue": "light" } }
    }
    """

    private func datafile(revision: String = "1") throws -> DatafileContent {
        var datafile = try DatafileContent.fromJSON(Self.datafileJSON)
        datafile.revision = revision
        return datafile
    }

    /// The instances a test made, kept until it ends, since the module API holds its instance weakly.
    private var instances: [Featurevisor] = []

    override func tearDown() {
        for f in instances { f.close() }
        instances = []
        super.tearDown()
    }

    /// An instance with the modules, a package module last, the API it gets, and error diagnostics' codes.
    private func setup(_ modules: [FeaturevisorModule] = [], context: Context = ["userId": .string("user-1")]) throws
        -> (f: Featurevisor, api: FeaturevisorModuleApi, diagnostics: ConcurrencyBox<[String]>) {
        let diagnostics = ConcurrencyBox<[String]>([])
        let f = createFeaturevisor(FeaturevisorOptions(
            datafile: try datafile(),
            context: context,
            logLevel: .error,
            onDiagnostic: { diagnostic in diagnostics.mutate { $0.append(diagnostic.code) } }
        ))
        instances.append(f)
        for module in modules { f.addModule(module) }
        let box = ConcurrencyBox<FeaturevisorModuleApi?>(nil)
        f.addModule(FeaturevisorModule(name: "package", setup: { box.value = $0 }))
        return (f, try XCTUnwrap(box.value), diagnostics)
    }

    private func observer(_ seen: ConcurrencyBox<[Seen]>, name: String = "audit") -> FeaturevisorModule {
        FeaturevisorModule(name: name, observeEvaluation: { evaluation, options in
            seen.mutate { $0.append(Seen(type: evaluation.typeName, key: evaluation.key, reason: evaluation.reason.rawValue, source: options.source)) }
        })
    }

    private func count(_ code: String, _ diagnostics: ConcurrencyBox<[String]>) -> Int {
        diagnostics.value.filter { $0 == code }.count
    }

    // MARK: Observing

    func testSeesEveryApplicationReadOnceWithItsKeyAndTheContextAfterEveryBeforeEvaluation() throws {
        let seen = ConcurrencyBox<[Seen]>([])
        let regions = ConcurrencyBox<[AnyValue?]>([])
        let (f, _, _) = try setup([FeaturevisorModule(
            name: "audit",
            beforeEvaluation: { options in
                var next = options
                next.dependencies.context["region"] = .string("eu")
                return next
            },
            observeEvaluation: { evaluation, options in
                seen.mutate { $0.append(Seen(type: evaluation.typeName, key: evaluation.key, reason: evaluation.reason.rawValue, source: options.source)) }
                regions.mutate { $0.append(options.context["region"]) }
            }
        )])

        XCTAssertTrue(f.isEnabled("paid"))
        XCTAssertNotNil(f.getVariation("plain"))
        XCTAssertEqual(f.getVariable("plain", "limit"), .int(5))
        XCTAssertEqual(f.getVariable("theme"), .string("light"))

        XCTAssertEqual(seen.value.map(\.description), [
            "flag paid rule application",
            "variation plain allocated application",
            "variable plain variable_default application",
            "variable theme variable_default application",
        ])
        XCTAssertEqual(regions.value, Array(repeating: .string("eu"), count: 4))
    }

    func testSeesDependenciesAsEvaluationsOfTheirOwnBeforeTheOneThatAskedForThem() throws {
        let seen = ConcurrencyBox<[Seen]>([])
        let (f, _, _) = try setup([observer(seen)])

        XCTAssertTrue(f.isEnabled("checkout"))
        XCTAssertTrue(f.isEnabled("beta"))

        XCTAssertEqual(seen.value.map(\.description), [
            "flag paid rule dependency",
            "flag checkout rule application",
            "variable theme variable_default dependency",
            "flag beta rule application",
        ])
    }

    func testObservesADependencyReadTwiceOnceAndNeverOneThatFailedItsRequester() throws {
        let seen = ConcurrencyBox<[Seen]>([])
        let (f, _, diagnostics) = try setup([observer(seen)])

        // Two rules read `paid`, and the session remembers it.
        XCTAssertTrue(f.isEnabled("twice", ["country": .string("nl")]))
        // `loop` fails `looping`, which is observed with the error, and `loop` is not.
        XCTAssertFalse(f.isEnabled("looping"))

        XCTAssertEqual(seen.value.map(\.description), [
            "flag paid rule dependency",
            "flag twice rule application",
            "flag looping error application",
        ])
        XCTAssertEqual(count("evaluation_error", diagnostics), 1)
    }

    /// The memo compares every value a context can hold, so a dependency read twice is observed once
    /// whatever the context holds. JSON has no NaN or infinity, so no fixture can pin this.
    func testObservesADependencyReadTwiceOnceWhateverTheContextHolds() throws {
        var deep: AnyValue = .int(1)
        for _ in 0..<100 { deep = .array([deep]) }
        let values: [(String, AnyValue)] = [
            ("nan", .double(.nan)), ("infinity", .double(-.infinity)), ("negative zero", .double(-0.0)),
            ("deep", deep), ("wide", .array(Array(repeating: .string("x"), count: 5000))),
        ]
        for (name, value) in values {
            let seen = ConcurrencyBox<[Seen]>([])
            let (f, _, _) = try setup([observer(seen)], context: ["userId": .string("user-1"), "input": value])

            // `de` fails the first rule after it read `paid`, and the second reads it again.
            XCTAssertTrue(f.isEnabled("twice", ["country": .string("de")]), name)

            XCTAssertEqual(seen.value.map(\.description), ["flag paid rule dependency", "flag twice rule application"], name)
        }
    }

    /// The memo is keyed by the evaluation that reads a dependency, since a module may answer a
    /// shared dependency differently for each, so two evaluations that read it in one session each
    /// get it evaluated and observed, as in JavaScript.
    func testObservesADependencyOnceForEachEvaluationThatReadsIt() throws {
        let seen = ConcurrencyBox<[Seen]>([])
        let (f, _, _) = try setup([observer(seen)])

        XCTAssertTrue(f.isEnabled("a"))

        XCTAssertEqual(seen.value.map(\.description), [
            "flag paid rule dependency", "flag b rule dependency",
            "flag paid rule dependency", "flag c rule dependency",
            "flag a rule application",
        ])
    }

    func testSeesBulkReadsAsBulkAChildsIncludedAndAChildsOtherReadsAsApplication() throws {
        let seen = ConcurrencyBox<[Seen]>([])
        let (f, _, _) = try setup([observer(seen)])

        _ = f.getFeatureEvaluations([:], ["paid", "plain"])
        _ = f.getVariableEvaluations([:], ["theme"])
        let child = f.spawn(["userId": .string("user-2")])
        _ = child.isEnabled("paid")
        _ = child.getFeatureEvaluations([:], ["paid"])
        _ = child.getVariableEvaluations([:], ["theme"])

        XCTAssertEqual(seen.value.map { "\($0.type) \($0.key ?? "") \($0.source.rawValue)" }, [
            "flag paid bulk",
            // A variation only for the feature that has them.
            "flag plain bulk", "variation plain bulk", "variable plain bulk",
            "variable theme bulk",
            "flag paid application",
            "flag paid bulk",
            "variable theme bulk",
        ])
    }

    func testSeesWhatAnObserverReadsDuringABulkReadAsApplication() throws {
        let seen = ConcurrencyBox<[String]>([])
        let reading = ConcurrencyBox(false)
        let instance = ConcurrencyBox<Featurevisor?>(nil)
        let (f, _, _) = try setup([FeaturevisorModule(name: "reader", observeEvaluation: { evaluation, options in
            seen.mutate { $0.append("\(evaluation.typeName) \(evaluation.key ?? "") \(options.source.rawValue)") }
            // An observer that reads sees its own read, so it guards against reading again.
            if reading.value { return }
            reading.value = true
            _ = instance.value?.isEnabled("paid")
            reading.value = false
        })])
        instance.value = f

        _ = f.getFeatureEvaluations([:], ["paid"])

        XCTAssertEqual(seen.value, ["flag paid bulk", "flag paid application"])
    }

    func testSeesAnotherThreadsReadDuringABulkReadAsApplication() throws {
        let seen = ConcurrencyBox<[String]>([])
        let instance = ConcurrencyBox<Featurevisor?>(nil)
        let (f, _, _) = try setup([FeaturevisorModule(name: "reader", observeEvaluation: { evaluation, options in
            seen.mutate { $0.append("\(evaluation.key ?? "") \(options.source.rawValue)") }
            guard options.source == .bulk, let f = instance.value else { return }
            // Another thread reads while the bulk read waits in its observer.
            let done = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                _ = f.isEnabled("checkout")
                done.signal()
            }
            done.wait()
        })])
        instance.value = f

        _ = f.getFeatureEvaluations([:], ["plain"])

        XCTAssertEqual(seen.value, [
            "plain bulk", "paid dependency", "checkout application",
            "plain bulk", "paid dependency", "checkout application",
            "plain bulk", "paid dependency", "checkout application",
        ])
    }

    func testReadsTheObserversWhenObservingBeginsSoOneRemovedDuringAfterEvaluationDoesNotObserve() throws {
        let calls = ConcurrencyBox<[String]>([])
        let instance = ConcurrencyBox<Featurevisor?>(nil)
        let (f, api, _) = try setup([
            FeaturevisorModule(name: "remover", afterEvaluation: { evaluation, _ in
                instance.value?.removeModule("removed")
                return evaluation
            }),
            FeaturevisorModule(
                name: "removed",
                observeEvaluation: { _, _ in calls.mutate { $0.append("observe") } },
                close: { calls.mutate { $0.append("close") } }
            ),
        ])
        instance.value = f

        _ = f.isEnabled("paid")
        XCTAssertEqual(calls.value, ["close"])

        // A package's answer reads them when observing begins too.
        f.addModule(FeaturevisorModule(
            name: "removed",
            observeEvaluation: { _, _ in calls.mutate { $0.append("observe") } },
            close: { calls.mutate { $0.append("close") } }
        ))
        _ = api.evaluate(PackageEvaluationRequest(type: "test", key: "first")) { _ in PackageAnswer(reason: "answered") }
        XCTAssertEqual(calls.value, ["close", "close"])
    }

    func testAnObserverThatEvaluatesStartsASessionOfItsOwn() throws {
        let seen = ConcurrencyBox<[Seen]>([])
        let instance = ConcurrencyBox<Featurevisor?>(nil)
        let reading = ConcurrencyBox(false)
        let (f, _, diagnostics) = try setup([FeaturevisorModule(name: "reader", observeEvaluation: { evaluation, options in
            seen.mutate { $0.append(Seen(type: evaluation.typeName, key: evaluation.key, reason: evaluation.reason.rawValue, source: options.source)) }
            guard evaluation.key == "checkout", !reading.value else { return }
            reading.value = true
            // `paid` was read in the session that has ended, so it is evaluated, and observed, again.
            XCTAssertTrue(instance.value?.isEnabled("paid") ?? false)
            reading.value = false
        })])
        instance.value = f

        XCTAssertTrue(f.isEnabled("checkout"))

        XCTAssertEqual(seen.value.map(\.description), [
            "flag paid rule dependency",
            "flag checkout rule application",
            "flag paid rule application",
        ])
        XCTAssertEqual(diagnostics.value, [])
    }

    func testSeesWhatAfterEvaluationReturnedAndErrorsWhichAfterEvaluationNeverGets() throws {
        let after = ConcurrencyBox<[String]>([])
        let seen = ConcurrencyBox<[String]>([])
        let (f, _, diagnostics) = try setup([FeaturevisorModule(
            name: "kill switch",
            beforeEvaluation: { options in
                if options.type == .flag, options.featureKey == "plain" { throw Failure("boom") }
                return options
            },
            afterEvaluation: { evaluation, _ in
                after.mutate { $0.append("\(evaluation.typeName) \(evaluation.key ?? "")") }
                var changed = evaluation
                if evaluation.type == .flag { changed.enabled = false }
                return changed
            },
            observeEvaluation: { evaluation, _ in
                seen.mutate { $0.append("\(evaluation.key ?? "") \(evaluation.reason.rawValue) \(String(describing: evaluation.enabled))") }
            }
        )])

        XCTAssertFalse(f.isEnabled("paid"))
        XCTAssertFalse(f.isEnabled("plain"))

        XCTAssertEqual(after.value, ["flag paid"])
        XCTAssertEqual(seen.value, ["paid rule Optional(false)", "plain error nil"])
        XCTAssertEqual(diagnostics.value, ["evaluation_error"])
    }

    func testAnObserverThatThrowsIsReportedOncePerModuleAndDatafileAndTheObserversAfterItStillObserve() throws {
        let seen = ConcurrencyBox<[Seen]>([])
        let (f, _, diagnostics) = try setup([
            FeaturevisorModule(name: "broken", observeEvaluation: { evaluation, _ in
                if evaluation.key == "paid" { throw Failure("observer failed") }
            }),
            observer(seen),
        ])

        XCTAssertTrue(f.isEnabled("paid"))
        XCTAssertTrue(f.isEnabled("paid"))
        XCTAssertEqual(f.getVariable("theme"), .string("light"))
        XCTAssertEqual(seen.value.map(\.key), ["paid", "paid", "theme"])
        XCTAssertEqual(count("module_observer_error", diagnostics), 1)

        f.setDatafile(try datafile(revision: "2"), replace: true)
        XCTAssertTrue(f.isEnabled("paid"))
        XCTAssertTrue(f.isEnabled("paid"))
        XCTAssertEqual(count("module_observer_error", diagnostics), 2)
    }

    func testReportsAnObserversFailureWithTheModuleTheErrorAndTheEvaluationsTypeAndKey() throws {
        let reported = ConcurrencyBox<[FeaturevisorDiagnostic]>([])
        let f = createFeaturevisor(FeaturevisorOptions(
            datafile: try datafile(), context: ["userId": .string("user-1")], logLevel: .error,
            onDiagnostic: { diagnostic in reported.mutate { $0.append(diagnostic) } },
            modules: [FeaturevisorModule(name: "broken", observeEvaluation: { _, _ in throw Failure("observer failed") })]
        ))
        defer { f.close() }

        _ = f.getVariable("theme")

        let diagnostic = try XCTUnwrap(reported.value.first)
        XCTAssertEqual(diagnostic.code, "module_observer_error")
        XCTAssertEqual(diagnostic.level, .error)
        XCTAssertEqual(diagnostic.moduleName, "broken")
        XCTAssertEqual(diagnostic.originalError, "observer failed")
        XCTAssertEqual(diagnostic.details, ["type": .string("variable"), "key": .string("theme")])
    }

    func testAnObserverGetsTheCallersEvaluationAsAValueSoChangingItsCopyChangesNothing() throws {
        let (f, _, _) = try setup([FeaturevisorModule(name: "meddler", observeEvaluation: { evaluation, _ in
            var copy = evaluation
            copy.enabled = false
            copy.reason = .error
        })])

        let evaluation = f.evaluateFlag("paid")
        XCTAssertEqual(evaluation.enabled, true)
        XCTAssertEqual(evaluation.reason, .rule)
    }

    // MARK: Keys and names

    func testSetsKeyOnEveryEvaluationTheFeatureReadARedirectedOneIncludedAndAGlobalVariablesOwn() throws {
        let (f, _, _) = try setup([FeaturevisorModule(name: "redirect", beforeEvaluation: { options in
            var next = options
            if options.type == .flag, options.featureKey == "old" { next.featureKey = "paid" }
            return next
        })])

        XCTAssertEqual(f.evaluateFlag("paid").key, "paid")
        XCTAssertEqual(f.evaluateFlag("old").key, "paid")
        XCTAssertEqual(f.evaluateVariation("plain").key, "plain")
        XCTAssertEqual(f.evaluateVariable("plain", "limit").key, "plain")
        XCTAssertEqual(f.evaluateVariable("theme").key, "theme")
        XCTAssertNil(f.evaluateVariable("theme").featureKey)
        let missing = f.evaluateFlag("missing")
        XCTAssertEqual(missing.key, "missing")
        XCTAssertEqual(missing.reason, .featureNotFound)
    }

    func testNamesAFailedEvaluationAsASuccessfulOneWouldBeAfterEveryBeforeEvaluation() throws {
        let seen = ConcurrencyBox<[String]>([])
        let (f, _, _) = try setup([FeaturevisorModule(
            name: "redirect",
            beforeEvaluation: { options in
                var next = options
                next.dependencies.context["region"] = .string("eu")
                if options.featureKey == "paid" { next.featureKey = "loop" }
                return next
            },
            observeEvaluation: { evaluation, options in
                seen.mutate { $0.append("\(evaluation.key ?? "") \(evaluation.reason.rawValue) \(options.context["region"]?.asString() ?? "none")") }
            }
        )])

        let evaluation = f.evaluateFlag("paid")

        XCTAssertEqual(evaluation.reason, .error)
        XCTAssertEqual(evaluation.key, "loop")
        XCTAssertEqual(evaluation.featureKey, "loop")
        XCTAssertEqual(seen.value, ["loop error eu"])
    }

    func testABeforeEvaluationThatThrowsLeavesNoneOfItsPhasesChanges() throws {
        let seen = ConcurrencyBox<[String]>([])
        let (f, _, diagnostics) = try setup([
            FeaturevisorModule(name: "redirect", beforeEvaluation: { options in
                var next = options
                next.dependencies.context["region"] = .string("eu")
                if options.featureKey == "paid" { next.featureKey = "checkout" }
                return next
            }),
            FeaturevisorModule(
                name: "fails",
                beforeEvaluation: { options in
                    if options.featureKey == "checkout" { throw Failure("module failed") }
                    return options
                },
                observeEvaluation: { evaluation, options in
                    seen.mutate { $0.append("\(evaluation.key ?? "") \(evaluation.reason.rawValue) \(options.context["region"]?.asString() ?? "none")") }
                }
            ),
        ])

        let evaluation = f.evaluateFlag("paid")

        XCTAssertEqual(evaluation.key, "paid")
        XCTAssertEqual(evaluation.featureKey, "paid")
        XCTAssertEqual(evaluation.error, "module failed")
        XCTAssertEqual(seen.value, ["paid error none"])
        XCTAssertEqual(diagnostics.value, ["evaluation_error"])
    }

    func testPutsKeyInEveryDiagnosticsEvaluation() throws {
        let evaluations = ConcurrencyBox<[AnyValue]>([])
        let f = createFeaturevisor(FeaturevisorOptions(
            datafile: try datafile(), context: ["userId": .string("user-1")], logLevel: .debug,
            onDiagnostic: { diagnostic in
                if let evaluation = diagnostic.details["evaluation"] { evaluations.mutate { $0.append(evaluation) } }
            }
        ))
        defer { f.close() }

        _ = f.isEnabled("missing")
        _ = f.getVariable("plain", "nothing")
        _ = f.isEnabled("looping")

        let keys = evaluations.value.map { $0.asObject()?["key"]?.asString() }
        XCTAssertEqual(keys, ["missing", "plain", "looping"])
    }

    // MARK: The module API's evaluate and read

    func testEvaluateAnswersThroughEveryPhaseWithAnEvaluationBuiltFromTheAnswer() throws {
        let calls = ConcurrencyBox<[String]>([])
        let observed = ConcurrencyBox<[(Evaluation, ObserveEvaluationOptions)]>([])
        let (_, api, diagnostics) = try setup([FeaturevisorModule(
            name: "phases",
            beforeEvaluation: { options in
                calls.mutate { $0.append("before \(options.type.rawValue) \(options.entry?.type ?? "")") }
                var next = options
                next.dependencies.context["region"] = .string("eu")
                return next
            },
            afterEvaluation: { evaluation, options in
                calls.mutate { $0.append("after \(evaluation.typeName) \(options.entry?.key ?? "")") }
                return evaluation
            },
            observeEvaluation: { evaluation, options in
                calls.mutate { $0.append("observe \(evaluation.typeName)") }
                observed.mutate { $0.append((evaluation, options)) }
            }
        )])

        let evaluation = api.evaluate(PackageEvaluationRequest(type: "test", key: "first", context: ["plan": .string("pro")])) { scope in
            calls.mutate { $0.append("body") }
            return PackageAnswer(reason: "answered", details: .array([
                scope.context["region"] ?? .null, scope.context["plan"] ?? .null, .bool(try scope.matchConditions(.string("*"))),
            ]))
        }

        XCTAssertEqual(evaluation.type, .entry)
        XCTAssertEqual(evaluation.typeName, "test")
        XCTAssertEqual(evaluation.entry, DependencyEntry(type: "test", key: "first"))
        XCTAssertEqual(evaluation.key, "first")
        XCTAssertEqual(evaluation.reason, .package("answered"))
        XCTAssertEqual(evaluation.details, .array([.string("eu"), .string("pro"), .bool(true)]))
        XCTAssertNil(evaluation.error)
        XCTAssertEqual(calls.value, ["before entry test", "body", "after test first", "observe test"])
        XCTAssertEqual(observed.value.first?.1.source, .application)
        XCTAssertEqual(observed.value.first?.1.context["region"], .string("eu"))
        XCTAssertEqual(observed.value.first?.1.context["plan"], .string("pro"))
        XCTAssertEqual(observed.value.first?.0.details, evaluation.details)
        XCTAssertEqual(diagnostics.value, [])
    }

    func testAFailedConditionFailsTheAnswerOnceEvenWhenTheBodyCatchesIt() throws {
        let seen = ConcurrencyBox<[Seen]>([])
        let (_, api, diagnostics) = try setup([observer(seen)])
        var later: [String] = []

        let evaluation = api.evaluate(PackageEvaluationRequest(type: "test", key: "first")) { scope in
            // A package that catches broadly cannot answer in part.
            _ = try? scope.matchConditions(.array([.object(["feature": .string("loop")])]))
            do { _ = try scope.matchConditions(.string("*")) } catch { later.append(error.localizedDescription) }
            return PackageAnswer(reason: "answered")
        }

        XCTAssertEqual(evaluation.reason, .error)
        XCTAssertEqual(evaluation.key, "first")
        XCTAssertEqual(evaluation.error, "Circular evaluation requirement")
        XCTAssertNil(evaluation.details)
        XCTAssertEqual(later, ["Circular evaluation requirement"])
        XCTAssertEqual(count("evaluation_error", diagnostics), 1)
        XCTAssertEqual(seen.value.map(\.description), ["test first error application"])
    }

    func testAnErrorInTheBodyInBeforeEvaluationOrInAfterEvaluationAnswersErrorObserved() throws {
        let seen = ConcurrencyBox<[Seen]>([])
        let failIn = ConcurrencyBox("")
        let bodies = ConcurrencyBox(0)
        let (_, api, diagnostics) = try setup([FeaturevisorModule(
            name: "audit",
            beforeEvaluation: { options in
                if failIn.value == "before" { throw Failure("before failed") }
                return options
            },
            afterEvaluation: { evaluation, _ in
                if failIn.value == "after" { throw Failure("after failed") }
                return evaluation
            },
            observeEvaluation: { evaluation, options in
                seen.mutate { $0.append(Seen(type: evaluation.typeName, key: evaluation.key, reason: evaluation.reason.rawValue, source: options.source)) }
            }
        )])

        let answers = ["body", "before", "after"].map { phase -> Evaluation in
            failIn.value = phase
            return api.evaluate(PackageEvaluationRequest(type: "test", key: "first")) { _ in
                bodies.mutate { $0 += 1 }
                if phase == "body" { throw Failure("body failed") }
                return PackageAnswer(reason: "answered")
            }
        }

        XCTAssertEqual(answers.map(\.reason), [.error, .error, .error])
        XCTAssertEqual(answers.map(\.error), ["body failed", "before failed", "after failed"])
        // A failed beforeEvaluation leaves the body unrun.
        XCTAssertEqual(bodies.value, 2)
        XCTAssertEqual(count("evaluation_error", diagnostics), 3)
        XCTAssertEqual(seen.value.map(\.reason), ["error", "error", "error"])
    }

    func testAnAnsweredErrorFailsAsAThrownOneSoAfterEvaluationNeverGetsIt() throws {
        let seen = ConcurrencyBox<[Seen]>([])
        let after = ConcurrencyBox<[String]>([])
        let (_, api, diagnostics) = try setup([
            FeaturevisorModule(name: "after", afterEvaluation: { evaluation, _ in
                after.mutate { $0.append(evaluation.reason.rawValue) }
                return evaluation
            }),
            observer(seen),
        ])

        let evaluation = api.evaluate(PackageEvaluationRequest(type: "test", key: "first")) { _ in
            PackageAnswer(reason: "error", details: .object([:]))
        }

        XCTAssertEqual(evaluation.reason, .error)
        XCTAssertTrue(evaluation.error?.contains("Throw the error instead") ?? false, evaluation.error ?? "")
        XCTAssertNil(evaluation.details)
        XCTAssertEqual(count("evaluation_error", diagnostics), 1)
        XCTAssertEqual(after.value, [])
        XCTAssertEqual(seen.value.map(\.description), ["test first error application"])
    }

    func testReadReturnsTheBodysResultAsReleasedWithNoAfterEvaluationAndNothingObserved() throws {
        let calls = ConcurrencyBox<[String]>([])
        let (_, api, _) = try setup([FeaturevisorModule(
            name: "audit",
            afterEvaluation: { evaluation, _ in
                calls.mutate { $0.append("after") }
                return evaluation
            },
            observeEvaluation: { _, _ in calls.mutate { $0.append("observe") } }
        )])

        let result = api.read(PackageEvaluationRequest(type: "schema", key: "signUp", context: ["region": .string("eu")])) { scope in
            [String(scope.matchConditions(.string("*"))), scope.context["region"]?.asString() ?? ""]
        }

        XCTAssertEqual(result, ["true", "eu"])
        XCTAssertEqual(calls.value, [])
    }

    func testReadFailsOnlyTheConditionThatFailedWithOneEvaluationError() throws {
        let (_, api, diagnostics) = try setup()

        let result = api.read(PackageEvaluationRequest(type: "test", key: "first")) { scope in
            [scope.matchConditions(.array([.object(["feature": .string("loop")])])), scope.matchConditions(.string("*"))]
        }

        XCTAssertEqual(result, [false, true])
        XCTAssertEqual(count("evaluation_error", diagnostics), 1)
    }

    func testAReadWhoseBeforeEvaluationThrowsGoesOnWithTheOptionsFromBeforeIt() throws {
        let (_, api, diagnostics) = try setup([FeaturevisorModule(name: "fails", beforeEvaluation: { options in
            var next = options
            next.dependencies.context["region"] = .string("eu")
            if options.entry?.key == "first" { throw Failure("before failed") }
            return next
        })])

        let region = api.read(PackageEvaluationRequest(type: "test", key: "first")) { scope in scope.context["region"] }

        XCTAssertNil(region)
        XCTAssertEqual(diagnostics.value, ["evaluation_error"])
    }

    func testAnAnswerNamingOneOfTheSDKsReasonsIsThatReasonSoASwitchMatchesIt() throws {
        let (_, api, _) = try setup()

        let evaluation = api.evaluate(PackageEvaluationRequest(type: "test", key: "first")) { _ in
            PackageAnswer(reason: "feature_not_found")
        }

        guard case .featureNotFound = evaluation.reason else {
            return XCTFail("a switch does not match \(evaluation.reason)")
        }
        let own = api.evaluate(PackageEvaluationRequest(type: "test", key: "first")) { _ in PackageAnswer(reason: "answered") }
        guard case .package("answered") = own.reason else { return XCTFail("\(own.reason)") }
    }

    func testAFailedPackageEvaluationsDiagnosticReachesTheCallingModuleToo() throws {
        let heard = ConcurrencyBox<[FeaturevisorDiagnostic]>([])
        let (_, api, diagnostics) = try setup()
        api.onDiagnostic({ diagnostic in heard.mutate { $0.append(diagnostic) } }, options: FeaturevisorModuleDiagnosticOptions(logLevel: .error))

        let evaluation = api.evaluate(PackageEvaluationRequest(type: "test", key: "first")) { _ in throw Failure("body failed") }

        XCTAssertEqual(evaluation.reason, .error)
        XCTAssertEqual(diagnostics.value, ["evaluation_error"])
        XCTAssertEqual(heard.value.map(\.code), ["evaluation_error"])
        XCTAssertNil(heard.value.first?.module)
    }

    func testAnAPIWithNoInstanceAnswersAnErrorAsAThrownOne() {
        let api = FeaturevisorModuleApi(getRevision: { "stub" }, onDiagnostic: { _, _ in {} }, reportDiagnostic: { _ in })

        let evaluation = api.evaluate(PackageEvaluationRequest(type: "test", key: "first")) { _ in
            PackageAnswer(reason: "error", details: .object([:]))
        }

        XCTAssertEqual(evaluation.reason, .error)
        XCTAssertTrue(evaluation.error?.contains("Throw the error instead") ?? false, evaluation.error ?? "no error")
        XCTAssertNil(evaluation.details)
    }

    func testAnAPIWithNoInstanceAnswersWithoutModules() {
        let api = FeaturevisorModuleApi(getRevision: { "stub" }, onDiagnostic: { _, _ in {} }, reportDiagnostic: { _ in })

        let answered = api.evaluate(PackageEvaluationRequest(type: "test", key: "first")) { scope in
            PackageAnswer(reason: (try scope.matchConditions(.string("*"))) ? "matched" : "unmatched")
        }
        let failed = api.evaluate(PackageEvaluationRequest(type: "test", key: "first")) { _ in throw Failure("body failed") }

        XCTAssertEqual(answered.reason, .package("unmatched"))
        XCTAssertEqual(answered.key, "first")
        XCTAssertEqual(failed.reason, .error)
        XCTAssertEqual(failed.error, "body failed")
    }

    func testPackageEvaluationsFromManyThreadsObserveTheirOwn() throws {
        let seen = ConcurrencyBox<[String]>([])
        let (_, api, diagnostics) = try setup([FeaturevisorModule(name: "audit", observeEvaluation: { evaluation, options in
            seen.mutate { $0.append("\(evaluation.typeName) \(evaluation.key ?? "") \(options.source.rawValue)") }
        })])

        DispatchQueue.concurrentPerform(iterations: 64) { index in
            let evaluation = api.evaluate(PackageEvaluationRequest(type: "test", key: "entry-\(index % 4)")) { scope in
                PackageAnswer(reason: try scope.matchConditions(.array([.object(["feature": .string("paid")])])) ? "on" : "off")
            }
            XCTAssertEqual(evaluation.reason, .package("on"))
        }

        XCTAssertEqual(seen.value.filter { $0.hasPrefix("test") }.count, 64)
        XCTAssertEqual(seen.value.filter { $0 == "flag paid dependency" }.count, 64)
        XCTAssertTrue(seen.value.allSatisfy { !$0.hasSuffix("bulk") })
        XCTAssertEqual(diagnostics.value, [])
    }

    // MARK: Types

    func testAPackageEvaluationEncodesItsPackagesTypeAndReadsBackEqual() throws {
        var evaluation = Evaluation(type: .entry, reason: .package("invalid"))
        evaluation.entry = DependencyEntry(type: "schema", key: "signUp")
        evaluation.details = .object(["valid": .bool(false), "issues": .array([])])

        let data = try JSONEncoder().encode(evaluation)
        let wire = try JSONDecoder().decode(AnyValue.self, from: data)
        XCTAssertEqual(wire, .object([
            "type": .string("schema"), "key": .string("signUp"), "reason": .string("invalid"),
            "details": .object(["valid": .bool(false), "issues": .array([])]),
        ]))

        let decoded = try JSONDecoder().decode(Evaluation.self, from: data)
        XCTAssertEqual(decoded.type, .entry)
        XCTAssertEqual(decoded.typeName, "schema")
        XCTAssertEqual(decoded.entry, evaluation.entry)
        XCTAssertEqual(decoded.key, "signUp")
        XCTAssertEqual(decoded.reason, .package("invalid"))
        XCTAssertEqual(decoded.details, evaluation.details)
        XCTAssertEqual(try JSONDecoder().decode(AnyValue.self, from: JSONEncoder().encode(decoded)), wire)
    }

    func testAFeatureEvaluationWritesItsKeyAndReadsBackEqual() throws {
        let (f, _, _) = try setup()
        for evaluation in [f.evaluateFlag("paid"), f.evaluateVariable("theme")] {
            let wire = try JSONDecoder().decode(AnyValue.self, from: JSONEncoder().encode(evaluation))
            XCTAssertEqual(wire.asObject()?["key"], evaluation.key.map(AnyValue.string))
            let decoded = try JSONDecoder().decode(Evaluation.self, from: JSONEncoder().encode(evaluation))
            XCTAssertEqual(decoded.type, evaluation.type)
            XCTAssertEqual(decoded.key, evaluation.key)
            XCTAssertNil(decoded.entry)
            XCTAssertEqual(try JSONDecoder().decode(AnyValue.self, from: JSONEncoder().encode(decoded)), wire)
        }
    }

    func testAnEntryEvaluationWithoutAnEntryReadsBackEqual() throws {
        let evaluation = Evaluation(type: .entry, reason: .package("answered"))

        let data = try JSONEncoder().encode(evaluation)
        let decoded = try JSONDecoder().decode(Evaluation.self, from: data)

        XCTAssertEqual(decoded.type, .entry)
        XCTAssertNil(decoded.entry)
        XCTAssertNil(decoded.key)
        XCTAssertEqual(try JSONDecoder().decode(AnyValue.self, from: JSONEncoder().encode(decoded)), try JSONDecoder().decode(AnyValue.self, from: data))
    }

    func testReasonsAreTheSDKsOwnOrAPackagesByTheirText() {
        XCTAssertEqual(EvaluationReason(rawValue: "rule"), .rule)
        XCTAssertEqual(EvaluationReason(rawValue: "valid"), .package("valid"))
        XCTAssertEqual(EvaluationReason.package("valid").rawValue, "valid")
        XCTAssertEqual(EvaluationReason.package("rule"), .rule)
        XCTAssertEqual(EvaluationReason.package("rule").hashValue, EvaluationReason.rule.hashValue)
        XCTAssertNotEqual(EvaluationReason.package("valid"), .package("invalid"))
        XCTAssertNotEqual(EvaluationReason.rule, .forced)
    }

    // MARK: Ownership

    func testAModuleKeepsNoInstanceItWasAddedToAlive() throws {
        let module = FeaturevisorModule(name: "kept", setup: { _ in }, observeEvaluation: { _, _ in })
        weak var collected: Featurevisor?
        try autoreleasepool {
            let f = createFeaturevisor(FeaturevisorOptions(datafile: try datafile(), logLevel: .fatal, modules: [module]))
            _ = f.isEnabled("paid")
            collected = f
        }
        XCTAssertNil(collected)
        XCTAssertNotNil(module.observeEvaluation)
    }
}
