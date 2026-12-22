import XCTest
@testable import Featurevisor

/// The module API's count of changes to what evaluations read.
final class ModuleGenerationTests: XCTestCase {
    func testGrowsWithEveryChangeAndBeforeAListenerHearsOfIt() {
        final class Seen: @unchecked Sendable {
            var api: FeaturevisorModuleApi?
            var heard: [UInt64] = []
        }
        let seen = Seen()
        let f = createFeaturevisor(FeaturevisorOptions(logLevel: .fatal))
        _ = f.addModule(FeaturevisorModule(name: "reads", setup: { seen.api = $0 }))
        for event in [EventName.datafileSet, .contextSet, .stickyFeaturesSet, .stickyVariablesSet] {
            _ = f.on(event) { _ in seen.heard.append(seen.api!.getGeneration()) }
        }
        let changes: [() -> Void] = [
            { _ = f.setDatafile(json: #"{"schemaVersion":"4","revision":"1","segments":{},"features":{}}"#) },
            { f.setContext(["country": .string("nl")]) },
            { f.setStickyFeatures([:]) },
            { f.setStickyVariables([:]) },
            { _ = f.addModule(FeaturevisorModule(name: "other")) },
        ]
        for change in changes {
            let before = seen.api!.getGeneration()
            let listened = seen.heard.count
            change()
            XCTAssertGreaterThan(seen.api!.getGeneration(), before)
            if seen.heard.count > listened { XCTAssertGreaterThan(seen.heard[listened], before) }
        }
        XCTAssertEqual(seen.heard.count, 4)
    }
}
