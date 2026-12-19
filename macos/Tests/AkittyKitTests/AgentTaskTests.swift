import AppKit
import XCTest
@testable import AkittyKit

final class AgentTaskTests: XCTestCase {
    func testGitNoMatchRequiresANormalExitWithEmptyDiagnostics() {
        XCTAssertNoThrow(try AgentTaskGit.checkExit(reason: .exit, status: 1, diagnostics: Data(), acceptsNoMatch: true))
        XCTAssertThrowsError(try AgentTaskGit.checkExit(reason: .uncaughtSignal, status: SIGHUP, diagnostics: Data(), acceptsNoMatch: true))
        XCTAssertThrowsError(try AgentTaskGit.checkExit(reason: .exit, status: 1, diagnostics: Data([10]), acceptsNoMatch: true))
        XCTAssertThrowsError(try AgentTaskGit.checkExit(reason: .exit, status: 1, diagnostics: Data(), acceptsNoMatch: false))
    }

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

    func testReviewIncludesUpdatedSubmodulePointersAndQuotesUntrackedNames() throws {
        let (root, repo) = try fixture()
        let task = try createTask(root: root, repo: repo)
        let checkout = URL(fileURLWithPath: task.worktree)
        try git(["update-index", "--add", "--cacheinfo", "160000,\(task.baseCommit),dependency"], in: checkout)
        try "local\n".write(to: checkout.appendingPathComponent("two\nlines.txt"), atomically: true, encoding: .utf8)
        let preview = try AgentTaskGit.review(task)
        XCTAssertTrue((preview.diff + preview.indexDiff).contains("Subproject commit \(task.baseCommit)"))
        XCTAssertEqual(preview.untracked, [#""two\nlines.txt""#])
        try git(["-c", "user.name=Test", "-c", "user.email=test@example.org", "commit", "-m", "Add submodule pointer"], in: checkout)
        let committed = try AgentTaskGit.review(task)
        XCTAssertTrue((committed.diff + committed.indexDiff).contains("Subproject commit \(task.baseCommit)"))
    }

    func testReviewIncludesStagedEditsEvenWhenTheWorkingFileMatchesBase() throws {
        let (root, repo) = try fixture()
        let task = try createTask(root: root, repo: repo)
        let checkout = URL(fileURLWithPath: task.worktree)
        let file = checkout.appendingPathComponent("tracked.txt")
        try "only staged\n".write(to: file, atomically: true, encoding: .utf8)
        try git(["add", "tracked.txt"], in: checkout)
        try "before\n".write(to: file, atomically: true, encoding: .utf8)
        let preview = try AgentTaskGit.review(task)
        XCTAssertTrue(preview.diff.isEmpty)
        XCTAssertTrue(preview.indexDiff.contains("+only staged\n"))
    }

    func testAnExistingCheckoutReinitializedInPlaceDoesNotMatchItsSavedTask() throws {
        let (root, repo) = try fixture()
        let task = try AgentTaskGit.makeTask(in: repo, branch: "", base: "main", existing: repo.root,
                                            storage: root, agentID: nil)
        XCTAssertNotNil(task.checkoutIdentity)
        XCTAssertTrue(task.hasOriginalCheckout)
        var legacy = task
        legacy.checkoutIdentity = nil
        XCTAssertTrue(try JSONDecoder().decode(AgentTask.self, from: JSONEncoder().encode(legacy)).hasOriginalCheckout)
        let checkout = URL(fileURLWithPath: repo.root)
        try FileManager.default.moveItem(at: checkout.appendingPathComponent(".git"), to: root.appendingPathComponent("old-git"))
        try git(["init", "-b", "other"], in: checkout)
        XCTAssertFalse(task.hasOriginalCheckout)
        XCTAssertThrowsError(try AgentTaskGit.review(task))
    }

    func testCreationRefusesASourceRepositoryReplacedAtTheSamePath() throws {
        let (root, repo) = try fixture()
        let checkout = URL(fileURLWithPath: repo.root)
        try FileManager.default.moveItem(at: checkout.appendingPathComponent(".git"), to: root.appendingPathComponent("retired-git"))
        try git(["init", "-b", "main"], in: checkout)
        try git(["add", "."], in: checkout)
        try git(["-c", "user.name=Test", "-c", "user.email=test@example.org", "commit", "-m", "Replacement"], in: checkout)
        XCTAssertThrowsError(try createTask(root: root, repo: repo))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("worktrees").path))
    }

    func testCopiedWorktreePointerDoesNotBindToTheMovedCheckout() throws {
        let (root, repo) = try fixture()
        let task = try createTask(root: root, repo: repo)
        let original = URL(fileURLWithPath: task.worktree)
        let moved = root.appendingPathComponent("moved task")
        try git(["worktree", "move", original.path, moved.path], in: URL(fileURLWithPath: repo.root))
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
        try FileManager.default.copyItem(at: moved.appendingPathComponent(".git"), to: original.appendingPathComponent(".git"))
        XCTAssertFalse(task.hasOriginalCheckout)
        XCTAssertThrowsError(try AgentTaskGit.review(task))
    }

    func testRelativeGitPointersStillIdentifyTheOriginalWorktree() throws {
        let (root, repo) = try fixture()
        let checkout = root.appendingPathComponent("relative task")
        try git(["worktree", "add", "--relative-paths", "-b", "relative-task", checkout.path, "main"], in: URL(fileURLWithPath: repo.root))
        let task = try AgentTaskGit.makeTask(in: repo, branch: "", base: "main", existing: checkout.path, storage: root, agentID: nil)
        XCTAssertTrue(task.hasOriginalCheckout)
        XCTAssertTrue(try AgentTaskGit.review(task).diff.isEmpty)
    }

    @MainActor func testRestartDropsTaskFromAReplacedCheckout() async throws {
        _ = NSApplication.shared
        let (root, repo) = try fixture()
        let task = try createTask(root: root, repo: repo)
        let app = AkittyApplication()
        defer { app.windows.forEach { $0.window?.close() } }
        let original = try app.openAgentTask(task, profile: nil, headless: true)
        let controller = try XCTUnwrap(app.windows.first)
        let window = try XCTUnwrap(controller.window)
        let checkout = URL(fileURLWithPath: task.worktree)
        try FileManager.default.moveItem(at: checkout, to: root.appendingPathComponent("retired task"))
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: false)
        try git(["init", "-b", "other"], in: checkout)
        window.makeFirstResponder(original)
        controller.restartFocusedPane()
        let sheet = try XCTUnwrap(window.attachedSheet)
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        for _ in 0..<100 where controller.selectedPane === original { try await Task.sleep(nanoseconds: 10_000_000) }
        let replacement = try XCTUnwrap(controller.selectedPane)
        XCTAssertFalse(replacement === original)
        XCTAssertNil(replacement.agentTask)
        XCTAssertNotEqual(replacement.startingDirectory, task.worktree)
    }

    @MainActor func testTaskResumeRequiresTheOriginalWorktree() throws {
        _ = NSApplication.shared
        let (root, repo) = try fixture()
        let task = try createTask(root: root, repo: repo)
        let app = AkittyApplication()
        defer { app.windows.forEach { $0.window?.close() } }
        let terminal = try app.openAgentTask(task, profile: nil, headless: true)
        let conversation = AgentConversation(agent: "codex", sessionID: "chosen", reported: 123)
        let requests = app.agentRequests
        requests.offerResume(conversation, in: terminal)
        var input: [String] = []
        requests.typeInput = { _, text in input.append(text) }
        func reportDirectory(_ path: String) throws {
            let url = URL(fileURLWithPath: path)
            _ = try terminal.session.call("feed", ["text": "\u{1b}]7;\(url.absoluteString)\u{7}\u{1b}]133;A\u{7}"])
        }
        try reportDirectory(repo.root)
        XCTAssertThrowsError(try requests.resume(in: terminal))
        XCTAssertTrue(input.isEmpty)
        requests.offerResume(conversation, in: terminal)
        let replaced = root.appendingPathComponent("old-checkout")
        let path = URL(fileURLWithPath: task.worktree)
        try FileManager.default.moveItem(at: path, to: replaced)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        try git(["init", "-b", "unrelated"], in: path)
        try reportDirectory(task.worktree)
        XCTAssertThrowsError(try requests.resume(in: terminal))
        XCTAssertTrue(input.isEmpty)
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

    @MainActor func testUnavailableTaskSubdirectoryReopensTheWorktreeWithoutOfferingResume() throws {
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
        XCTAssertEqual(terminal.agentTask, saved.task)
        XCTAssertEqual(terminal.startingDirectory, task.worktree)
        XCTAssertNil(app.agentRequests.resumeOffer(for: terminal.session.id))
        XCTAssertTrue(try terminal.session.recentText().contains("saved task folder"))
    }

    @MainActor func testReplacedWorktreeLosesItsTaskAndConversationOnRestore() throws {
        _ = NSApplication.shared
        let (root, repo) = try fixture()
        let task = try createTask(root: root, repo: repo)
        let path = URL(fileURLWithPath: task.worktree)
        try FileManager.default.moveItem(at: path, to: root.appendingPathComponent("moved"))
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        try git(["init", "-b", "other"], in: path)

        let suite = "AkittyTaskTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let app = AkittyApplication()
        defer { app.windows.forEach { $0.window?.close() }; defaults.removePersistentDomain(forName: suite) }
        app.workspaceDefaults = defaults
        WorkspaceStore.setEnabled(true, defaults)
        let saved = WindowLayout.Pane(directory: task.worktree, agent: AgentConversation(agent: "codex", sessionID: "old-task", reported: 123),
                                      task: AgentTaskPane(task: task, role: .agent))
        WorkspaceStore.save(WindowLayout(windows: [.init(tabs: [.init(panes: [saved])])]), defaults)
        XCTAssertTrue(try app.restoreWorkspaceIfEnabled(headless: true))
        let terminal = try XCTUnwrap(app.windows.first?.panes.first?.terminal)
        XCTAssertNil(terminal.agentTask)
        XCTAssertNotEqual(terminal.startingDirectory, task.worktree)
        XCTAssertNil(app.agentRequests.resumeOffer(for: terminal.session.id))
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
