import Foundation
import XCTest
@testable import Featurevisor

/// datafile_set details are worked out only when a listener or an info diagnostic receiver
/// reads them, as in JavaScript.
final class DatafileSetDetailsTests: XCTestCase {
    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [T] = []
        func add(_ item: T) { lock.lock(); items.append(item); lock.unlock() }
        var all: [T] { lock.lock(); defer { lock.unlock() }; return items }
    }

    private func datafile(_ revision: String, _ country: String = "nl", features: Bool = true) -> String {
        let traffic = #"[{"key":"all","conditions":"*","percentage":100000}]"#
        let featureMap = features ? """
        {"checkout":{"hash":"checkout-1","bucketBy":"userId","conditions":"benelux","traffic":\(traffic)},
         "payments":{"hash":"payments-1","bucketBy":"userId","conditions":{"feature":"checkout"},"traffic":\(traffic)},
         "simple":{"hash":"simple-1","bucketBy":"userId","traffic":\(traffic)}}
        """ : "{}"
        return """
        {"schemaVersion":"4","revision":"\(revision)","segments":{
         "netherlands":{"conditions":{"attribute":"country","operator":"equals","value":"\(country)"}},
         "benelux":{"conditions":["netherlands"]}},"features":\(featureMap),"variables":{}}
        """
    }

    private func create(_ revision: String, _ level: LogLevel, _ diagnostics: Box<FeaturevisorDiagnostic>? = nil) throws -> Featurevisor {
        var handler: FeaturevisorDiagnosticHandler?
        if let diagnostics {
            handler = { diagnostic in diagnostics.add(diagnostic) }
        }
        return createFeaturevisor(FeaturevisorOptions(
            datafile: try DatafileContent.fromJSON(datafile(revision)),
            logLevel: level,
            onDiagnostic: handler
        ))
    }

    private func sorted(_ payload: EventPayload, _ key: String) -> [String] {
        (payload.params[key]?.asArray() ?? []).compactMap { $0.asString() }.sorted()
    }

    func testAnUpdateNobodyReadsStillAppliesAndReportsNothing() throws {
        let diagnostics = Box<FeaturevisorDiagnostic>()
        let f = try create("1", .warn, diagnostics)
        let context: Context = ["userId": .string("user-4"), "country": .string("be")]
        XCTAssertFalse(f.isEnabled("payments", context))
        XCTAssertTrue(f.setDatafile(json: datafile("2", "be")))
        XCTAssertTrue(f.setDatafile(json: datafile("3", "be", features: false)))
        XCTAssertTrue(f.isEnabled("payments", context))
        XCTAssertEqual(f.getRevision(), "3")
        XCTAssertTrue(diagnostics.all.isEmpty)
    }

    func testALateListenerReceivesWhatAFreshInstanceWould() throws {
        let quiet = try create("1", .fatal)
        let listening = try create("1", .fatal)
        let always = Box<EventPayload>()
        _ = listening.on(.datafileSet) { always.add($0) }
        for f in [quiet, listening] {
            _ = f.setDatafile(json: datafile("2", "de"))
            _ = f.setDatafile(json: datafile("3", "be"), replace: true)
            _ = f.setDatafile(json: #"{"schemaVersion":"4","revision":"4","segments":{},"features":{}}"#)
        }
        let late = Box<EventPayload>()
        _ = quiet.on(.datafileSet) { late.add($0) }
        for f in [quiet, listening] { _ = f.setDatafile(json: datafile("5", "lu")) }
        XCTAssertEqual(late.all.count, 1)
        let last = try XCTUnwrap(always.all.last)
        for key in ["features", "variables", "segments"] {
            XCTAssertEqual(sorted(late.all[0], key), sorted(last, key), key)
        }
        XCTAssertEqual(sorted(late.all[0], "features"), ["checkout", "payments"])
        XCTAssertEqual(sorted(late.all[0], "segments"), ["netherlands"])
    }

    func testSetLogLevelInfoBringsTheDiagnosticBack() throws {
        let diagnostics = Box<FeaturevisorDiagnostic>()
        let f = try create("1", .warn, diagnostics)
        _ = f.setDatafile(json: datafile("2", "de"))
        f.setLogLevel(.info)
        _ = f.setDatafile(json: datafile("3", "be"))
        XCTAssertEqual(diagnostics.all.map(\.code), ["datafile_set"])
        XCTAssertEqual(diagnostics.all.first?.details["previousRevision"], .string("2"))
    }

    func testAChildsListenerAndModuleSubscriptionsAtInfoCount() throws {
        let f = try create("1", .fatal)
        let child = f.spawn(["country": .string("be")])
        let events = Box<EventPayload>()
        let stop = child.on(.datafileSet) { events.add($0) }
        _ = f.setDatafile(json: datafile("2", "be"))
        XCTAssertEqual(events.all.count, 1)
        stop()
        _ = f.setDatafile(json: datafile("3", "de"))
        XCTAssertEqual(events.all.count, 1)

        let api = Box<FeaturevisorModuleApi>()
        _ = f.addModule(FeaturevisorModule(name: "details-test", setup: { api.add($0) }))
        let moduleApi = try XCTUnwrap(api.all.first)
        let warn = Box<FeaturevisorDiagnostic>()
        let info = Box<FeaturevisorDiagnostic>()
        let stopWarn = moduleApi.onDiagnostic({ warn.add($0) }, options: FeaturevisorModuleDiagnosticOptions(logLevel: .warn))
        _ = f.setDatafile(json: datafile("4", "be"))
        XCTAssertTrue(warn.all.isEmpty)
        let stopInfo = moduleApi.onDiagnostic({ info.add($0) }, options: FeaturevisorModuleDiagnosticOptions(logLevel: .info))
        _ = f.setDatafile(json: datafile("5", "de"))
        XCTAssertEqual(info.all.map(\.code), ["datafile_set"])
        stopInfo()
        stopWarn()
        _ = f.setDatafile(json: datafile("6", "be"))
        XCTAssertEqual(info.all.count, 1)
    }
}
