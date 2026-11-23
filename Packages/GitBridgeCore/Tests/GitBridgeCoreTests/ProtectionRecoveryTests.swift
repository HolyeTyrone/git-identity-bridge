import XCTest
@testable import GitBridgeCore

final class ProtectionRecoveryTests: XCTestCase, @unchecked Sendable {
    func testDirtySelectedWorkspaceBlocksEntireBatchIncludingUntargetedRepo() async throws {
        let f = try await GitFixture.make(), other = try await GitFixture.make()
        _ = try await f.target()
        let second = try await f.engine.addRepository(path: other.source.path)
        try FileSystem.write(Data("untracked\n".utf8), to: other.source.appendingPathComponent("未跟踪\n换行文件.txt"))
        let before = try await f.sourceFingerprint()
        do { _ = try await f.engine.preparePublish(repositoryIDs: [f.repository.id, second.id]); XCTFail("应整批阻断") }
        catch BridgeError.blocked(let issues) { XCTAssertTrue(issues.contains { $0.file == "未跟踪\n换行文件.txt" }) }
        let remote = try await f.git(f.remoteA).oid("refs/heads/main"); XCTAssertNil(remote)
        let after = try await f.sourceFingerprint(); XCTAssertEqual(after, before)
    }
    func testStagedUnstagedRenameAndOperationMarkers() async throws {
        let f = try await GitFixture.make()
        let renamed = "改名\n名字.txt"
        _ = try await f.git(f.source).checked(["mv", "--", "共同 文件.txt", renamed])
        try FileSystem.write(Data("unstaged\n".utf8), to: f.source.appendingPathComponent(renamed))
        try FileSystem.write(Data("marker".utf8), to: f.source.appendingPathComponent(".git/CHERRY_PICK_HEAD"))
        let inspection = try await f.engine.inspect(f.repository.id)
        XCTAssertTrue(inspection.issues.contains { $0.reason.contains("staged") && $0.file == renamed })
        XCTAssertTrue(inspection.issues.contains { $0.reason.contains("unstaged") && $0.file == renamed })
        XCTAssertTrue(inspection.issues.contains { $0.reason.contains("CHERRY_PICK_HEAD") })
    }
    func testRemoteMovesAfterPublishPlanDoesNotOverwrite() async throws {
        let f = try await GitFixture.make(), target = try await f.target()
        _ = try await f.publish(target)
        _ = try await f.commit(at: f.source, file: "local.txt", content: "local\n")
        let plan = try await f.engine.preparePublish(repositoryIDs: [f.repository.id])
        let other = try await f.collaborator()
        let newHead = try await f.commit(at: other, file: "race.txt", content: "concurrent\n")
        try await f.pushCollaborator(other)
        let result = try await f.engine.executePublish(plan); XCTAssertEqual(result.first?.state, .failed)
        let remote = try await f.git(f.remoteA).oid("refs/heads/main"); XCTAssertEqual(remote, newHead)
    }
    func testDirtyOrAdvancedSourceInvalidatesApply() async throws {
        let f = try await GitFixture.make(), target = try await f.target()
        _ = try await f.publish(target)
        let other = try await f.collaborator()
        _ = try await f.commit(at: other, file: "remote.txt", content: "remote\n"); try await f.pushCollaborator(other)
        let plan = try await f.engine.analyzeSync(targetID: target.id)
        let local = try await f.commit(at: f.source, file: "outside-change.txt", content: "IDE changes\n")
        do { _ = try await f.engine.applySync(planID: plan.id); XCTFail("计划应过期") } catch {}
        let actual = try await f.git(f.source).oid("HEAD"); XCTAssertEqual(actual, local)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.source.appendingPathComponent("remote.txt").path))
        let refreshed = try await f.engine.analyzeSync(targetID: target.id)
        try FileSystem.write(Data("uncommitted\n".utf8), to: f.source.appendingPathComponent("IDE 未提交.txt"))
        do { _ = try await f.engine.applySync(planID: refreshed.id); XCTFail("dirty 应拦截") } catch BridgeError.blocked { }
    }
    func testLocalAndRemoteRewriteDetectedWithRealObjects() async throws {
        let f = try await GitFixture.make(), target = try await f.target()
        let original = try await f.git(f.source).oid("HEAD")!
        _ = try await f.git(f.source).checked(["commit", "--allow-empty", "--no-gpg-sign", "-m", "second metadata"])
        let oldLocal = try await f.git(f.source).oid("HEAD")!
        _ = try await f.publish(target)
        _ = try await f.git(f.source).checked(["update-ref", "refs/heads/main", original, oldLocal])
        do { _ = try await f.engine.analyzeSync(targetID: target.id); XCTFail("local rewrite 应阻断") } catch { XCTAssertTrue(error.localizedDescription.contains("reset/rebase")) }
        _ = try await f.git(f.source).checked(["update-ref", "refs/heads/main", oldLocal, original])
        let remoteHead = try await f.git(f.remoteA).oid("refs/heads/main")!
        let remoteObject = try await GitObjects.commit(remoteHead, in: f.git(f.remoteA))
        let newBytes = remoteObject.raw.replacingBytes(Data("parent \(remoteObject.parents[0])\n".utf8), with: Data())
        let unrelated = try await GitObjects.writeCommit(newBytes, in: f.git(f.remoteA))
        _ = try await f.git(f.remoteA).checked(["update-ref", "refs/heads/main", unrelated, remoteHead])
        do { _ = try await f.engine.analyzeSync(targetID: target.id); XCTFail("remote rewrite 应阻断") } catch { XCTAssertTrue(error.localizedDescription.contains("force push")) }
    }

    func testNewExportEpochAfterAppliedSourceReplacementUsesCanonicalBaselineAndKeepsRecovery() async throws {
        let f = try await GitFixture.make(), target = try await f.target()
        _ = try await f.publish(target)
        let replacement = f.root.appendingPathComponent("旧历史的新克隆")
        _ = try await f.git(f.root).checked(["clone", "--no-local", "--no-hardlinks", "--", f.source.path, replacement.path])
        let other = try await f.collaborator()
        _ = try await f.commit(at: other, file: "远端新增.txt", content: "remote\n", message: "remote\n\nCo-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>")
        try await f.pushCollaborator(other)
        let sync = try await f.engine.analyzeSync(targetID: target.id)
        let applied = try await f.engine.applySync(planID: sync.id)
        XCTAssertEqual(applied.task.state, .succeeded)
        let savedCheckpoint = try await f.engine.store.checkpoint(target.id)
        let checkpoint = try XCTUnwrap(savedCheckpoint)
        let maps = try await f.engine.store.mappings(epochID: checkpoint.epochID)
        let remoteHead = try await f.git(f.remoteA).oid("refs/heads/main")
        try FileManager.default.moveItem(at: f.source, to: f.root.appendingPathComponent("应用后的原克隆"))
        try FileManager.default.moveItem(at: replacement, to: f.source)
        _ = try await f.commit(at: f.source, file: "本机新增.txt", content: "local on older history\n")
        let sourceHasBaseline = try await f.git(f.source).oid(checkpoint.localHeadAtSync)
        XCTAssertNil(sourceHasBaseline)
        let cache = f.git(await f.engine.sourceURL(f.repository.id))
        let cachedBaseline = try await cache.oid(checkpoint.localHeadAtSync)
        XCTAssertEqual(cachedBaseline, checkpoint.localHeadAtSync)
        var proposed = target; proposed.rules.coAuthors = .remove; proposed.rules.importCoAuthors = .remove
        let current = try await f.engine.saveTarget(proposed)
        let fingerprint = try await f.sourceFingerprint()
        let batch = try await f.engine.preparePublish(repositoryIDs: [f.repository.id], targetIDs: [current.id])
        XCTAssertTrue(batch.plans.isEmpty)
        let failure = try XCTUnwrap(batch.failures.first)
        XCTAssertTrue(failure.reason.contains("源分支"), failure.reason)
        XCTAssertTrue(failure.reason.contains("任务与恢复"), failure.reason)
        XCTAssertFalse(failure.reason.contains("Git 退出 128"), failure.reason)
        let afterFingerprint = try await f.sourceFingerprint()
        let afterCheckpoint = try await f.engine.store.checkpoint(target.id)
        let afterMaps = try await f.engine.store.mappings(epochID: checkpoint.epochID)
        let newMaps = try await f.engine.store.mappings(epochID: current.epochID)
        let afterRemote = try await f.git(f.remoteA).oid("refs/heads/main")
        XCTAssertEqual(afterFingerprint, fingerprint)
        XCTAssertEqual(afterCheckpoint, checkpoint)
        XCTAssertEqual(afterMaps, maps)
        XCTAssertTrue(newMaps.isEmpty)
        XCTAssertEqual(afterRemote, remoteHead)
        // Local discontinuity must be diagnosed before accessing the target.
        try FileManager.default.moveItem(at: f.remoteA, to: f.root.appendingPathComponent("临时不可用的目标.git"))
        let unavailable = try await f.engine.preparePublish(repositoryIDs: [f.repository.id], targetIDs: [current.id])
        XCTAssertTrue(unavailable.plans.isEmpty)
        XCTAssertEqual(unavailable.failures.first?.reason, failure.reason)
        // Losing the canonical cache is a separate backup-recovery condition.
        try FileManager.default.removeItem(at: await f.engine.sourceURL(f.repository.id))
        let missingCache = try await f.engine.preparePublish(repositoryIDs: [f.repository.id], targetIDs: [current.id])
        XCTAssertTrue(missingCache.plans.isEmpty)
        let cacheFailure = try XCTUnwrap(missingCache.failures.first)
        XCTAssertTrue(cacheFailure.reason.contains("本机提交对象不可用"), cacheFailure.reason)
        XCTAssertTrue(cacheFailure.reason.contains("完整同步备份"), cacheFailure.reason)
        XCTAssertFalse(cacheFailure.reason.contains("Git 退出 128"), cacheFailure.reason)
        let preservedCheckpoint = try await f.engine.store.checkpoint(target.id)
        XCTAssertEqual(preservedCheckpoint, checkpoint)
    }

    func testNewExportEpochRemoteRewriteUsesConfirmedRemoteObjectsInsteadOfGit128() async throws {
        let f = try await GitFixture.make()
        _ = try await f.commit(at: f.source, file: "second.txt", content: "second\n")
        let target = try await f.target(); _ = try await f.publish(target)
        let savedCheckpoint = try await f.engine.store.checkpoint(target.id)
        let checkpoint = try XCTUnwrap(savedCheckpoint)
        let previous = try await GitObjects.commit(checkpoint.remoteHead, in: f.git(f.remoteA))
        let rewritten = previous.raw.replacingBytes(Data("parent \(previous.parents[0])\n".utf8), with: Data())
        let unrelated = try await GitObjects.writeCommit(rewritten, in: f.git(f.remoteA))
        _ = try await f.git(f.remoteA).checked(["update-ref", "refs/heads/main", unrelated, checkpoint.remoteHead])
        var proposed = target; proposed.rules.coAuthors = .remove
        let current = try await f.engine.saveTarget(proposed)
        let fingerprint = try await f.sourceFingerprint()
        let batch = try await f.engine.preparePublish(repositoryIDs: [f.repository.id], targetIDs: [current.id])
        XCTAssertTrue(batch.plans.isEmpty)
        let failure = try XCTUnwrap(batch.failures.first)
        XCTAssertTrue(failure.reason.contains("rewrite"), failure.reason)
        XCTAssertFalse(failure.reason.contains("Git 退出 128"), failure.reason)
        let afterFingerprint = try await f.sourceFingerprint()
        let afterCheckpoint = try await f.engine.store.checkpoint(target.id)
        let afterRemote = try await f.git(f.remoteA).oid("refs/heads/main")
        XCTAssertEqual(afterFingerprint, fingerprint)
        XCTAssertEqual(afterCheckpoint, checkpoint)
        XCTAssertEqual(afterRemote, unrelated)
    }
    func testInterruptedPushRecoveredFromPersistentPlanWithoutGuessing() async throws {
        let f = try await GitFixture.make(), target = try await f.target()
        let batch = try await f.engine.preparePublish(repositoryIDs: [f.repository.id]), plan = batch.plans[0]
        let publish = f.state.appendingPathComponent("repositories/\(f.repository.id.uuidString)/targets/\(target.id.uuidString)/\(target.epochID.uuidString)/publish.git")
        _ = try await f.git(publish).checked(["push", "--", target.url, "\(plan.rewrite.head):\(target.targetRef)"])
        var task = try await f.engine.store.task(plan.id); task.state = .running; try await f.engine.store.saveTask(task)
        let before = try await f.engine.store.checkpoint(target.id); XCTAssertNil(before)
        let restart = try BridgeEngine(root: f.state); try await restart.startup()
        let interrupted = try await restart.store.task(plan.id); XCTAssertEqual(interrupted.state, .unknown)
        let recovered = try await restart.verifyUnknownPush(taskID: plan.id); XCTAssertEqual(recovered.state, .succeeded)
        let checkpoint = try await restart.store.checkpoint(target.id); XCTAssertEqual(checkpoint?.remoteHead, plan.rewrite.head)
    }
    func testCancelAfterServerAcceptedRefStillVerifiesSuccess() async throws {
        let f = try await GitFixture.make(), target = try await f.target()
        let hook = f.remoteA.appendingPathComponent("hooks/post-receive")
        try FileSystem.write(Data("#!/bin/sh\necho 'fixture-server-accepted-ref'\nsleep 15\n".utf8), to: hook)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hook.path)
        let batch = try await f.engine.preparePublish(repositoryIDs: [f.repository.id])
        let recorder = EventRecorder()
        let task = Task { try await f.engine.executePublish(batch, progress: { recorder.add($0) }) }
        for _ in 0..<100 {
            if recorder.events.contains(where: { $0.message.contains("fixture-server-accepted-ref") }) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(recorder.events.contains { $0.message.contains("fixture-server-accepted-ref") })
        task.cancel()
        let result = try await task.value
        XCTAssertEqual(result.first?.state, .succeeded, result.first?.detail ?? "")
        let checkpoint = try await f.engine.store.checkpoint(target.id); XCTAssertEqual(checkpoint?.remoteHead, batch.plans[0].rewrite.head)
    }
    func testBackupRestoreIncludesObjectsMapsAndIndependentCheckpoints() async throws {
        let f = try await GitFixture.make(), target = try await f.target()
        _ = try await f.publish(target)
        let backup = f.root.appendingPathComponent("完整备份")
        let manifest = try await f.engine.backup(to: backup)
        XCTAssertEqual(manifest.repositories, 1); XCTAssertEqual(manifest.targets, 1)
        let restoredState = f.root.appendingPathComponent("恢复状态")
        _ = try BridgeEngine.restoreBackup(from: backup, to: restoredState)
        let restored = try BridgeEngine(root: restoredState); try await restored.startup()
        let other = try await f.collaborator()
        _ = try await f.commit(at: other, file: "restore-check.txt", content: "restored maps\n"); try await f.pushCollaborator(other)
        let sync = try await restored.analyzeSync(targetID: target.id); XCTAssertEqual(sync.outcome, .fastForward)
        let apply = try await restored.applySync(planID: sync.id); XCTAssertEqual(apply.task.state, .succeeded, apply.task.detail)
        let tamper = backup.appendingPathComponent("state.sqlite"); try Data("bad".utf8).write(to: tamper)
        XCTAssertThrowsError(try BridgeEngine.validateBackup(backup))
    }
    func testDuplicateDestinationDetectedBeforeAnyPush() async throws {
        let f = try await GitFixture.make(); _ = try await f.target(); _ = try await f.target(name: "重复目标")
        do { _ = try await f.engine.preparePublish(repositoryIDs: [f.repository.id]); XCTFail("重复 destination 应阻断") } catch { XCTAssertTrue(error.localizedDescription.contains("同一")) }
        let head = try await f.git(f.remoteA).oid("refs/heads/main"); XCTAssertNil(head)
    }
    func testWorktreeAndCommonDirectoryDetection() async throws {
        let f = try await GitFixture.make()
        let linked = f.root.appendingPathComponent("worktree 中文")
        _ = try await f.git(f.source).checked(["worktree", "add", "-b", "linked", linked.path])
        let repo = try await f.engine.addRepository(path: linked.path)
        XCTAssertEqual(repo.commonDirectory, f.repository.commonDirectory)
        XCTAssertNotEqual(repo.gitDirectory, f.repository.gitDirectory)
        let inspection = try await f.engine.inspect(repo.id); XCTAssertTrue(inspection.issues.isEmpty)
        let path = try await f.git(linked).text(["rev-parse", "--path-format=absolute", "--git-path", "index.lock"])
        try FileSystem.write(Data(), to: URL(fileURLWithPath: path))
        let locked = try await f.engine.inspect(repo.id); XCTAssertTrue(locked.issues.contains { $0.reason.contains("index.lock") })
    }
}

extension Data {
    func replacingBytes(_ needle: Data, with replacement: Data) -> Data {
        var data = self; if let range = data.range(of: needle) { data.replaceSubrange(range, with: replacement) }; return data
    }
}
