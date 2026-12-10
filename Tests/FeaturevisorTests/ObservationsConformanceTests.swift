import Foundation
import XCTest
@testable import Featurevisor

/// Runs conformance/sdk-observations.json: every evaluation runs `beforeEvaluation`, the
/// evaluation, `afterEvaluation` and `observeEvaluation` once each, and an observer sees what
/// the caller gets.
final class ObservationsConformanceTests: XCTestCase {
    private struct ModuleError: Error {}

    /// The phases and parts of a module the fixture can describe, which the runner builds.
    private static let known: [String: Set<String>] = [
        "beforeEvaluation": ["context", "throwFor", "featureKey"],
        "afterEvaluation": ["type", "set", "throwFor"],
        "bucketKey": ["throws"],
        "observeEvaluation": ["throws"],
    ]
    private static let settable: Set<String> = ["enabled", "reason", "details", "variationValue", "variableValue"]

    private func fixture() throws -> [String: AnyValue] {
        let data = try Data(contentsOf: URL(fileURLWithPath: "conformance/sdk-observations.json"))
        let fixture = try JSONDecoder().decode([String: AnyValue].self, from: data)
        // An unknown kind or version fails before any case runs, so a fixture that grows is never skipped.
        guard fixture["kind"] == .string("featurevisor.sdk-observations"), fixture["schemaVersion"] == .int(1) else {
            throw Refused("unsupported fixture: kind \(String(describing: fixture["kind"])), version \(String(describing: fixture["schemaVersion"]))")
        }
        return fixture
    }

    /// The type an evaluation's options name, as the fixture writes it: a package's own for an entry.
    private static func typeName(_ options: EvaluateOptions) -> String {
        options.type == .entry ? options.entry?.type ?? "entry" : options.type.rawValue
    }

    /// The key an evaluation's options name: the feature's, a package entry's, or a global variable's.
    private static func keyOf(_ options: EvaluateOptions) -> String? {
        if options.type == .entry { return options.entry?.key }
        return options.globalVariable ? options.variableKey : options.featureKey
    }

    /// A module that behaves as the fixture describes it. Every part is read before the case adds any module.
    private static func module(_ spec: [String: AnyValue], index: Int) throws -> FeaturevisorModule {
        for (phase, parts) in spec {
            guard let allowed = known[phase] else { throw Refused("unknown module phase \(phase)") }
            for part in (parts.asObject() ?? [:]).keys where !allowed.contains(part) {
                throw Refused("unknown \(phase) part \(part)")
            }
        }
        var module = FeaturevisorModule(name: "case-module-\(index)")
        if let before = spec["beforeEvaluation"]?.asObject() {
            let throwFor = before["throwFor"]?.asObject()
            let context = before["context"]?.asObject()
            let redirects = before["featureKey"]?.asObject() ?? [:]
            module.beforeEvaluation = { options in
                if let throwFor, throwFor["type"]?.asString() == typeName(options), let key = keyOf(options),
                   throwFor["key"]?.asString() == key {
                    throw ModuleError()
                }
                var next = options
                if let context { next.dependencies.context.merge(context) { _, new in new } }
                if options.type != .entry, !options.globalVariable, let redirect = redirects[options.featureKey]?.asString() {
                    next.featureKey = redirect
                }
                return next
            }
        }
        if let after = spec["afterEvaluation"]?.asObject() {
            let type = after["type"]?.asString()
            let throwFor = after["throwFor"]?.asObject()
            let set = after["set"]?.asObject() ?? [:]
            for field in set.keys where !settable.contains(field) { throw Refused("the runner cannot set \(field)") }
            module.afterEvaluation = { evaluation, _ in
                if let throwFor, throwFor["type"]?.asString() == evaluation.typeName,
                   throwFor["key"]?.asString() == evaluation.key {
                    throw ModuleError()
                }
                guard let type, evaluation.typeName == type else { return evaluation }
                var changed = evaluation
                for (field, value) in set {
                    switch field {
                    case "enabled": changed.enabled = value.asBool()
                    case "reason": changed.reason = EvaluationReason(rawValue: value.asString() ?? "") ?? .error
                    case "details": changed.details = value
                    case "variationValue": changed.variationValue = value.asString()
                    default: changed.variableValue = value
                    }
                }
                return changed
            }
        }
        if spec["bucketKey"]?.asObject()?["throws"] == .bool(true) {
            module.bucketKey = { _ in throw ModuleError() }
        }
        if spec["observeEvaluation"]?.asObject()?["throws"] == .bool(true) {
            module.observeEvaluation = { _, _ in throw ModuleError() }
        }
        return module
    }

    private struct Refused: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    /// What an observation records: the envelope, the getter's value or the package's details,
    /// and the context values asked for, left out when absent.
    private static func observed(_ evaluation: Evaluation, _ options: ObserveEvaluationOptions, keys: [String]?) -> AnyValue {
        var record: [String: AnyValue] = [
            "type": .string(evaluation.typeName),
            "source": .string(options.source.rawValue),
            "reason": .string(evaluation.reason.rawValue),
        ]
        if let key = evaluation.key { record["key"] = .string(key) }
        let value: AnyValue?
        switch evaluation.type {
        case .flag: value = evaluation.enabled.map(AnyValue.bool)
        case .variation: value = (evaluation.variationValue ?? evaluation.variation?.value).map(AnyValue.string)
        case .variable: value = evaluation.variableValue
        case .entry: value = evaluation.details
        }
        if let value { record["value"] = value }
        if let keys {
            var context: [String: AnyValue] = [:]
            for key in keys { if let item = options.context[key] { context[key] = item } }
            record["context"] = .object(context)
        }
        return .object(record)
    }

    private func encoded<T: Encodable>(_ value: T) throws -> AnyValue {
        try JSONDecoder().decode(AnyValue.self, from: JSONEncoder().encode(value))
    }

    func testEveryCase() throws {
        let fixture = try fixture()
        let datafile = try DatafileContent.fromData(JSONEncoder().encode(fixture["datafile"]!))
        let baseContext = fixture["context"]?.asObject() ?? [:]
        let cases = try XCTUnwrap(fixture["cases"]?.asArray())
        XCTAssertFalse(cases.isEmpty)

        for testCase in cases {
            let spec = try XCTUnwrap(testCase.asObject())
            let name = spec["name"]?.asString() ?? "?"
            let modules: [FeaturevisorModule]
            do {
                modules = try (spec["modules"]?.asArray() ?? []).enumerated().map { index, module in
                    try Self.module(module.asObject() ?? [:], index: index)
                }
            } catch {
                XCTFail("\(name): \(error)")
                continue
            }
            let observeKeys = spec["observeContext"]?.asArray()?.compactMap { $0.asString() }
            let observations = ConcurrencyBox<[AnyValue]>([])
            let after = ConcurrencyBox<[AnyValue]>([])
            let diagnostics = ConcurrencyBox<[String]>([])
            let f = createFeaturevisor(FeaturevisorOptions(
                datafile: datafile,
                context: baseContext,
                logLevel: .error,
                onDiagnostic: { diagnostic in
                    if diagnostic.level == .error { diagnostics.mutate { $0.append(diagnostic.code) } }
                }
            ))
            defer { f.close() }
            for module in modules { f.addModule(module) }
            f.addModule(FeaturevisorModule(
                name: "recorder",
                afterEvaluation: { evaluation, _ in
                    var record: [String: AnyValue] = ["type": .string(evaluation.typeName)]
                    if let key = evaluation.key { record["key"] = .string(key) }
                    after.mutate { $0.append(.object(record)) }
                    return evaluation
                },
                observeEvaluation: { evaluation, options in
                    observations.mutate { $0.append(Self.observed(evaluation, options, keys: observeKeys)) }
                }
            ))
            let box = ConcurrencyBox<FeaturevisorModuleApi?>(nil)
            f.addModule(FeaturevisorModule(name: "package", setup: { box.value = $0 }))
            let api = try XCTUnwrap(box.value)

            for call in spec["calls"]?.asArray() ?? [] {
                let call = try XCTUnwrap(call.asObject())
                let method = call["method"]?.asString() ?? ""
                let args = call["args"]?.asArray() ?? []
                let child = call["child"]?.asObject().map { f.spawn($0) }
                // A getter's options come after its keys and its context, which args may leave out.
                let options = OverrideOptions(
                    defaultVariationValue: call["options"]?.asObject()?["defaultVariationValue"]?.asString(),
                    defaultVariableValue: call["options"]?.asObject()?["defaultVariableValue"]
                )
                let context = args.compactMap { $0.asObject() }.first ?? [:]
                var value: AnyValue?
                switch method {
                case "setDatafile":
                    var next = datafile
                    next.revision = call["revision"]?.asString() ?? "next"
                    f.setDatafile(next, replace: true)
                    continue
                case "isEnabled":
                    let key = args[0].asString()!
                    value = .bool(child?.isEnabled(key) ?? f.isEnabled(key))
                case "getVariation":
                    let key = args[0].asString()!
                    value = (child?.getVariation(key, context, options) ?? f.getVariation(key, context, options)).map(AnyValue.string) ?? .null
                case "getVariable":
                    if args.count > 1 {
                        let (feature, variable) = (args[0].asString()!, args[1].asString()!)
                        value = (child.map { $0.getVariable(feature, variable, context, options) } ?? f.getVariable(feature, variable, context, options)) ?? .null
                    } else {
                        let key = args[0].asString()!
                        value = (child.map { $0.getVariable(key, context, options) } ?? f.getVariable(key, context, options)) ?? .null
                    }
                case "getFeatureEvaluations":
                    let context = args.first?.asObject() ?? [:]
                    let keys = args.count > 1 ? (args[1].asArray() ?? []).compactMap { $0.asString() } : []
                    value = try encoded(child?.getFeatureEvaluations(context, keys) ?? f.getFeatureEvaluations(context, keys))
                case "getVariableEvaluations":
                    let context = args.first?.asObject() ?? [:]
                    let keys = args.count > 1 ? (args[1].asArray() ?? []).compactMap { $0.asString() } : []
                    value = .object(child?.getVariableEvaluations(context, keys) ?? f.getVariableEvaluations(context, keys))
                case "read":
                    let entry = try XCTUnwrap(call["entry"]?.asObject())
                    let request = PackageEvaluationRequest(type: entry["type"]!.asString()!, key: entry["key"]!.asString()!)
                    value = .bool(api.read(request) { scope in scope.matchConditions(entry["conditions"] ?? .null) })
                case "evaluate":
                    let entry = try XCTUnwrap(call["entry"]?.asObject())
                    let request = PackageEvaluationRequest(type: entry["type"]!.asString()!, key: entry["key"]!.asString()!)
                    let evaluation = api.evaluate(request) { scope in
                        var matched: Bool?
                        if entry["catch"] == .bool(true) {
                            // The body catches, and still cannot answer in part.
                            matched = try? scope.matchConditions(entry["conditions"] ?? .null)
                            if let then = entry["then"] { _ = try? scope.matchConditions(then) }
                        } else {
                            matched = try scope.matchConditions(entry["conditions"] ?? .null)
                        }
                        var details: [String: AnyValue] = [:]
                        if let matched { details["matched"] = .bool(matched) }
                        if let region = scope.context["region"] { details["region"] = region }
                        return PackageAnswer(reason: "answered", details: .object(details))
                    }
                    var record: [String: AnyValue] = [
                        "type": .string(evaluation.typeName),
                        "reason": .string(evaluation.reason.rawValue),
                    ]
                    if let key = evaluation.key { record["key"] = .string(key) }
                    if evaluation.reason != .error, let details = evaluation.details { record["details"] = details }
                    value = .object(record)
                default:
                    XCTFail("\(name): the runner cannot call \(method)")
                    continue
                }
                if let expected = call["value"] {
                    XCTAssertTrue(JSONValues.same(value ?? .null, expected), "\(name): \(method) gave \(String(describing: value)), expected \(expected)")
                }
            }

            let expectedObservations = spec["observations"]?.asArray() ?? []
            XCTAssertTrue(JSONValues.same(.array(observations.value), .array(expectedObservations)),
                          "\(name): observed \(observations.value), expected \(expectedObservations)")
            if let expectedAfter = spec["afterEvaluation"]?.asArray() {
                XCTAssertTrue(JSONValues.same(.array(after.value), .array(expectedAfter)),
                              "\(name): afterEvaluation got \(after.value), expected \(expectedAfter)")
            }
            let expectedDiagnostics = (spec["diagnostics"]?.asArray() ?? []).compactMap { $0.asString() }
            XCTAssertEqual(diagnostics.value, expectedDiagnostics, name)
        }
    }

    /// A module the fixture describes with a phase or a part the runner does not know fails its case.
    func testRefusesAModulePartItCannotBuild() {
        XCTAssertThrowsError(try Self.module(["beforeEvaluation": .object(["skip": .bool(true)])], index: 0))
        XCTAssertThrowsError(try Self.module(["observeEvaluation": .object(["slow": .bool(true)])], index: 0))
        XCTAssertThrowsError(try Self.module(["afterEvaluation": .object(["type": .string("flag"), "set": .object(["ruleKey": .string("x")])])], index: 0))
        XCTAssertThrowsError(try Self.module(["bucketKey": .object(["returns": .string("x")])], index: 0))
        XCTAssertThrowsError(try Self.module(["bucketValue": .object(["throws": .bool(true)])], index: 0))
    }
}

/// JSON values compared as JSON compares them: numbers by value, objects by key in any order.
enum JSONValues {
    static func same(_ lhs: AnyValue, _ rhs: AnyValue) -> Bool {
        switch (lhs, rhs) {
        case (.int, .int), (.int, .double), (.double, .int), (.double, .double):
            return lhs.asDouble() == rhs.asDouble()
        case (.array(let first), .array(let second)):
            return first.count == second.count && zip(first, second).allSatisfy { same($0, $1) }
        case (.object(let first), .object(let second)):
            return first.count == second.count && first.allSatisfy { key, value in second[key].map { same(value, $0) } ?? false }
        default:
            return lhs == rhs
        }
    }
}
