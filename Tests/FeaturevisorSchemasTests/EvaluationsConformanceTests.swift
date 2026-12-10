import Featurevisor
import FeaturevisorSchemas
import Foundation
import XCTest

/// Runs conformance/schemas-evaluations.json: what a schema validation tells modules, as an
/// evaluation that answers through every phase, and the result built from what comes back.
final class EvaluationsConformanceTests: XCTestCase {
    private struct Refused: Error, CustomStringConvertible {
        let description: String
    }

    /// An `afterEvaluation` that sets the fields the fixture gives on evaluations of its type.
    /// Every part is read before the case adds any module, so one the runner cannot build fails clearly.
    private static func module(_ spec: [String: AnyValue], index: Int) throws -> FeaturevisorModule {
        for phase in spec.keys where phase != "afterEvaluation" { throw Refused(description: "unknown module phase \(phase)") }
        let after = spec["afterEvaluation"]?.asObject() ?? [:]
        for part in after.keys where part != "type" && part != "set" { throw Refused(description: "unknown afterEvaluation part \(part)") }
        let type = after["type"]?.asString()
        let set = after["set"]?.asObject() ?? [:]
        for field in set.keys where field != "reason" && field != "details" { throw Refused(description: "the runner cannot set \(field)") }
        return FeaturevisorModule(name: "case-module-\(index)", afterEvaluation: { evaluation, _ in
            guard evaluation.typeName == type else { return evaluation }
            var changed = evaluation
            if let reason = set["reason"]?.asString() { changed.reason = EvaluationReason(rawValue: reason) ?? .package(reason) }
            if let details = set["details"] { changed.details = details }
            return changed
        })
    }

    private static func pathOf(_ path: [PathKey]) -> AnyValue {
        .array(path.map { step in
            switch step {
            case .key(let key): return .string(key)
            case .index(let index): return .int(index)
            }
        })
    }

    /// An issue as the fixture compares it: by path and code, and by mutation when the expected issue gives one.
    private static func issueText(_ issue: AnyValue, mutation: Bool) -> String {
        var fields = issue.asObject() ?? [:]
        if !mutation { fields["mutation"] = nil }
        return canonical(.object(fields))
    }

    /// Two lists of issues alike in any order, comparing `mutation` only where the expected issue gives it.
    private static func sameIssues(_ actual: [AnyValue], _ expected: [AnyValue]) -> Bool {
        guard actual.count == expected.count else { return false }
        var left = actual
        for wanted in expected {
            let mutation = wanted.asObject()?["mutation"] != nil
            let text = issueText(wanted, mutation: true)
            guard let index = left.firstIndex(where: { issueText($0, mutation: mutation) == text }) else { return false }
            left.remove(at: index)
        }
        return true
    }

    /// An observation as the fixture compares it: a schema's `details.issues` in any order, and
    /// `details.hash` absent where the expected details have none.
    private static func sameObservation(_ actual: AnyValue, _ expected: AnyValue) -> Bool {
        guard var got = actual.asObject(), var wanted = expected.asObject() else { return false }
        let gotDetails = got.removeValue(forKey: "value")
        let wantedDetails = wanted.removeValue(forKey: "value")
        guard canonical(.object(got)) == canonical(.object(wanted)) else { return false }
        guard var gotValue = gotDetails?.asObject(), var wantedValue = wantedDetails?.asObject(), got["type"] == .string("schema") else {
            return gotDetails.map(canonical) == wantedDetails.map(canonical)
        }
        let gotIssues = gotValue.removeValue(forKey: "issues")?.asArray() ?? []
        let wantedIssues = wantedValue.removeValue(forKey: "issues")?.asArray() ?? []
        return canonical(.object(gotValue)) == canonical(.object(wantedValue)) && sameIssues(gotIssues, wantedIssues)
    }

    func testEveryCase() throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: "conformance/schemas-evaluations.json"))
        let fixture = try JSONDecoder().decode([String: AnyValue].self, from: data)
        // An unknown kind or version is refused before any case runs.
        guard fixture["kind"] == .string("featurevisor.schemas-evaluations"), fixture["schemaVersion"] == .int(1) else {
            return XCTFail("unsupported fixture")
        }
        let datafile = try DatafileContent.fromData(JSONEncoder().encode(try XCTUnwrap(fixture["datafile"])))
        let cases = try XCTUnwrap(fixture["cases"]?.asArray())
        XCTAssertFalse(cases.isEmpty)

        for testCase in cases {
            let object = try XCTUnwrap(testCase.asObject())
            let name = object["name"]?.asString() ?? ""
            let modules: [FeaturevisorModule]
            do {
                modules = try (object["modules"]?.asArray() ?? []).enumerated().map { index, spec in
                    try Self.module(spec.asObject() ?? [:], index: index)
                }
            } catch {
                XCTFail("\(name): \(error)")
                continue
            }
            let diagnostics = Diagnostics()
            let observations = Observations()
            let f = createFeaturevisor(FeaturevisorOptions(
                datafile: datafile,
                context: fixture["context"]?.asObject() ?? [:],
                logLevel: .warn,
                onDiagnostic: { diagnostic in diagnostics.append(diagnostic.code) }
            ))
            defer { f.close() }
            for module in modules { f.addModule(module) }
            f.addModule(FeaturevisorModule(name: "recorder", observeEvaluation: { evaluation, options in
                var record: [String: AnyValue] = [
                    "type": .string(evaluation.typeName),
                    "source": .string(options.source.rawValue),
                    "reason": .string(evaluation.reason.rawValue),
                ]
                if let key = evaluation.key { record["key"] = .string(key) }
                let value = evaluation.type == .flag ? evaluation.enabled.map(AnyValue.bool) : evaluation.details
                if let value { record["value"] = value }
                observations.append(.object(record))
            }))
            let schemas = Schemas(f)
            let result = schemas.validate(object["schema"]?.asString() ?? "", object["value"] ?? .null)

            let issues = result.issues.map { issue -> AnyValue in
                var portable: [String: AnyValue] = ["path": Self.pathOf(issue.path), "code": .string(issue.code.rawValue)]
                if let mutation = issue.mutation { portable["mutation"] = .string(mutation) }
                return .object(portable)
            }
            XCTAssertTrue(Self.sameIssues(issues, object["issues"]?.asArray() ?? []), "\(name): issues \(issues.map(canonical))")
            let expected = object["observations"]?.asArray() ?? []
            let observed = observations.values
            XCTAssertEqual(observed.count, expected.count, "\(name): observed \(observed.map(canonical))")
            for (actual, wanted) in zip(observed, expected) {
                XCTAssertTrue(Self.sameObservation(actual, wanted), "\(name): observed \(canonical(actual)), expected \(canonical(wanted))")
            }
            let wantedCodes = (object["diagnostics"]?.asArray() ?? []).compactMap { $0.asString() }
            XCTAssertEqual(diagnostics.codes.sorted(), wantedCodes.sorted(), name)
            schemas.close()
        }
    }

    func testRefusesAModulePartItCannotBuild() {
        XCTAssertThrowsError(try Self.module(["beforeEvaluation": .object([:])], index: 0))
        XCTAssertThrowsError(try Self.module(["afterEvaluation": .object(["type": .string("schema"), "when": .bool(true)])], index: 0))
        XCTAssertThrowsError(try Self.module(["afterEvaluation": .object(["type": .string("schema"), "set": .object(["hash": .string("x")])])], index: 0))
    }
}

/// Observations, collected from whichever thread observes.
final class Observations: @unchecked Sendable {
    private let lock = NSLock()
    private var collected: [AnyValue] = []

    func append(_ value: AnyValue) {
        lock.lock()
        collected.append(value)
        lock.unlock()
    }

    var values: [AnyValue] {
        lock.lock()
        defer { lock.unlock() }
        return collected
    }
}
