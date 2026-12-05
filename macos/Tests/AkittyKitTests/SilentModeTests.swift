import XCTest
import AppKit
@testable import AkittyKit

final class SilentModeTests: XCTestCase {
    func testLegacyPreferencesKeepTheirValuesAndSilentModePersists() throws {
        let older = try JSONDecoder().decode(TerminalPreferences.self, from: Data(#"{"fontName":"Menlo","fontSize":18,"scrollback":1000}"#.utf8))
        XCTAssertFalse(older.silentMode)
        XCTAssertEqual(older.fontSize, 18)
        let suite = "akitty-silent-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var settings = older; settings.silentMode = true
        try settings.save(to: defaults)
        XCTAssertEqual(TerminalPreferences.load(from: defaults), settings)
        var draft = PreferencesDraft(preferences: older, automaticChecks: false)
        draft.draft.silentMode = true
        XCTAssertTrue(draft.hasChanges)
    }

    func testMalformedBellSettingRecoversWithoutResettingOtherPreferences() throws {
        let settings = try JSONDecoder().decode(TerminalPreferences.self, from: Data(#"{"fontSize":18,"audibleBell":"yes","silentMode":true}"#.utf8))
        XCTAssertFalse(settings.audibleBell)
        XCTAssertEqual(settings.fontSize, 18)
        XCTAssertTrue(settings.silentMode)
    }

    @MainActor func testOpenTerminalMutesSoundsButKeepsBellAndErrorNotifications() throws {
        _ = NSApplication.shared
        let suite = "akitty-silent-live-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var settings = TerminalPreferences(); settings.audibleBell = true; settings.silentMode = true
        try settings.save(to: defaults)
        let terminal = try TerminalView(headless: true, forceSoftware: true, forceShaderFailure: false, initial: settings, defaults: defaults)
        defer { terminal.shutdown() }
        var sounds = 0, bells = 0, statuses: [String] = []
        terminal.playAlertSound = { sounds += 1 }
        terminal.onBell = { bells += 1 }
        terminal.onStatus = { statuses.append($0) }
        let size = terminal.cellSize
        func bell() throws {
            _ = try terminal.session.call("feed", ["text": "\u{7}"])
            terminal.applySnapshot(.success(try terminal.session.snapshot()))
        }
        try bell()
        terminal.applySnapshot(.failure(AkittyError.core("Visible test error")))
        XCTAssertEqual(sounds, 0)
        XCTAssertEqual(bells, 1)
        XCTAssertTrue(statuses.contains("Visible test error"))
        settings.silentMode = false; try settings.save(to: defaults)
        try bell()
        terminal.applySnapshot(.failure(AkittyError.core("Another visible test error")))
        XCTAssertEqual(sounds, 2, "turning Silent mode off applies immediately to the open pane")
        XCTAssertEqual(bells, 2)
        XCTAssertTrue(statuses.contains("Another visible test error"))
        XCTAssertEqual(terminal.cellSize, size)
    }

    @MainActor func testAudibleBellDefaultsOffAndCanBeChangedForAnOpenPane() throws {
        _ = NSApplication.shared
        let suite = "akitty-bell-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(TerminalPreferences.load(from: defaults).audibleBell)
        defaults.set(Data(#"{"fontSize":18,"silentMode":false}"#.utf8), forKey: "terminalPreferences")
        let older = TerminalPreferences.load(from: defaults)
        XCTAssertFalse(older.audibleBell)
        XCTAssertEqual(older.fontSize, 18)
        let terminal = try TerminalView(headless: true, forceSoftware: true, forceShaderFailure: false, initial: older, defaults: defaults)
        defer { terminal.shutdown() }
        var sounds = 0, bells = 0
        terminal.playAlertSound = { sounds += 1 }
        terminal.onBell = { bells += 1 }
        func bell(in terminal: TerminalView) throws {
            _ = try terminal.session.call("feed", ["text": "\u{7}"])
            terminal.applySnapshot(.success(try terminal.session.snapshot()))
        }

        try bell(in: terminal)
        XCTAssertEqual(sounds, 0)
        terminal.applySnapshot(.failure(AkittyError.core("Test error")))
        XCTAssertEqual(sounds, 1, "the bell switch only changes the terminal bell sound")

        var draft = PreferencesDraft(preferences: older, automaticChecks: false)
        draft.draft.audibleBell = true
        XCTAssertTrue(draft.hasChanges)
        try draft.draft.save(to: defaults)
        XCTAssertEqual(TerminalPreferences.load(from: defaults), draft.draft)
        try bell(in: terminal)
        try bell(in: terminal)
        XCTAssertEqual(sounds, 2, "a live pane plays the enabled bell with the existing rate limit")

        let anotherPane = try TerminalView(headless: true, forceSoftware: true, forceShaderFailure: false, initial: draft.draft, defaults: defaults)
        defer { anotherPane.shutdown() }
        anotherPane.playAlertSound = { sounds += 1 }
        anotherPane.onBell = { bells += 1 }
        try older.save(to: defaults)
        XCTAssertFalse(TerminalPreferences.load(from: defaults).audibleBell)
        try bell(in: anotherPane)
        XCTAssertEqual(sounds, 2, "turning the bell off mutes an open pane even before its first bell")
        XCTAssertEqual(bells, 4, "all bells reach the tab notification path")
    }
}
