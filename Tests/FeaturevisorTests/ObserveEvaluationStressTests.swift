import Foundation
import XCTest
@testable import Featurevisor

/// Observers and package answers from many threads while modules and datafiles change, and an
/// observer that changes the instance it observes, for Thread Sanitizer. From the port's review.
final class ObserveEvaluationStressTests: XCTestCase {
    private static let datafileJSON = """
    {
      "schemaVersion": "4", "revision": "1", "segments": {},
      "features": {
        "d": { "hash": "fd", "bucketBy": "userId", "traffic": [{ "key": "all", "conditions": "*", "percentage": 100000 }] },
        "b": { "hash": "fb", "bucketBy": "userId", "variations": [{ "value": "x" }, { "value": "y" }],
               "variablesSchema": { "v": { "type": "integer", "defaultValue": 1 } },
               "traffic": [{ "key": "r", "conditions": [{ "feature": "d" }], "percentage": 100000, "allocation": [{ "variation": "x", "range": [0, 100000] }] }] }
      },
      "variables": { "g": { "hash": "g1", "type": "string", "defaultValue": "z" } }
    }
    """

    struct Boom: Error {}

    /// Every kind of read on reader threads, a child's and a package's included, while writer
    /// threads replace and merge the datafile, change the context, and add and remove modules whose
    /// observers throw. Each writer's rounds are counted and must reach a minimum while readers run,
    /// and each reader must see exactly its own application and bulk reads, round after round,
    /// whatever the others do. Dependencies may be read again when a writer changes what the memo
    /// compares, so they are counted as at least what one round reads.
    func testEverythingAtOnceWithCountedWriterRoundsAndEachReadersOwnObservations() throws {
        let datafile = try DatafileContent.fromJSON(Self.datafileJSON)
        let readers = 4, rounds = 40, writers = 4, minimumRounds = 30
        let reports = ConcurrencyBox(0)
        let f = createFeaturevisor(FeaturevisorOptions(datafile: datafile, context: ["userId": .string("u")], logLevel: .error,
            onDiagnostic: { d in if d.code == "module_observer_error" { reports.mutate { $0 += 1 } } }))
        defer { f.close() }
        // What each reader observed, by `type key source`, keyed by the reader its context names.
        let seen = ConcurrencyBox<[Int: [String: Int]]>([:])
        f.addModule(FeaturevisorModule(name: "thrower", observeEvaluation: { _, _ in throw Boom() }))
        f.addModule(FeaturevisorModule(name: "counter", afterEvaluation: { e, _ in e }, observeEvaluation: { evaluation, options in
            guard let reader = options.context["reader"]?.asInt() else { return }
            let line = "\(evaluation.typeName) \(evaluation.key ?? "nil") \(options.source.rawValue)"
            seen.mutate { $0[reader, default: [:]][line, default: 0] += 1 }
        }))
        let box = ConcurrencyBox<FeaturevisorModuleApi?>(nil)
        f.addModule(FeaturevisorModule(name: "package", setup: { box.value = $0 }))
        let api = try XCTUnwrap(box.value)

        @Sendable func round(_ reader: Int) {
            let context: Context = ["reader": .int(reader)]
            XCTAssertTrue(f.isEnabled("b", context))
            XCTAssertEqual(f.getVariation("b", context), "x")
            XCTAssertEqual(f.getVariable("b", "v", context), .int(1))
            XCTAssertEqual(f.getVariable("g", context), .string("z"))
            XCTAssertEqual(f.getFeatureEvaluations(context, ["b", "d"])["b"]?.variation, "x")
            let child = f.spawn(context)
            XCTAssertEqual(child.getVariableEvaluations()["g"], .string("z"))
            XCTAssertTrue(child.isEnabled("d"))
            let answer = api.evaluate(PackageEvaluationRequest(type: "t", key: "k", context: context)) { scope in
                PackageAnswer(reason: try scope.matchConditions(.array([.object(["feature": .string("d")])])) ? "on" : "off")
            }
            XCTAssertEqual(answer.reason, .package("on"))
        }

        // One round alone says what a round reads.
        round(-1)
        let expected = try XCTUnwrap(seen.value[-1])
        let own = expected.filter { !$0.key.hasSuffix(" dependency") }
        XCTAssertTrue(own.keys.contains("flag b bulk") && own.keys.contains("t k application"), "\(own)")

        let done = ConcurrencyBox(false)
        let writerRounds = ConcurrencyBox([Int](repeating: 0, count: writers))
        let start = DispatchSemaphore(value: 0)
        let group = DispatchGroup()
        for writer in 0..<writers {
            group.enter()
            Thread.detachNewThread {
                start.wait()
                var count = 0
                while !done.value || count < minimumRounds {
                    count += 1
                    switch writer {
                    case 0:
                        var next = datafile
                        next.revision = "r\(count)"
                        f.setDatafile(next, replace: true)
                    case 1:
                        f.setDatafile(datafile)
                    case 2:
                        f.setContext(["n": .int(count)])
                    default:
                        let name = "temp-\(count)"
                        f.addModule(FeaturevisorModule(name: name, beforeEvaluation: { $0 }, afterEvaluation: { e, _ in e },
                                                       observeEvaluation: { _, _ in throw Boom() }))
                        f.removeModule(name)
                    }
                }
                writerRounds.mutate { $0[writer] = count }
                group.leave()
            }
        }
        let readersDone = DispatchGroup()
        for reader in 0..<readers {
            readersDone.enter()
            Thread.detachNewThread {
                start.wait()
                for _ in 0..<rounds { round(reader) }
                readersDone.leave()
            }
        }
        for _ in 0..<(readers + writers) { start.signal() }
        readersDone.wait()
        done.value = true
        group.wait()

        for (writer, count) in writerRounds.value.enumerated() {
            XCTAssertGreaterThanOrEqual(count, minimumRounds, "writer \(writer)")
        }
        for reader in 0..<readers {
            let observed = seen.value[reader] ?? [:]
            for (line, times) in own {
                XCTAssertEqual(observed[line], times * rounds, "reader \(reader): \(line)")
            }
            for (line, times) in expected where line.hasSuffix(" dependency") {
                XCTAssertGreaterThanOrEqual(observed[line] ?? 0, times * rounds, "reader \(reader): \(line)")
            }
            XCTAssertEqual(Set(observed.keys), Set(expected.keys), "reader \(reader)")
        }
        XCTAssertEqual(Set(seen.value.keys), Set([-1] + Array(0..<readers)))
        XCTAssertGreaterThan(reports.value, 0)
    }

    func testObserverThatMutatesTheInstance() throws {
        let datafile = try DatafileContent.fromJSON(Self.datafileJSON)
        let instance = ConcurrencyBox<Featurevisor?>(nil)
        let count = ConcurrencyBox(0)
        let f = createFeaturevisor(FeaturevisorOptions(datafile: datafile, context: ["userId": .string("u")], logLevel: .fatal))
        defer { f.close() }
        f.addModule(FeaturevisorModule(name: "mutator", observeEvaluation: { e, _ in
            count.mutate { $0 += 1 }
            guard count.value < 50, let f = instance.value else { return }
            f.setContext(["n": .int(count.value)])
            f.addModule(FeaturevisorModule(name: "late-\(count.value)", observeEvaluation: { _, _ in }))
            f.removeModule("late-\(count.value - 1)")
            var next = datafile
            next.revision = "m\(count.value)"
            f.setDatafile(next, replace: true)
        }))
        instance.value = f
        DispatchQueue.concurrentPerform(iterations: 16) { _ in _ = f.isEnabled("b"); _ = f.getVariable("g") }
        XCTAssertGreaterThan(count.value, 0)
    }
}

/// A module that keeps the API its setup gets keeps no instance alive. From the port's review.
final class ObserveEvaluationLeakTests: XCTestCase {
    func testAModuleThatKeepsItsAPIKeepsNoInstanceAlive() throws {
        let box = ConcurrencyBox<FeaturevisorModuleApi?>(nil)
        let module = FeaturevisorModule(name: "keeper", setup: { box.value = $0 }, afterEvaluation: { e, _ in e },
                                        observeEvaluation: { _, _ in _ = box.value })
        weak var collected: Featurevisor?
        try autoreleasepool {
            let f = createFeaturevisor(FeaturevisorOptions(datafile: try DatafileContent.fromJSON(#"{"schemaVersion":"4","revision":"1","segments":{},"features":{"d":{"hash":"h","bucketBy":"userId","traffic":[{"key":"a","conditions":"*","percentage":100000}]}}}"#), logLevel: .fatal, modules: [module]))
            _ = f.isEnabled("d")
            _ = box.value?.evaluate(PackageEvaluationRequest(type: "t", key: "k")) { s in PackageAnswer(reason: try s.matchConditions(.array([.object(["feature": .string("d")])])) ? "on" : "off") }
            collected = f
        }
        XCTAssertNil(collected, "instance kept alive by a module that holds its API")
        // The API outlives the instance and answers without modules.
        let late = box.value?.evaluate(PackageEvaluationRequest(type: "t", key: "k")) { _ in PackageAnswer(reason: "late") }
        XCTAssertEqual(late?.reason, .package("late"))
    }
}
