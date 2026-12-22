import Foundation
import XCTest
@testable import Featurevisor

/// Runs conformance/sdk-package-conditions.json: conditions in a package evaluation, as packages answer them.
final class PackageConditionsConformanceTests: XCTestCase {
    private struct Report: Equatable, CustomStringConvertible {
        let entityType: AnyValue?
        let entityKey: AnyValue?
        var description: String { "\(entityType.map { "\($0)" } ?? "nil") \(entityKey.map { "\($0)" } ?? "nil")" }
    }

    /// One instance with the case's module and a package module, and what it reports.
    private final class Run {
        let f: Featurevisor
        let api: FeaturevisorModuleApi
        // Any warning or error other than an unknown construct failed the case for another reason.
        let others = ConcurrencyBox<[String]>([])
        let reports = ConcurrencyBox<[Report]>([])

        init(_ object: [String: AnyValue], datafile: DatafileContent, context: Context) throws {
            let others = self.others
            let reports = self.reports
            f = createFeaturevisor(FeaturevisorOptions(
                datafile: datafile,
                context: context,
                logLevel: .warn,
                onDiagnostic: { diagnostic in
                    if diagnostic.code == "condition_unsupported" {
                        reports.mutate { $0.append(Report(entityType: diagnostic.details["entityType"], entityKey: diagnostic.details["entityKey"])) }
                    } else {
                        others.mutate { $0.append("\(diagnostic.level) \(diagnostic.code)") }
                    }
                }
            ))
            if let added = object["module"]?.asObject()?["context"]?.asObject() {
                // A module whose beforeEvaluation merges this context over every evaluation's.
                f.addModule(FeaturevisorModule(name: "context", beforeEvaluation: { options in
                    var merged = options
                    merged.dependencies.context.merge(added) { _, new in new }
                    return merged
                }))
            }
            let box = ConcurrencyBox<FeaturevisorModuleApi?>(nil)
            f.addModule(FeaturevisorModule(name: "package", setup: { box.value = $0 }))
            api = try XCTUnwrap(box.value)
        }

        func match(_ conditions: AnyValue, key: String, readers: [String: ConditionReader], context: Context) -> Bool {
            api.read(PackageEvaluationRequest(type: "schema", key: key, context: context)) { scope in
                scope.matchConditions(conditions, readers: readers)
            }
        }
    }

    func testEveryCase() throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: "conformance/sdk-package-conditions.json"))
        let fixture = try JSONDecoder().decode([String: AnyValue].self, from: data)
        XCTAssertEqual(fixture["kind"], .string("featurevisor.sdk-package-conditions"))
        XCTAssertEqual(fixture["schemaVersion"], .int(3))
        let datafile = try DatafileContent.fromData(JSONEncoder().encode(try XCTUnwrap(fixture["datafile"])))
        let instanceContext = fixture["context"]?.asObject() ?? [:]
        let cases = try XCTUnwrap(fixture["cases"]?.asArray())
        XCTAssertFalse(cases.isEmpty)
        var calls = 0

        for testCase in cases {
            let object = try XCTUnwrap(testCase.asObject())
            let name = object["name"]?.asString() ?? ""
            let conditions = try XCTUnwrap(object["conditions"])
            if let list = object["calls"]?.asArray() {
                try checkCalls(object, calls: list, name: name, datafile: datafile, context: instanceContext)
                calls += list.count
                continue
            }
            // As written, and as JSON text, which Core writes, with a fresh instance for each form
            // so each reports what it reports on its own. Conditions already written as text,
            // or a segment key, are passed once, as they are.
            var forms = [("as written", conditions)]
            if case .string = conditions {} else {
                forms.append(("as text", .string(try XCTUnwrap(String(data: JSONEncoder().encode(conditions), encoding: .utf8)))))
            }
            for (form, conditions) in forms {
                try check(object, conditions: conditions, name: "\(name), \(form)", datafile: datafile, context: instanceContext)
            }
        }
        XCTAssertEqual(calls, 13, "calls made")
    }

    private func check(
        _ object: [String: AnyValue],
        conditions: AnyValue,
        name: String,
        datafile: DatafileContent,
        context instanceContext: Context
    ) throws {
        let run = try Run(object, datafile: datafile, context: instanceContext)
        defer { run.f.close() }
        let context = object["context"]?.asObject() ?? [:]
        let input = object["input"]?.asObject()
        let readers = Self.readers(input == nil ? [] : ["input"], input: input)
        // Twice, so a cached answer is the answer, each in a package evaluation as a package makes one.
        for _ in 0..<2 {
            XCTAssertEqual(run.match(conditions, key: "subject", readers: readers, context: context), object["expected"] == .bool(true), name)
        }
        XCTAssertEqual(run.reports.value, Self.reports(object["reports"]), "\(name): reports")
        XCTAssertEqual(run.others.value, [], "\(name): other warnings and errors")
    }

    /// Calls made in turn on one instance and one conditions value. Conditions are values in
    /// Swift, so a package changing its conditions builds the changed value and passes it, which
    /// is what each patched call does here.
    private func checkCalls(
        _ object: [String: AnyValue],
        calls: [AnyValue],
        name: String,
        datafile: DatafileContent,
        context instanceContext: Context
    ) throws {
        let run = try Run(object, datafile: datafile, context: instanceContext)
        defer { run.f.close() }
        let context = object["context"]?.asObject() ?? [:]
        let input = object["input"]?.asObject()
        var conditions = try XCTUnwrap(object["conditions"])
        for (index, value) in calls.enumerated() {
            let call = try XCTUnwrap(value.asObject())
            let label = "\(name), call \(index + 1)"
            for patch in call["patch"]?.asArray() ?? [] {
                let entry = try XCTUnwrap(patch.asObject())
                let path = try XCTUnwrap(entry["path"]?.asArray())
                conditions = try Self.setting(try XCTUnwrap(entry["value"]), at: path[...], in: conditions)
            }
            let names = try call["readers"].map { try XCTUnwrap($0.asArray()).map { try XCTUnwrap($0.asString()) } }
                ?? (input == nil ? [] : ["input"])
            run.reports.value = []
            XCTAssertEqual(
                run.match(conditions, key: call["key"]?.asString() ?? "subject", readers: Self.readers(names, input: input), context: context),
                call["expected"] == .bool(true),
                label
            )
            XCTAssertEqual(run.reports.value, Self.reports(call["reports"]), "\(label): reports")
        }
        XCTAssertEqual(run.others.value, [], "\(name): other warnings and errors")
    }

    /// A package's reads, in a package evaluation: each answers a value, or nothing, which is not null.
    func testEveryRead() throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: "conformance/sdk-package-conditions.json"))
        let fixture = try JSONDecoder().decode([String: AnyValue].self, from: data)
        let datafile = try DatafileContent.fromData(JSONEncoder().encode(try XCTUnwrap(fixture["datafile"])))
        let reads = try XCTUnwrap(fixture["reads"]?.asArray())
        XCTAssertFalse(reads.isEmpty)
        for value in reads {
            let object = try XCTUnwrap(value.asObject())
            let name = object["name"]?.asString() ?? ""
            let run = try Run(object, datafile: datafile, context: fixture["context"]?.asObject() ?? [:])
            defer { run.f.close() }
            let source = try XCTUnwrap(object["source"])
            let context = object["context"]?.asObject() ?? [:]
            let request = PackageEvaluationRequest(type: "schema", key: "subject", context: context)
            let expected: AnyValue? = object["missing"] == .bool(true) ? nil : object["expected"]
            XCTAssertEqual(run.api.read(request) { $0.read(source) }, expected, name)
            let reported = (object["diagnostics"]?.asArray() ?? []).map { "error \($0.asString() ?? "")" }
            XCTAssertEqual(run.others.value, reported, "\(name): diagnostics")
        }
    }

    /// Readers by name, each reading `input`, where an absent key reads as nothing, which differs
    /// from null. Swift dictionaries have no order, so the order a call lists them in cannot be
    /// passed: the SDK sees the same set either way.
    private static func readers(_ names: [String], input: [String: AnyValue]?) -> [String: ConditionReader] {
        let input = input ?? [:]
        var readers: [String: ConditionReader] = [:]
        for name in names { readers[name] = { path in input[path] } }
        return readers
    }

    private static func reports(_ value: AnyValue?) -> [Report] {
        (value?.asArray() ?? []).map { report in
            let object = report.asObject() ?? [:]
            return Report(entityType: object["entityType"], entityKey: object["entityKey"])
        }
    }

    private struct PatchError: Error, CustomStringConvertible {
        let description: String
    }

    /// The conditions with `value` set at `path`, keys into objects and indexes into lists.
    private static func setting(_ value: AnyValue, at path: ArraySlice<AnyValue>, in conditions: AnyValue?) throws -> AnyValue {
        guard let step = path.first else { return value }
        switch (conditions, step) {
        case (.object(var object)?, .string(let key)):
            object[key] = try setting(value, at: path.dropFirst(), in: object[key])
            return .object(object)
        case (.array(var items)?, .int(let index)) where items.indices.contains(index):
            items[index] = try setting(value, at: path.dropFirst(), in: items[index])
            return .array(items)
        default:
            throw PatchError(description: "patch step \(step) does not fit \(String(describing: conditions))")
        }
    }
}

/// A read in `evaluate` fails the whole evaluation, as a condition does, and what the body does
/// with the failure changes nothing.
final class PackageReadsTests: XCTestCase {
    private func setup() throws -> (f: Featurevisor, api: FeaturevisorModuleApi, diagnostics: ConcurrencyBox<[String]>) {
        let datafile = try DatafileContent.fromData(Data("""
        {"schemaVersion":"4","revision":"1","segments":{},"features":{},"variables":{
          "limit":{"type":"integer","defaultValue":10},
          "loop":{"type":"integer","defaultValue":1,"overrides":[{"key":"self","conditions":[{"variable":"loop","operator":"equals","value":1}],"value":2}]}}}
        """.utf8))
        let diagnostics = ConcurrencyBox<[String]>([])
        let f = createFeaturevisor(FeaturevisorOptions(
            datafile: datafile,
            logLevel: .error,
            onDiagnostic: { diagnostic in diagnostics.mutate { $0.append(diagnostic.code) } }
        ))
        let box = ConcurrencyBox<FeaturevisorModuleApi?>(nil)
        f.addModule(FeaturevisorModule(name: "package", setup: { box.value = $0 }))
        return (f, try XCTUnwrap(box.value), diagnostics)
    }

    private func variable(_ key: String) -> AnyValue { .object(["variable": .string(key)]) }

    func testEvaluateReadsAndFailsWhole() throws {
        let (f, api, diagnostics) = try setup()
        defer { f.close() }
        let request = PackageEvaluationRequest(type: "schema", key: "signUp")
        let evaluation = api.evaluate(request) { scope in
            XCTAssertEqual(try scope.read(variable("limit")), .int(10))
            XCTAssertNil(try scope.read(variable("nothing")))
            return PackageAnswer(reason: "valid")
        }
        XCTAssertEqual(evaluation.reason, EvaluationReason.package("valid"))
        XCTAssertEqual(diagnostics.value, [])

        let failed = api.evaluate(request) { scope in
            // What the body does with the failure changes nothing.
            XCTAssertThrowsError(try scope.read(variable("loop")))
            XCTAssertThrowsError(try scope.read(variable("limit")))
            return PackageAnswer(reason: "valid")
        }
        XCTAssertEqual(failed.reason, EvaluationReason.error)
    }

    func testReadFailsOnlyItself() throws {
        let (f, api, diagnostics) = try setup()
        defer { f.close() }
        let value = api.read(PackageEvaluationRequest(type: "schema", key: "signUp")) { scope in
            (scope.read(variable("loop")), scope.read(variable("limit")))
        }
        XCTAssertNil(value.0)
        XCTAssertEqual(value.1, .int(10))
        XCTAssertEqual(diagnostics.value, ["evaluation_error"])
    }
}
