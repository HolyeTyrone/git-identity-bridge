import XCTest
@testable import GitBridgeCore

final class FinalRegressionTests: XCTestCase, @unchecked Sendable {
    func testBackupIOFailureStopsBeforeApplyingSource() async throws {
        let f = try await GitFixture.make(), target = try await f.target()
        _ = try await f.publish(target)
        let other = try await f.collaborator()
        _ = try await f.commit(at: other, file: "incoming.txt", content: "incoming\n"); try await f.pushCollaborator(other)
        let plan = try await f.engine.analyzeSync(targetID: target.id)
        let before = try await f.sourceFingerprint()
        // A non-directory at checkpoints forces a real backup filesystem failure.
        try FileSystem.write(Data("blocked".utf8), to: f.state.appendingPathComponent("checkpoints"))
        do { _ = try await f.engine.applySync(planID: plan.id); XCTFail("备份失败不能更新源") } catch { }
        let after = try await f.sourceFingerprint(); XCTAssertEqual(after, before)
        let checkpoint = try await f.engine.store.checkpoint(target.id); XCTAssertEqual(checkpoint, plan.checkpoint)
    }
    func testCheckoutIOFailureKeepsRecoveryWithoutAutomaticReset() async throws {
        let f = try await GitFixture.make(), target = try await f.target()
        _ = try await f.publish(target)
        let other = try await f.collaborator()
        _ = try await f.commit(at: other, file: "共同 文件.txt", content: "new remote content\n"); try await f.pushCollaborator(other)
        let plan = try await f.engine.analyzeSync(targetID: target.id)
        let before = try await f.git(f.source).oid("HEAD")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: f.source.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: f.source.path) }
        let result = try await f.engine.applySync(planID: plan.id)
        XCTAssertEqual(result.task.state, .needsRecovery, result.task.detail)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.state.appendingPathComponent(result.recovery.bundle).path))
        let actual = try await f.git(f.source).oid("HEAD"); XCTAssertEqual(actual, before)
        XCTAssertEqual(try String(contentsOf: f.source.appendingPathComponent("共同 文件.txt"), encoding: .utf8), "base\n")
        let checkpoint = try await f.engine.store.checkpoint(target.id); XCTAssertEqual(checkpoint, plan.checkpoint)
        let verified = try await f.engine.verifyInterruptedApply(result.task.id)
        XCTAssertEqual(verified.state, .needsRecovery)
    }
    func testLFSAndAttributesRemovedFromCurrentTreeStillBlockHistory() async throws {
        let f = try await GitFixture.make()
        _ = try await f.commit(at: f.source, file: ".gitattributes", content: "*.asset filter=lfs -text\n")
        _ = try await f.commit(at: f.source, file: "old.asset", content: "version https://git-lfs.github.com/spec/v1\noid sha256:\(String(repeating: "a", count: 64))\nsize 100\n")
        _ = try await f.git(f.source).checked(["rm", "--", ".gitattributes", "old.asset"])
        _ = try await f.git(f.source).checked(["commit", "--no-gpg-sign", "-m", "removed LFS from current tree"])
        let inspection = try await f.engine.inspect(f.repository.id)
        XCTAssertTrue(inspection.capabilities.contains { $0.contains("历史") && $0.contains("filter") })
        XCTAssertTrue(inspection.capabilities.contains { $0.contains("LFS pointer") })
        do { _ = try await f.engine.preflight(repositoryIDs: [f.repository.id]); XCTFail("应阻断完整历史迁移") } catch BridgeError.blocked { }
    }
    func testCheckpointCannotUseOtherTargetsEpochOrMap() async throws {
        let f = try await GitFixture.make(), a = try await f.target()
        let b = try await f.target(remote: f.remoteB, name: "B", author: Identity(name: "B", email: "b@b.test"))
        _ = try await f.publish()
        let originalB = try await f.engine.store.checkpoint(b.id)
        var mixed = try await f.engine.store.checkpoint(a.id)!
        mixed.targetID = b.id
        do { try await f.engine.store.saveCheckpoint(mixed); XCTFail("跨目标基线必须拒绝") } catch BridgeError.mapping { }
        let afterB = try await f.engine.store.checkpoint(b.id); XCTAssertEqual(afterB, originalB)
        var reassigned = a; reassigned.repositoryID = UUID()
        do { _ = try await f.engine.saveTarget(reassigned); XCTFail("target 不可迁移到未知 repo") } catch { }
    }
    func testInterruptedApplyRecoversUsingActualSourceBranchAndObjects() async throws {
        let f = try await GitFixture.make(), target = try await f.target()
        _ = try await f.publish(target)
        let other = try await f.collaborator()
        _ = try await f.commit(at: other, file: "received.txt", content: "received\n"); try await f.pushCollaborator(other)
        let plan = try await f.engine.analyzeSync(targetID: target.id)
        let applied = try await f.engine.applySync(planID: plan.id); XCTAssertEqual(applied.task.state, .succeeded)
        // Emulate a crash after the Git FF but before recording its checkpoint.
        try await f.engine.store.saveCheckpoint(plan.checkpoint)
        var task = applied.task; task.state = .running; try await f.engine.store.saveTask(task)
        let reopened = try BridgeEngine(root: f.state); try await reopened.startup()
        let interrupted = try await reopened.store.task(task.id); XCTAssertEqual(interrupted.state, .needsRecovery)
        let verified = try await reopened.verifyInterruptedApply(task.id); XCTAssertEqual(verified.state, .succeeded, verified.detail)
        let checkpoint = try await reopened.store.checkpoint(target.id)
        XCTAssertEqual(checkpoint?.canonicalAnchor, plan.restoredHead); XCTAssertEqual(checkpoint?.localHeadAtSync, plan.candidateHead)
        let source = try await f.git(f.source).oid("HEAD"); XCTAssertEqual(source, plan.candidateHead)
    }
    func testBackupRejectsAddedFilesAndSymlinkDependencies() async throws {
        let f = try await GitFixture.make(); _ = try await f.target(); _ = try await f.publish()
        let backup = f.root.appendingPathComponent("safe-backup")
        _ = try await f.engine.backup(to: backup)
        let added = backup.appendingPathComponent("unlisted")
        try FileSystem.write(Data("extra".utf8), to: added)
        XCTAssertThrowsError(try BridgeEngine.validateBackup(backup))
        try FileManager.default.removeItem(at: added)
        let link = backup.appendingPathComponent("external")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: f.source)
        XCTAssertThrowsError(try BridgeEngine.validateBackup(backup))
        try FileManager.default.removeItem(at: link)
        XCTAssertNoThrow(try BridgeEngine.validateBackup(backup))
    }
    func testSourceWorkspaceCannotBeUsedAsItsOwnPublishRemote() async throws {
        let f = try await GitFixture.make()
        _ = try await f.target(remote: f.source)
        let before = try await f.sourceFingerprint()
        let batch = try await f.engine.preparePublish(repositoryIDs: [f.repository.id])
        XCTAssertTrue(batch.plans.isEmpty); XCTAssertTrue(batch.failures.first?.reason.contains("bare remote") == true)
        let after = try await f.sourceFingerprint(); XCTAssertEqual(after, before)
    }
    func testCancelledLockWaiterDoesNotReleaseAnotherOperation() async throws {
        let gate = RepositoryGate(); try await gate.acquire("common")
        let waiter = Task { do { try await gate.acquire("common"); await gate.release("common"); return false } catch { return true } }
        try await Task.sleep(for: .milliseconds(40)); waiter.cancel()
        let cancelled = await waiter.value; XCTAssertTrue(cancelled)
        let recorder = EventRecorder()
        let third = Task { try await gate.acquire("common"); recorder.add(ProgressEvent(stage: "entered", message: "held")); await gate.release("common") }
        try await Task.sleep(for: .milliseconds(40)); XCTAssertTrue(recorder.events.isEmpty)
        await gate.release("common"); try await third.value; XCTAssertEqual(recorder.events.count, 1)
    }
    func testNULCommitRejectedAndAuthorizationHeaderFullyRedacted() async throws {
        let f = try await GitFixture.make()
        let tree = try await f.git(f.source).text(["rev-parse", "HEAD^{tree}"])
        var data = Data("tree \(tree)\nauthor A <a@a.test> 1700000000 +0000\ncommitter C <c@c.test> 1700000000 +0000\n\n".utf8); data.append(contentsOf: [65, 0, 66])
        XCTAssertThrowsError(try CommitObject(data: data))
        let gitResult = try await f.git(f.source).run(["hash-object", "-t", "commit", "-w", "--stdin"], input: data)
        XCTAssertNotEqual(gitResult.exitCode, 0)
        let redacted = Redactor.clean("Authorization: Bearer abc-secret\npassword='hello secret world'\nAuthorization: Basic base64-secret")
        XCTAssertFalse(redacted.contains("abc-secret")); XCTAssertFalse(redacted.contains("hello secret world")); XCTAssertFalse(redacted.contains("base64-secret"))
    }
}
