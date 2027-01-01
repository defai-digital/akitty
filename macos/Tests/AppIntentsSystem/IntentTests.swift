import AppIntentsTesting
import XCTest

/// This UI test has no dependency on AkittyKit. It can only obtain or use
/// a pane reference through the system App Intents infrastructure.
final class IntentTests: XCTestCase {
    @MainActor func testSystemResolvesListsQueriesAndTypedStatus() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let url = root.appendingPathComponent("IntentFixture.app")
        let id = try XCTUnwrap(Bundle(url: url)?.bundleIdentifier)
        guard id.hasPrefix("com.defai.akitty.tests.host-") else { return XCTFail("Expected a private fixture") }
        let target = XCUIApplication(url: url)
        target.launchEnvironment["AKITTY_TEST_FIXTURE_ID"] = id
        target.launch()
        defer { target.terminate() }
        let ready = root.appendingPathComponent("ready")
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: ready.path) {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(try String(contentsOf: ready, encoding: .utf8), id)

        let definitions = IntentDefinitions(bundleIdentifier: id)
        let workspaces = definitions.entities["WorkspacePaneEntity"]
        let terminals = definitions.entities["TerminalEntity"]
        let list = try await definitions.intents["ListWorkspacePanesIntent"].makeIntent().run()
        let panes: [AnyAppEntity] = try list.value
        XCTAssertEqual(panes.count, 1)
        let pane = try XCTUnwrap(panes.first)
        try workspaces.isInstance(pane)
        let name: String = try pane.name
        let connection: String = try pane.connection
        XCTAssertEqual(name, "intent-test · Pane 1")
        XCTAssertEqual(connection, "This Mac")
        let matches = try await workspaces.entities(matching: "intent-test")
        XCTAssertEqual(matches.map(\.identifier), [pane.identifier])
        let status = try await definitions.intents["GetWorkspacePaneStatusIntent"].makeIntent(pane: pane).run()
        let current: AnyAppEntity = try status.value
        XCTAssertEqual(current.identifier, pane.identifier)
        let currentName: String = try current.name
        let currentConnection: String = try current.connection
        XCTAssertEqual(currentName, name)
        XCTAssertEqual(currentConnection, connection)
        let ordinary = try await definitions.intents["ListTerminalsIntent"].makeIntent().run()
        let ordinaryPanes: [AnyAppEntity] = try ordinary.value
        XCTAssertEqual(ordinaryPanes.count, 1)
        let terminal = try XCTUnwrap(ordinaryPanes.first)
        try terminals.isInstance(terminal)
        XCTAssertNotEqual(terminal.identifier, pane.identifier)
        let title: String = try terminal.name
        let location: String = try terminal.paneLocation
        XCTAssertEqual(location, "Window 1, Tab 1, Pane 1")
        XCTAssertFalse(title.isEmpty)
        let byTitle = try await terminals.entities(matching: title)
        XCTAssertEqual(byTitle.map(\.identifier), [terminal.identifier])
        let byLocation = try await terminals.entities(matching: location)
        XCTAssertEqual(byLocation.map(\.identifier), [terminal.identifier])
        let statusResult = try await definitions.intents["GetTerminalStatusIntent"].makeIntent(terminal: terminal).run()
        let result: AnyAppEntity = try statusResult.value
        XCTAssertEqual(result.identifier, terminal.identifier)
        let resultTitle: String = try result.name
        let resultLocation: String = try result.paneLocation
        let ownership: String = try result.inputOwnership
        XCTAssertEqual(resultTitle, title)
        XCTAssertEqual(resultLocation, location)
        XCTAssertEqual(ownership, "Human-controlled input")
        let waited = try await definitions.intents["WaitForTerminalIdleIntent"].makeIntent(terminal: terminal, timeout: 1).run()
        let reclaimed = try await definitions.intents["ReclaimTerminalControlIntent"].makeIntent(terminal: terminal).run()
        for returned in [waited, reclaimed] {
            let same: AnyAppEntity = try returned.value
            XCTAssertEqual(same.identifier, terminal.identifier)
            let owner: String = try same.inputOwnership
            XCTAssertEqual(owner, "Human-controlled input")
        }
    }
}
