import XCTest
@testable import GitBridgeCore
import Darwin

final class RunnerTests: XCTestCase, @unchecked Sendable {
    func testOutputLimitCannotBeMistakenForCompleteOutput() async throws {
        let data = Data(repeating: 65, count: 100)
        let result = try await GitRunner(executable: "/bin/cat").run([], input: data, outputLimit: 64)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdout.count, 64)
        XCTAssertTrue(result.outputTruncated)
        XCTAssertThrowsError(try result.checked())
    }
    func testCapabilityDetectionDoesNotTrustVersionOnly() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("GitBridge-Probe-\(UUID().uuidString)")
        try FileSystem.directory(root); defer { try? FileManager.default.removeItem(at: root) }
        let stub = root.appendingPathComponent("fake-git")
        try FileSystem.write(Data("#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then echo 'git version 2.50.1'; fi\nexit 0\n".utf8), to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        do { _ = try await GitInstallation.detect(GitRunner(executable: stub.path)); XCTFail("仅伪造 version 不应通过能力检测") }
        catch { XCTAssertTrue(error.localizedDescription.contains("能力检测失败")) }
    }
    func testBinaryInputAndOutput() async throws {
        let bytes = Data([0, 255, 10, 13, 128, 65])
        let result = try await GitRunner(executable: "/bin/cat").run([], input: bytes).checked()
        XCTAssertEqual(result.stdout, bytes)
    }
    func testBothStreamsDrainAndTimeout() async throws {
        let result = try await GitRunner(executable: "/bin/sh").run(["-c", "while :; do printf 'out'; printf 'err' >&2; done"], timeout: 0.2, outputLimit: 2048)
        XCTAssertTrue(result.timedOut)
        XCTAssertFalse(result.stdout.isEmpty)
        XCTAssertFalse(result.stderr.isEmpty)
    }
    func testCancellationTerminatesProcessGroup() async throws {
        let job = Task { try await GitRunner(executable: "/bin/sh").run(["-c", "sleep 30 & echo $!; wait"], timeout: 35) }
        try await Task.sleep(for: .milliseconds(180))
        job.cancel()
        let result = try await job.value
        XCTAssertTrue(result.wasCancelled)
        if let child = Int32(result.text) { XCTAssertEqual(kill(child, 0), -1) }
    }
    func testProgressHandlesSplitUTF8AndCarriageReturn() {
        let recorder = EventRecorder()
        let decoder = ProgressDecoder(sink: { recorder.add($0) })
        let data = Data("Writing objects: 42% 中文\rremote: done\n".utf8)
        for byte in data { decoder.consume(stream: "stderr", data: Data([byte])) }
        decoder.finish()
        XCTAssertEqual(recorder.events.first?.fraction, 0.42)
        XCTAssertTrue(recorder.events.first?.message.contains("中文") == true)
        XCTAssertEqual(recorder.events.count, 2)
    }
}

final class EventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [ProgressEvent] = []
    var events: [ProgressEvent] { lock.lock(); defer { lock.unlock() }; return values }
    func add(_ event: ProgressEvent) { lock.lock(); defer { lock.unlock() }; values.append(event) }
}
