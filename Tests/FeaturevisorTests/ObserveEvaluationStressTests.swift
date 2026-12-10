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

    func testConcurrentReadsWithMembershipAndDatafileChurn() throws {
        let datafile = try DatafileContent.fromJSON(Self.datafileJSON)
        let reports = ConcurrencyBox(0)
        let seen = ConcurrencyBox(0)
        let f = createFeaturevisor(FeaturevisorOptions(datafile: datafile, context: ["userId": .string("u")], logLevel: .error,
            onDiagnostic: { d in if d.code == "module_observer_error" { reports.mutate { $0 += 1 } } }))
        defer { f.close() }
        f.addModule(FeaturevisorModule(name: "thrower", observeEvaluation: { _, _ in throw Boom() }))
        f.addModule(FeaturevisorModule(name: "counter", afterEvaluation: { e, _ in e }, observeEvaluation: { _, _ in seen.mutate { $0 += 1 } }))
        let box = ConcurrencyBox<FeaturevisorModuleApi?>(nil)
        f.addModule(FeaturevisorModule(name: "package", setup: { box.value = $0 }))
        let api = try XCTUnwrap(box.value)
        DispatchQueue.concurrentPerform(iterations: 400) { i in
            switch i % 8 {
            case 0:
                var next = datafile
                next.revision = "r\(i)"
                f.setDatafile(next, replace: true)
            case 1:
                f.addModule(FeaturevisorModule(name: "temp-\(i)", beforeEvaluation: { $0 }, observeEvaluation: { _, _ in }))
                f.removeModule("temp-\(i)")
            case 2:
                _ = f.getFeatureEvaluations()
            case 3:
                _ = api.evaluate(PackageEvaluationRequest(type: "t", key: "k\(i % 3)")) { scope in
                    PackageAnswer(reason: try scope.matchConditions(.array([.object(["feature": .string("d")])])) ? "on" : "off")
                }
            case 4:
                _ = f.spawn(["userId": .string("c\(i)")]).getVariableEvaluations()
            default:
                _ = f.isEnabled("b"); _ = f.getVariation("b"); _ = f.getVariable("b", "v"); _ = f.getVariable("g")
            }
        }
        XCTAssertGreaterThan(seen.value, 0)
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
