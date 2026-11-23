import Foundation
import XCTest
@testable import GitBridgeCore

@MainActor
final class PerformanceTests: XCTestCase {
    private func tracedRunner(in root: URL) throws -> (runner: GitRunner, trace: URL) {
        let trace = root.appendingPathComponent("git-calls-\(UUID().uuidString).txt")
        let executable = root.appendingPathComponent("git-trace-\(UUID().uuidString)")
        let quoted = "'" + trace.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        try FileSystem.write(Data("#!/bin/sh\nprintf '%s\\0' \"$@\" >> \(quoted)\nprintf '\\n' >> \(quoted)\nexec /usr/bin/git \"$@\"\n".utf8), to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return (GitRunner(executable: executable.path), trace)
    }

    func testCachedPreflightStillChecksDirtyFilesLocksAndLiveConfiguration() async throws {
        let f = try await GitFixture.make()
        let traced = try tracedRunner(in: f.root)
        let inspector = RepositoryInspector(runner: traced.runner)
        let before = try await f.sourceFingerprint()
        let first = try await inspector.preflight([f.repository])
        let firstCalls = try Data(contentsOf: traced.trace)
        try FileSystem.write(Data(), to: traced.trace)
        let second = try await inspector.preflight([f.repository])
        let secondCalls = try Data(contentsOf: traced.trace)
        XCTAssertEqual(first, second)
        XCTAssertNotNil(firstCalls.range(of: Data("--objects".utf8)))
        XCTAssertNil(secondCalls.range(of: Data("cat-file".utf8)))
        XCTAssertNil(secondCalls.range(of: Data("--objects".utf8)))
        let after = try await f.sourceFingerprint()
        XCTAssertEqual(before, after)

        let untracked = f.source.appendingPathComponent("未提交 文件.txt")
        try FileSystem.write(Data("external change\n".utf8), to: untracked)
        do {
            _ = try await inspector.preflight([f.repository])
            XCTFail("cached history must not bypass dirty files")
        } catch BridgeError.blocked(let issues) {
            XCTAssertTrue(issues.contains { $0.file == untracked.lastPathComponent })
        }
        try FileManager.default.removeItem(at: untracked)
        let marker = f.source.appendingPathComponent(".git/MERGE_HEAD")
        try FileSystem.write(Data(first[0].selectedOID!.utf8), to: marker)
        do {
            _ = try await inspector.preflight([f.repository])
            XCTFail("cached history must not bypass operation markers")
        } catch BridgeError.blocked(let issues) {
            XCTAssertTrue(issues.contains { $0.reason.contains("MERGE_HEAD") })
        }
        try FileManager.default.removeItem(at: marker)
        _ = try await f.git(f.source).checked(["config", "merge.custom.driver", "/usr/bin/true"])
        do {
            _ = try await inspector.preflight([f.repository])
            XCTFail("cached history must not bypass changed configuration")
        } catch BridgeError.blocked(let issues) {
            XCTAssertTrue(issues.contains { $0.reason.contains("merge driver") })
        }
    }

    func testNewHeadRescansLFSObjectsRemovedFromCurrentTree() async throws {
        let f = try await GitFixture.make()
        _ = try await f.engine.preflight(repositoryIDs: [f.repository.id])
        _ = try await f.commit(at: f.source, file: "old.asset", content: "version https://git-lfs.github.com/spec/v1\noid sha256:\(String(repeating: "a", count: 64))\nsize 123\n")
        _ = try await f.git(f.source).checked(["rm", "--", "old.asset"])
        _ = try await f.git(f.source).checked(["commit", "--no-gpg-sign", "-m", "remove pointer from current tree"])
        let inspection = try await f.engine.inspect(f.repository.id)
        XCTAssertTrue(inspection.capabilities.contains { $0.contains("LFS pointer") })
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.source.appendingPathComponent("old.asset").path))
    }

    func testMappedExportBatchesRealObjectsAndRejectsIncorrectSavedParents() async throws {
        let f = try await GitFixture.make()
        for index in 1...9 { _ = try await f.commit(at: f.source, file: "file.txt", content: "\(index)\n") }
        let target = try await f.target()
        let batch = try await f.publish(target)
        let plan = batch.plans[0]
        let traced = try tracedRunner(in: f.root)
        let path = await f.engine.publishURL(target)
        let git = GitClient(path: path.path, runner: traced.runner, managed: true)
        let epoch = try await f.engine.store.epoch(target.epochID)
        let before = try await f.sourceFingerprint()
        let rewrite = try await HistoryRewriteEngine(store: f.engine.store).export(head: plan.snapshot.selectedOID!, epoch: epoch, git: git)
        let calls = try Data(contentsOf: traced.trace).split(separator: 10)
        XCTAssertEqual(rewrite.created, 0)
        XCTAssertEqual(rewrite.reused, 10)
        XCTAssertEqual(rewrite.head, plan.rewrite.head)
        XCTAssertEqual(try Codec.encode(rewrite.identityPreview), try Codec.encode(plan.rewrite.identityPreview))
        XCTAssertEqual(calls.filter { $0.range(of: Data("cat-file".utf8)) != nil }.count, 2)
        XCTAssertLessThanOrEqual(calls.count, 6)

        let otherTarget = try await f.target(name: "错误映射目标")
        let otherEpoch = try await f.engine.store.epoch(otherTarget.epochID)
        var wrong = try await f.engine.store.mappings(epochID: target.epochID).first { $0.canonicalParents.isEmpty }!
        wrong.epochID = otherEpoch.id
        wrong.publishedParents = [wrong.published]
        try await f.engine.store.saveMappings([wrong])
        do {
            _ = try await HistoryRewriteEngine(store: f.engine.store).export(head: plan.snapshot.selectedOID!, epoch: otherEpoch, git: git)
            XCTFail("batch reuse must verify real parent relationships")
        } catch BridgeError.mapping(let detail) {
            XCTAssertTrue(detail.contains("parent/tree"))
        }
        let after = try await f.sourceFingerprint()
        XCTAssertEqual(before, after)
    }

    func testTaskSnapshotsOnlyReloadAfterWritesAndRemainAvailableAfterReopen() async throws {
        let f = try await GitFixture.make()
        let initial = try await f.engine.store.changedTasks(since: nil)!
        let unchanged = try await f.engine.store.changedTasks(since: initial.revision)
        XCTAssertNil(unchanged)
        let task = BridgeTask(repositoryID: f.repository.id, targetID: nil, kind: "scan", state: .running)
        try await f.engine.store.saveTask(task)
        let changed = try await f.engine.store.changedTasks(since: initial.revision)!
        XCTAssertEqual(changed.tasks, [task])
        let stable = try await f.engine.store.changedTasks(since: changed.revision)
        XCTAssertNil(stable)
        let reopened = try BridgeStore(path: f.engine.store.path)
        let persisted = try await reopened.changedTasks(since: nil)!
        XCTAssertEqual(persisted.tasks, [task])
    }
}
