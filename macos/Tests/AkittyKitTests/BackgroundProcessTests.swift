import Foundation
import XCTest
@testable import AkittyKit

final class BackgroundProcessTests: XCTestCase {
    private struct References: Sendable {
        weak var process: Process?
        weak var input: FileHandle?
        weak var output: FileHandle?
        var released: Bool { process == nil && input == nil && output == nil }
    }

    func testBackgroundLaunchPreservesLaunchErrorsAndExitStatus() async throws {
        let exited = try await Task.detached {
            let missing = Process.forBackgroundLaunch()
            missing.executableURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            XCTAssertThrowsError(try missing.run())

            let process = Process.forBackgroundLaunch()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", "exit 23"]
            process.environment = [:]
            try process.run()
            return process
        }.value
        for _ in 0..<200 where exited.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        guard !exited.isRunning else { exited.terminate(); return XCTFail("The short background command did not exit") }
        XCTAssertEqual(exited.terminationReason, .exit)
        XCTAssertEqual(exited.terminationStatus, 23)
    }

    func testBackgroundLaunchReleasesProcessAndInputWithoutARunLoop() async throws {
        // Keep the launching thread away from a run loop, as for workspace
        // relays and CLI probes. Observe only objects we created ourselves.
        let references = try await Task.detached {
            var results: [References] = []
            for index in 0..<12 {
                let process = Process.forBackgroundLaunch()
                let input = Pipe(), output = Pipe()
                defer { try? input.fileHandleForWriting.close() }
                process.executableURL = URL(fileURLWithPath: "/bin/cat")
                process.standardInput = input.fileHandleForReading
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                results.append(References(process: process, input: input.fileHandleForReading, output: output.fileHandleForReading))
                try process.run()
                let interrupt = index.isMultiple(of: 2)
                if interrupt { process.terminate() }
                else { try input.fileHandleForWriting.close() }
                for _ in 0..<200 where process.isRunning { try await Task.sleep(for: .milliseconds(10)) }
                guard !process.isRunning else {
                    process.terminate()
                    XCTFail("Background child did not exit")
                    break
                }
                XCTAssertEqual(process.terminationReason, interrupt ? .uncaughtSignal : .exit)
                XCTAssertEqual(process.terminationStatus, interrupt ? SIGTERM : 0)
            }
            return results
        }.value
        XCTAssertEqual(references.count, 12)
        for _ in 0..<500 where !references.allSatisfy(\.released) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(references.filter { $0.process != nil }.count, 0)
        XCTAssertEqual(references.filter { $0.input != nil }.count, 0)
        XCTAssertEqual(references.filter { $0.output != nil }.count, 0)
    }
}
