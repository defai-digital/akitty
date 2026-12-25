import XCTest
@testable import AkittyKit

final class ThroughputSettingsTests: XCTestCase {
    func testStandardIsTheDefaultAndUltraPersists() throws {
        XCTAssertEqual(TerminalPreferences().throughput, .standard)
        let older = try JSONDecoder().decode(TerminalPreferences.self, from: Data(#"{"fontSize":18}"#.utf8))
        XCTAssertEqual(older.throughput, .standard, "settings saved before the switch existed stay on Standard")
        let suite = "akitty-throughput-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite)); defer { defaults.removePersistentDomain(forName: suite) }
        var settings = older; settings.throughput = .ultra
        try settings.save(to: defaults)
        XCTAssertEqual(TerminalPreferences.load(from: defaults), settings)
        var draft = PreferencesDraft(preferences: older, automaticChecks: false)
        draft.draft.throughput = .ultra
        XCTAssertTrue(draft.hasChanges)
    }

    func testMalformedModeFallsBackWithoutResettingOtherSettings() throws {
        for mode in [#""turbo""#, "true", "null"] {
            let value = try JSONDecoder().decode(TerminalPreferences.self, from: Data(#"{"fontSize":18,"throughput":\#(mode)}"#.utf8))
            XCTAssertEqual(value.throughput, .standard)
            XCTAssertEqual(value.fontSize, 18)
        }
    }

    func testCoreAcceptsEveryMode() throws {
        defer { try? TerminalThroughput.standard.apply() }
        for mode in TerminalThroughput.allCases { XCTAssertNoThrow(try mode.apply()) }
        XCTAssertThrowsError(try CoreBridge.call(["op": "throughput", "mode": "turbo"]))
    }
}
