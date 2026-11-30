import Foundation
import XCTest
@testable import Featurevisor

/// Runs conformance/sdk-events.json: the keys of context_set and the segments of datafile_set.
final class EventsConformanceTests: XCTestCase {
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [AnyValue] = []
        func add(_ payload: EventPayload) { lock.lock(); events.append(.object(payload.params)); lock.unlock() }
        func take() -> [AnyValue] { lock.lock(); defer { events = []; lock.unlock() }; return events }
    }

    private func fixture() throws -> [String: AnyValue] {
        let data = try Data(contentsOf: URL(fileURLWithPath: "conformance/sdk-events.json"))
        let fixture = try JSONDecoder().decode([String: AnyValue].self, from: data)
        XCTAssertEqual(fixture["kind"], .string("featurevisor.sdk-events"))
        XCTAssertEqual(fixture["schemaVersion"], .int(1))
        return fixture
    }

    private func json(_ value: AnyValue?) throws -> String {
        String(decoding: try JSONEncoder().encode(XCTUnwrap(value)), as: UTF8.self)
    }

    /// Event details with their lists sorted, since key order differs across platforms.
    private func unordered(_ value: AnyValue) -> AnyValue {
        guard var object = value.asObject() else { return value }
        func sorted(_ value: AnyValue?) -> AnyValue? {
            guard let items = value?.asArray() else { return value }
            return .array(items.compactMap { $0.asString() }.sorted().map { .string($0) })
        }
        for field in ["keys", "features", "variables", "segments"] where object[field] != nil {
            object[field] = sorted(object[field])
        }
        if let sections = object["sections"]?.asObject() {
            object["sections"] = .object(sections.mapValues { sorted($0) ?? $0 })
        }
        return .object(object)
    }

    func testContextSetListsTheKeysItChanged() throws {
        guard case .array(let cases)? = try fixture()["contextCases"] else { return XCTFail("no cases") }
        for testCase in cases {
            let object = try XCTUnwrap(testCase.asObject())
            let root = createFeaturevisor(FeaturevisorOptions(context: object["context"]?.asObject() ?? [:], logLevel: .fatal))
            let child = root.spawn(object["childContext"]?.asObject() ?? [:])
            let recorder = Recorder()
            _ = root.on(.contextSet) { recorder.add($0) }
            _ = child.on(.contextSet) { recorder.add($0) }

            for (index, operation) in try XCTUnwrap(object["operations"]?.asArray()).enumerated() {
                let entry = try XCTUnwrap(operation.asObject())
                let context = entry["context"]?.asObject() ?? [:]
                let replace = entry["replace"] == .bool(true)
                if entry["target"] == .string("child") {
                    child.setContext(context, replace: replace)
                } else {
                    root.setContext(context, replace: replace)
                }
                XCTAssertEqual(recorder.take().map(unordered), [unordered(try XCTUnwrap(entry["expect"]))],
                               "\(object["name"] ?? .null): operation \(index)")
            }
        }
    }

    func testDatafileSetListsTheSegmentsItChanged() throws {
        guard case .array(let cases)? = try fixture()["datafileCases"] else { return XCTFail("no cases") }
        for testCase in cases {
            let object = try XCTUnwrap(testCase.asObject())
            let initial = try object["initial"]?.asObject()?["datafile"].map { try DatafileContent.fromJSON(json($0)) }
            let f = createFeaturevisor(FeaturevisorOptions(datafile: initial, logLevel: .fatal))
            let recorder = Recorder()
            _ = f.on(.datafileSet) { recorder.add($0) }

            for (index, operation) in try XCTUnwrap(object["operations"]?.asArray()).enumerated() {
                let entry = try XCTUnwrap(operation.asObject())
                XCTAssertTrue(f.setDatafile(json: try json(entry["datafile"]), replace: entry["replace"] == .bool(true)))
                XCTAssertEqual(recorder.take().map(unordered), [unordered(try XCTUnwrap(entry["expect"]))],
                               "\(object["name"] ?? .null): operation \(index)")
            }
        }
    }

    func testContextSetComparesSwiftValuesAsAnApplicationReadsThem() {
        let f = createFeaturevisor(FeaturevisorOptions(context: ["age": .int(30), "beta": .bool(true)], logLevel: .fatal))
        let recorder = Recorder()
        _ = f.on(.contextSet) { recorder.add($0) }

        // An int and a double holding the same number keep their value, and a bool is never a number.
        f.setContext(["age": .double(30), "beta": .int(1)])
        XCTAssertEqual(recorder.take().first?.asObject()?["keys"], .array([.string("beta")]))
    }

    func testContextSetWorksTheKeysOutOnlyForSomeoneWhoReadsThem() {
        final class Diagnostics: @unchecked Sendable { var keys: AnyValue? }
        let diagnostics = Diagnostics()
        let f = createFeaturevisor(FeaturevisorOptions(logLevel: .debug, onDiagnostic: { diagnostic in
            if diagnostic.code == "context_set" { diagnostics.keys = diagnostic.details["keys"] }
        }))
        f.setContext(["country": .string("nl")])
        XCTAssertEqual(diagnostics.keys, .array([.string("country")]))
    }
}
