import XCTest
import AppKit
@testable import AkittyKit

final class SoundSettingsTests: XCTestCase {
    private func defaults(_ name: String) throws -> (UserDefaults, String) {
        let suite = "akitty-sound-\(name)-" + UUID().uuidString
        return (try XCTUnwrap(UserDefaults(suiteName: suite)), suite)
    }

    func testEverySoundIsOffByDefaultAndEachSwitchPersists() throws {
        XCTAssertFalse(TerminalPreferences().audibleBell)
        XCTAssertFalse(TerminalPreferences().errorSound)
        let older = try JSONDecoder().decode(TerminalPreferences.self, from: Data(#"{"fontName":"Menlo","fontSize":18,"scrollback":1000}"#.utf8))
        XCTAssertFalse(older.audibleBell)
        XCTAssertFalse(older.errorSound, "error sounds used to play by default; older saves become silent too")
        XCTAssertEqual(older.fontSize, 18)
        let (defaults, suite) = try defaults("persist"); defer { defaults.removePersistentDomain(forName: suite) }
        var settings = older; settings.audibleBell = true; settings.errorSound = true
        try settings.save(to: defaults)
        XCTAssertEqual(TerminalPreferences.load(from: defaults), settings)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
        XCTAssertNil(saved["silentMode"], "Silent mode is no longer written")
        var draft = PreferencesDraft(preferences: older, automaticChecks: false)
        draft.draft.errorSound = true
        XCTAssertTrue(draft.hasChanges)
    }

    func testSavedSilentModeKeepsEverySoundOffAndMalformedValuesStayQuiet() throws {
        let silent = try JSONDecoder().decode(TerminalPreferences.self, from: Data(#"{"fontSize":18,"audibleBell":true,"silentMode":true}"#.utf8))
        XCTAssertFalse(silent.audibleBell)
        XCTAssertFalse(silent.errorSound)
        XCTAssertEqual(silent.fontSize, 18)
        let bell = try JSONDecoder().decode(TerminalPreferences.self, from: Data(#"{"audibleBell":true,"silentMode":false}"#.utf8))
        XCTAssertTrue(bell.audibleBell, "a bell the user turned on keeps ringing")
        XCTAssertFalse(bell.errorSound)
        let malformed = try JSONDecoder().decode(TerminalPreferences.self, from: Data(#"{"fontSize":18,"audibleBell":"yes","errorSound":1}"#.utf8))
        XCTAssertFalse(malformed.audibleBell)
        XCTAssertFalse(malformed.errorSound)
        XCTAssertEqual(malformed.fontSize, 18)
    }

    @MainActor func testOpenPaneIsSilentByDefaultAndFollowsEachSwitch() throws {
        _ = NSApplication.shared
        let (defaults, suite) = try defaults("live"); defer { defaults.removePersistentDomain(forName: suite) }
        var settings = TerminalPreferences.load(from: defaults)
        let terminal = try TerminalView(headless: true, forceSoftware: true, forceShaderFailure: false, initial: settings, defaults: defaults)
        defer { terminal.shutdown() }
        var sounds = 0, bells = 0, statuses: [String] = []
        terminal.playAlertSound = { sounds += 1 }
        terminal.onBell = { bells += 1 }
        terminal.onStatus = { statuses.append($0) }
        func bell() throws {
            _ = try terminal.session.call("feed", ["text": "\u{7}"])
            terminal.applySnapshot(.success(try terminal.session.snapshot()))
        }
        func fail(_ message: String) { terminal.applySnapshot(.failure(AkittyError.core(message))) }
        func waitOutRateLimit() { Thread.sleep(forTimeInterval: 1.05) }

        try bell(); fail("Default error")
        XCTAssertEqual(sounds, 0, "nothing makes a sound by default")
        XCTAssertEqual(bells, 1, "the bell still reaches the tab indicator")
        XCTAssertTrue(statuses.contains("Default error"), "errors are still shown")

        settings.errorSound = true; try settings.save(to: defaults)
        try bell(); fail("Audible error")
        XCTAssertEqual(sounds, 1, "the error switch does not turn on the bell")

        waitOutRateLimit()
        settings.errorSound = false; settings.audibleBell = true; try settings.save(to: defaults)
        fail("Quiet error"); try bell()
        XCTAssertEqual(sounds, 2, "the bell switch does not turn on error sounds")

        waitOutRateLimit()
        settings.audibleBell = false; try settings.save(to: defaults)
        try bell()
        XCTAssertEqual(sounds, 2, "turning the bell off mutes the open pane")
        XCTAssertEqual(bells, 4)
    }

    @MainActor func testUnboundCommandShortcutIsQuietUnlessErrorSoundsAreOn() throws {
        _ = NSApplication.shared
        let (defaults, suite) = try defaults("command"); defer { defaults.removePersistentDomain(forName: suite) }
        var settings = TerminalPreferences(); try settings.save(to: defaults)
        let terminal = try TerminalView(headless: true, forceSoftware: true, forceShaderFailure: false, initial: settings, defaults: defaults)
        defer { terminal.shutdown() }
        var sounds = 0
        terminal.playAlertSound = { sounds += 1 }
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0,
                                                   context: nil, characters: "j", charactersIgnoringModifiers: "j", isARepeat: false, keyCode: 38))
        terminal.keyDown(with: event)
        XCTAssertEqual(sounds, 0)
        settings.errorSound = true; try settings.save(to: defaults)
        terminal.keyDown(with: event)
        XCTAssertEqual(sounds, 1)
    }
}
