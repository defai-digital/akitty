import AppKit
import XCTest
@testable import AkittyKit

final class AgentTaskTests: XCTestCase {
    private func fixture() throws -> (URL, AgentTaskGit.Repository) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Akitty task \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let repo = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: false)
        try git(["init", "-b", "main"], in: repo)
        try "before\n".write(to: repo.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
        try ".env\n".write(to: repo.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try git(["add", "."], in: repo)
        try git(["-c", "user.name=Test", "-c", "user.email=test@example.org", "commit", "-m", "Base"], in: repo)
        return (root, try AgentTaskGit.repository(at: repo.path))
    }

    private func git(_ arguments: [String], in directory: URL) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        task.arguments = ["-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false"] + arguments
        task.currentDirectoryURL = directory
        task.standardOutput = FileHandle.nullDevice
        try task.run()
        task.waitUntilExit()
        XCTAssertEqual(task.terminationStatus, 0)
    }

    private func createTask(root: URL, repo: AgentTaskGit.Repository, branch: String = "task/one") throws -> AgentTask {
        try AgentTaskGit.makeTask(in: repo, branch: branch, base: "main", existing: nil,
                                  storage: root.appendingPathComponent("worktrees"), agentID: "codex")
    }

    func testWorktreeAndReviewKeepTasksSeparateAndTrackTheChosenBase() throws {
        let (root, repo) = try fixture()
        let task = try createTask(root: root, repo: repo)
        let other = try createTask(root: root, repo: repo, branch: "task/two")
        let directory = URL(fileURLWithPath: task.worktree)
        XCTAssertNotEqual(task.id, other.id)
        XCTAssertEqual(task.baseCommit, other.baseCommit)
        XCTAssertNotEqual(task.worktree, other.worktree)

        try "committed\n".write(to: directory.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
        try git(["add", "."], in: directory)
        try git(["-c", "user.name=Test", "-c", "user.email=test@example.org", "commit", "-m", "Task work"], in: directory)
        try "unstaged\n".write(to: directory.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
        try "work\n".write(to: directory.appendingPathComponent("new file.txt"), atomically: true, encoding: .utf8)
        try "local\n".write(to: directory.appendingPathComponent(".env"), atomically: true, encoding: .utf8)

        let review = try AgentTaskGit.review(task)
        XCTAssertTrue(review.diff.contains("-before\n"))
        XCTAssertTrue(review.diff.contains("+unstaged\n"))
        XCTAssertEqual(review.untracked, ["new file.txt"])
        XCTAssertFalse(review.truncated)
        XCTAssertTrue(try AgentTaskGit.review(other).diff.isEmpty)
        XCTAssertEqual(try String(contentsOfFile: repo.root + "/tracked.txt", encoding: .utf8), "before\n")

        let existing = try AgentTaskGit.makeTask(in: repo, branch: "", base: "main", existing: task.worktree, storage: root, agentID: nil)
        XCTAssertEqual(existing.worktree, task.worktree)
        XCTAssertEqual(existing.name, task.name)
        let (foreignRoot, foreign) = try fixture()
        XCTAssertThrowsError(try AgentTaskGit.makeTask(in: repo, branch: "", base: "main", existing: foreign.root,
                                                        storage: foreignRoot, agentID: nil))
        XCTAssertThrowsError(try createTask(root: root, repo: repo, branch: "-option"))
        XCTAssertThrowsError(try createTask(root: root, repo: repo, branch: task.name))
    }

    func testDiffPreviewIsBounded() throws {
        let (root, repo) = try fixture()
        let task = try createTask(root: root, repo: repo)
        try String(repeating: "long line with some text\n", count: 30_000)
            .write(toFile: task.worktree + "/tracked.txt", atomically: true, encoding: .utf8)
        let review = try AgentTaskGit.review(task)
        XCTAssertTrue(review.truncated)
        XCTAssertLessThanOrEqual(review.diff.utf8.count, 512 * 1024)
    }

    func testReviewDoesNotInvokeExternalGitFiltersOrDiffCommands() throws {
        let (root, repo) = try fixture()
        let task = try createTask(root: root, repo: repo)
        let checkout = URL(fileURLWithPath: task.worktree)
        let command = "touch review-helper-ran; cat"
        try git(["config", "filter.example.clean", command], in: checkout)
        try git(["config", "filter.example.process", command], in: checkout)
        try git(["config", "filter.example.required", "true"], in: checkout)
        try git(["config", "diff.external", command], in: checkout)
        try git(["config", "alias.diff", "!" + command], in: checkout)
        try "tracked.txt filter=example\n".write(to: checkout.appendingPathComponent(".gitattributes"), atomically: true, encoding: .utf8)
        try "changed\n".write(to: checkout.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
        let preview = try AgentTaskGit.review(task)
        XCTAssertTrue(preview.filtersDisabled)
        XCTAssertTrue(preview.diff.contains("+changed"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("review-helper-ran").path))
    }

    @MainActor func testOpensThreePanesAndRestoresTaskIdentityWithConversation() throws {
        _ = NSApplication.shared
        let (root, repo) = try fixture()
        let task = try createTask(root: root, repo: repo)
        let suite = "AkittyTaskTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AkittyApplication(), reopened = AkittyApplication()
        defer {
            for controller in [app, reopened].flatMap(\.windows) {
                controller.panes.forEach { $0.terminal.shutdown() }
                controller.window?.orderOut(nil)
            }
        }
        app.workspaceDefaults = defaults
        WorkspaceStore.setEnabled(true, defaults)
        let terminal = try app.openAgentTask(task, profile: nil, headless: true)
        let conversation = AgentConversation(agent: "codex", sessionID: "task-conversation", reported: 123)
        app.agentRequests.offerResume(conversation, in: terminal)
        app.saveWorkspace()
        let window = try XCTUnwrap(app.windows.first)
        XCTAssertEqual(window.panes.map(\.terminal.startingDirectory), Array(repeating: task.worktree, count: 3))
        XCTAssertEqual(window.panes.compactMap(\.terminal.agentTask?.role), AgentTaskPane.Role.allCases)
        XCTAssertTrue(window.captureLayout().tabs[0].panes.allSatisfy { $0.task == nil })
        XCTAssertThrowsError(try app.openAgentTask(task, profile: nil, headless: true))
        XCTAssertEqual(app.windows.count, 1)

        reopened.workspaceDefaults = defaults
        XCTAssertTrue(try reopened.restoreWorkspaceIfEnabled(headless: true))
        let restored = try XCTUnwrap(reopened.terminal(for: task, role: .agent))
        XCTAssertNotEqual(restored.session.id, terminal.session.id)
        XCTAssertEqual(reopened.agentRequests.resumeOffer(for: restored.session.id)?.conversation, conversation)
        XCTAssertNil(reopened.agentRequests.resumeOffer(for: try XCTUnwrap(reopened.terminal(for: task, role: .tests)).session.id))
        reopened.showTaskReview(task)
        XCTAssertTrue(reopened.taskReview?.window?.isVisible == true)
        reopened.taskReview?.close()
    }

    @MainActor func testUnavailableTaskDirectoryDoesNotRelabelFallbackShellOrOfferResume() throws {
        _ = NSApplication.shared
        let (root, repo) = try fixture()
        let task = try createTask(root: root, repo: repo)
        let suite = "AkittyTaskTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AkittyApplication()
        defer { app.windows.forEach { $0.window?.close() } }
        app.workspaceDefaults = defaults
        WorkspaceStore.setEnabled(true, defaults)
        let saved = WindowLayout.Pane(directory: task.worktree + "/missing", agent: AgentConversation(agent: "codex", sessionID: "old-task", reported: 123),
                                      task: AgentTaskPane(task: task, role: .agent))
        WorkspaceStore.save(WindowLayout(windows: [.init(tabs: [.init(panes: [saved])])]), defaults)
        XCTAssertTrue(try app.restoreWorkspaceIfEnabled(headless: true))
        let terminal = try XCTUnwrap(app.windows.first?.panes.first?.terminal)
        XCTAssertNil(terminal.agentTask)
        XCTAssertNil(app.agentRequests.resumeOffer(for: terminal.session.id))
        XCTAssertTrue(try terminal.session.recentText().contains("saved task folder"))
    }

    func testCommandEvidenceKeepsExitStatusAndOutputFromTheSameCommand() throws {
        let session = try TerminalSession(headless: true)
        defer { try? session.close() }
        let shell = "\u{1b}]772;bnBtIHRlc3Q=\u{7}\u{1b}]133;C\u{7}failed\r\n\u{1b}]133;D;2\u{7}"
        _ = try session.call("feed", ["text": shell])
        _ = try session.call("feed", ["text": "\u{1b}]133;C\u{7}next command\r\n\u{1b}]133;D;0\u{7}"])
        let commands = try ObservedTaskCommand.history(from: session)
        XCTAssertEqual(commands.map(\.exit_code), [0, 2])
        let test = try XCTUnwrap(commands.last)
        XCTAssertEqual(test.label, "Exit 2 · npm test")
        XCTAssertTrue(try test.output(from: session).contains("failed"))
        XCTAssertFalse(try test.output(from: session).contains("next command"))
    }
}
