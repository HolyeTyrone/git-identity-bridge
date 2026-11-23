import XCTest
@testable import GitBridgeCore

final class StorageManagementTests: XCTestCase {
    private func applyRemoteCommits(_ count: Int, fixture f: GitFixture, target: PublishTarget) async throws -> [RecoveryRecord] {
        let other = try await f.collaborator()
        var records: [RecoveryRecord] = []
        let prefix = UUID().uuidString
        for index in 0..<count {
            _ = try await f.commit(at: other, file: "remote-\(prefix)-\(index).txt", content: "change \(index)\n")
            try await f.pushCollaborator(other)
            let plan = try await f.engine.analyzeSync(targetID: target.id)
            let result = try await f.engine.applySync(planID: plan.id)
            XCTAssertEqual(result.task.state, .succeeded, result.task.detail)
            records.append(result.recovery)
        }
        return records
    }

    func testCleanupKeepsLatestThreePinsFailureAndIndependentMapsAcrossBackupRestart() async throws {
        let f = try await GitFixture.make(), a = try await f.target(), b = try await f.target(remote: f.remoteB, name: "目标 B")
        _ = try await f.publish()
        let records = try await applyRemoteCommits(4, fixture: f, target: a)
        let defaults = try await f.engine.storagePolicy()
        XCTAssertEqual(defaults.retainedApplicationBackups, 3); XCTAssertFalse(defaults.automaticCleanup)
        try await f.engine.setRecoveryPinned(records[0].id, pinned: true)
        let pinnedOverview = try await f.engine.storageOverview()
        XCTAssertEqual(pinnedOverview.backups.filter(\.canCleanup).count, 0)
        try await f.engine.setRecoveryPinned(records[0].id, pinned: false)

        // Produce a real checkout failure, not a simulated successful Git command.
        let other = try await f.collaborator()
        _ = try await f.commit(at: other, file: "共同 文件.txt", content: "checkout failure\n"); try await f.pushCollaborator(other)
        let failedPlan = try await f.engine.analyzeSync(targetID: a.id)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: f.source.path)
        let failed: ApplyResult
        do { failed = try await f.engine.applySync(planID: failedPlan.id) }
        catch { try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: f.source.path); throw error }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: f.source.path)
        XCTAssertEqual(failed.task.state, .needsRecovery)
        let before = try await f.sourceFingerprint()
        let mapsA = try await f.engine.store.mappings(epochID: a.epochID), mapsB = try await f.engine.store.mappings(epochID: b.epochID)
        let checkpointA = try await f.engine.store.checkpoint(a.id), checkpointB = try await f.engine.store.checkpoint(b.id)
        let plan = try await f.engine.prepareStorageCleanup()
        XCTAssertEqual(plan.items.map(\.recordID), [records[0].id])
        XCTAssertGreaterThan(plan.reclaimableBytes, 0)
        let result = try await f.engine.executeStorageCleanup(plan)
        XCTAssertEqual(result.state, "succeeded", result.detail); XCTAssertGreaterThan(result.freedBytes, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.state.appendingPathComponent(records[0].bundle).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.state.appendingPathComponent("checkpoints/\(records[0].id.uuidString)/recovery.json").path))
        for record in records.dropFirst() { XCTAssertTrue(FileManager.default.fileExists(atPath: f.state.appendingPathComponent(record.bundle).path)) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.state.appendingPathComponent(failed.recovery.bundle).path))
        let after = try await f.sourceFingerprint(); XCTAssertEqual(before, after)
        let afterMapsA = try await f.engine.store.mappings(epochID: a.epochID), afterMapsB = try await f.engine.store.mappings(epochID: b.epochID)
        let afterA = try await f.engine.store.checkpoint(a.id), afterB = try await f.engine.store.checkpoint(b.id)
        XCTAssertEqual(mapsA, afterMapsA); XCTAssertEqual(mapsB, afterMapsB); XCTAssertEqual(checkpointA, afterA); XCTAssertEqual(checkpointB, afterB)
        let recoveryText = try await f.engine.inspectRecovery(records[0].id); XCTAssertTrue(recoveryText.contains("已于")); XCTAssertTrue(recoveryText.contains("不能再用于恢复"))
        let backup = f.root.appendingPathComponent("清理后的完整备份")
        _ = try await f.engine.backup(to: backup)
        let restoredRoot = f.root.appendingPathComponent("恢复的新状态")
        _ = try BridgeEngine.restoreBackup(from: backup, to: restoredRoot)
        let restart = try BridgeEngine(root: restoredRoot); try await restart.startup()
        let restoredRecord = try await restart.store.plan(RecoveryRecord.self, id: records[0].id)
        XCTAssertNotNil(restoredRecord.backupRemovedAt)
        let restoredA = try await restart.store.checkpoint(a.id), restoredB = try await restart.store.checkpoint(b.id)
        XCTAssertEqual(checkpointA, restoredA); XCTAssertEqual(checkpointB, restoredB)
        try await restart.shutdown()
    }

    func testAutomaticRetentionAfterApplyHonorsPinnedBackupsAndSurvivesRestart() async throws {
        let f = try await GitFixture.make(), target = try await f.target(); _ = try await f.publish(target)
        try await f.engine.saveStoragePolicy(retainedApplicationBackups: 3, automaticCleanup: true)
        let first = try await applyRemoteCommits(1, fixture: f, target: target)[0]
        try await f.engine.setRecoveryPinned(first.id, pinned: true)
        _ = try await applyRemoteCommits(4, fixture: f, target: target)
        let overview = try await f.engine.storageOverview()
        XCTAssertEqual(overview.backups.filter(\.bundlePresent).count, 4)
        XCTAssertTrue(overview.backups.first { $0.id == first.id }!.pinned)
        XCTAssertEqual(overview.backups.filter { !$0.bundlePresent }.count, 1)
        let checkpoint = try await f.engine.store.checkpoint(target.id)
        try await f.engine.shutdown()
        let restart = try BridgeEngine(root: f.state); try await restart.startup()
        let policy = try await restart.storagePolicy(); XCTAssertTrue(policy.automaticCleanup); XCTAssertTrue(policy.pinnedRecoveries.contains(first.id))
        let after = try await restart.store.checkpoint(target.id); XCTAssertEqual(after, checkpoint)
        let roundTrip = try await restart.preparePublish(repositoryIDs: [f.repository.id], targetIDs: [target.id])
        XCTAssertTrue(roundTrip.failures.isEmpty); XCTAssertEqual(roundTrip.plans.first?.rewrite.created, 0)
        try await restart.shutdown()
    }

    func testCompletedStagingRequiresCleanUnchangedCandidateAndRevalidatesFilesBeforeDeletion() async throws {
        let f = try await GitFixture.make(), target = try await f.target(); _ = try await f.publish(target)
        let other = try await f.collaborator()
        _ = try await f.commit(at: f.source, file: "local.txt", content: "local\n")
        _ = try await f.commit(at: other, file: "remote.txt", content: "remote\n"); try await f.pushCollaborator(other)
        let merge = try await f.engine.analyzeSync(targetID: target.id); XCTAssertEqual(merge.outcome, .mergeReady)
        let applied = try await f.engine.applySync(planID: merge.id); XCTAssertEqual(applied.task.state, .succeeded)
        let stage = f.state.appendingPathComponent("staging/\(merge.id.uuidString)/merge")
        let original = try Data(contentsOf: stage.appendingPathComponent("local.txt"))
        let clean = try await f.engine.prepareStorageCleanup(includeBackups: false); XCTAssertEqual(clean.items.count, 1)
        try FileSystem.write(Data("user edits in isolated copy\n".utf8), to: stage.appendingPathComponent("local.txt"))
        let dirty = try await f.engine.safeCleanupCandidates(); XCTAssertTrue(dirty.isEmpty)
        do { _ = try await f.engine.executeStorageCleanup(clean); XCTFail("changed staging must invalidate deletion") } catch { XCTAssertTrue(error.localizedDescription.contains("变化")) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: stage.path))
        try FileSystem.write(original, to: stage.appendingPathComponent("local.txt"))
        let before = try await f.sourceFingerprint()
        let ready = try await f.engine.prepareStorageCleanup(includeBackups: false)
        let result = try await f.engine.executeStorageCleanup(ready); XCTAssertEqual(result.state, "succeeded", result.detail)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
        let after = try await f.sourceFingerprint(); XCTAssertEqual(before, after)
        let roundTrip = try await f.engine.preparePublish(repositoryIDs: [f.repository.id], targetIDs: [target.id])
        XCTAssertTrue(roundTrip.failures.isEmpty)
    }

    func testPinOrSymlinkChangesInvalidateCleanupAndNeverRemoveExternalFiles() async throws {
        let f = try await GitFixture.make(), target = try await f.target(); _ = try await f.publish(target)
        let records = try await applyRemoteCommits(4, fixture: f, target: target)
        let plan = try await f.engine.prepareStorageCleanup()
        try await f.engine.setRecoveryPinned(records[0].id, pinned: true)
        do { _ = try await f.engine.executeStorageCleanup(plan); XCTFail("pinning invalidates old deletion") } catch { XCTAssertTrue(error.localizedDescription.contains("固定状态")) }
        try await f.engine.setRecoveryPinned(records[0].id, pinned: false)
        try await f.engine.setRecoveryPinned(records[1].id, pinned: true)
        try await f.engine.setRecoveryPinned(records[2].id, pinned: true)
        let newPlan = try await f.engine.prepareStorageCleanup()
        let bundle = f.state.appendingPathComponent(records[0].bundle), saved = f.root.appendingPathComponent("saved.bundle")
        try FileManager.default.moveItem(at: bundle, to: saved)
        let outside = f.root.appendingPathComponent("不得删除.txt"); try FileSystem.write(Data("keep\n".utf8), to: outside)
        try FileManager.default.createSymbolicLink(at: bundle, withDestinationURL: outside)
        do { _ = try await f.engine.executeStorageCleanup(newPlan); XCTFail("symlink must stop cleanup") } catch { XCTAssertTrue(error.localizedDescription.contains("符号链接")) }
        XCTAssertEqual(try Data(contentsOf: outside), Data("keep\n".utf8))
        try FileManager.default.removeItem(at: bundle); try FileManager.default.moveItem(at: saved, to: bundle)
        var injected = newPlan; injected.items[0].relativePaths = ["../不得删除.txt"]
        do { _ = try await f.engine.executeStorageCleanup(injected); XCTFail("modified plan must be rejected") } catch { XCTAssertTrue(error.localizedDescription.contains("保存记录")) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
        let reviewed = try await f.engine.prepareStorageCleanup()
        let result = try await f.engine.executeStorageCleanup(reviewed); XCTAssertEqual(result.state, "succeeded", result.detail)
        let policy = try await f.engine.storagePolicy(); XCTAssertEqual(policy.pinnedRecoveries.count, 2)
    }

    func testInterruptedBackupCleanupReconcilesActualFilesWithoutResurrectingDeletedBundle() async throws {
        let f = try await GitFixture.make(), target = try await f.target(); _ = try await f.publish(target)
        let records = try await applyRemoteCommits(4, fixture: f, target: target)
        let plan = try await f.engine.prepareStorageCleanup(), item = try XCTUnwrap(plan.items.first)
        var interrupted = records[0]; interrupted.backupCleanupStartedAt = Date()
        try await f.engine.saveRecoveryStorageState(interrupted)
        try FileManager.default.removeItem(at: f.state.appendingPathComponent(interrupted.bundle))
        let receipt = StorageCleanupReceipt(id: UUID(), planID: plan.id, created: Date(), state: "running", items: [item], completedItems: [], freedBytes: 0, detail: "simulated interruption after unlink")
        try await f.engine.store.savePlan(receipt, id: receipt.id, kind: "storage-cleanup-receipt")
        let before = try await f.sourceFingerprint()
        try await f.engine.shutdown()
        let restart = try BridgeEngine(root: f.state); try await restart.startup()
        let status = try await restart.store.plan(StorageCleanupReceipt.self, id: receipt.id); XCTAssertEqual(status.state, "interrupted")
        let overview = try await restart.storageOverview()
        let pending = try XCTUnwrap(overview.backups.first { $0.id == interrupted.id }); XCTAssertTrue(pending.cleanupInterrupted)
        XCTAssertFalse(pending.bundlePresent); XCTAssertTrue(pending.canCleanup)
        let remaining = try await restart.prepareStorageCleanup()
        let finished = try await restart.executeStorageCleanup(remaining); XCTAssertEqual(finished.state, "succeeded", finished.detail)
        let tombstone = try await restart.store.plan(RecoveryRecord.self, id: interrupted.id); XCTAssertNotNil(tombstone.backupRemovedAt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.state.appendingPathComponent(interrupted.indexBackup).path))
        let after = try await f.sourceFingerprint(); XCTAssertEqual(before, after)
        try await restart.shutdown()
    }

    func testCompactionProtectsOldEpochsUnreachableObjectsAndBidirectionalBackupRecovery() async throws {
        let f = try await GitFixture.make(), a = try await f.target(), b = try await f.target(remote: f.remoteB, name: "B")
        let first = try await f.publish()
        let oldRemote = try XCTUnwrap(first.plans.first { $0.target.id == a.id }?.rewrite.head)
        let other = try await f.collaborator()
        _ = try await f.commit(at: other, file: "from-remote.txt", content: "remote\n"); try await f.pushCollaborator(other)
        let sync = try await f.engine.analyzeSync(targetID: a.id); _ = try await f.engine.applySync(planID: sync.id)
        var changed = a; changed.rules.author = .unify(Identity(name: "New export", email: "new@remote.test"))
        changed = try await f.engine.saveTarget(changed)
        let migration = try await f.engine.preparePublish(repositoryIDs: [f.repository.id], targetIDs: [a.id])
        let pushed = try await f.engine.executePublish(migration, approvedMigrations: [a.id]); XCTAssertEqual(pushed.first?.state, .succeeded)
        let migrationTask = try XCTUnwrap(pushed.first)
        let migrationBackup = f.state.appendingPathComponent("checkpoints/\(migrationTask.id.uuidString)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: migrationBackup.appendingPathComponent("before-remote.bundle").path))
        let overview = try await f.engine.storageOverview()
        let applications = try await f.engine.store.plans(RecoveryRecord.self, kind: "recovery")
        let applicationBytes = try applications.reduce(Int64(0)) { try $0 + ManagedStorageFiles.size(f.state.appendingPathComponent("checkpoints/\($1.id.uuidString)")) }
        XCTAssertEqual(overview.repositories.first?.recoveryBytes, applicationBytes + (try ManagedStorageFiles.size(migrationBackup)))
        let cache = f.state.appendingPathComponent("repositories/\(f.repository.id.uuidString)/source.git")
        let unrelatedBlob = try await f.git(cache).checked(["hash-object", "-w", "--stdin"], input: Data("unreachable binary\0\u{ff}\n".utf8)).text
        let oldPublish = f.state.appendingPathComponent("repositories/\(f.repository.id.uuidString)/targets/\(a.id.uuidString)/\(a.epochID.uuidString)/publish.git")
        let oldRefs = try await f.git(oldPublish).text(["for-each-ref", "--format=%(refname)"])
        for ref in oldRefs.split(separator: "\n") { _ = try await f.git(oldPublish).checked(["update-ref", "-d", String(ref)]) }
        let before = try await f.sourceFingerprint()
        let checkpointA = try await f.engine.store.checkpoint(a.id), checkpointB = try await f.engine.store.checkpoint(b.id)
        let compact = try await f.engine.prepareStorageCompaction(); XCTAssertGreaterThan(compact.protectedCommits, 0)
        let result = try await f.engine.executeStorageCompaction(compact); XCTAssertEqual(result.state, "succeeded", result.detail)
        let preserved = try await f.git(oldPublish).oid(oldRemote); XCTAssertEqual(preserved, oldRemote)
        let blob = try await f.git(cache).checked(["cat-file", "-p", unrelatedBlob]).stdout; XCTAssertEqual(blob, Data("unreachable binary\0\u{ff}\n".utf8))
        let oldProtection = try await f.git(oldPublish).oid("refs/bridge/storage-protection/\(oldRemote)"); XCTAssertEqual(oldProtection, oldRemote)
        let after = try await f.sourceFingerprint(); XCTAssertEqual(before, after)
        let afterA = try await f.engine.store.checkpoint(a.id), afterB = try await f.engine.store.checkpoint(b.id)
        XCTAssertEqual(checkpointA, afterA); XCTAssertEqual(checkpointB, afterB)
        let backup = f.root.appendingPathComponent("压缩后的备份"); let manifest = try await f.engine.backup(to: backup)
        XCTAssertEqual(manifest.format, 2)
        XCTAssertTrue(manifest.directories?.contains("repositories/\(f.repository.id.uuidString)/targets/\(a.id.uuidString)/\(a.epochID.uuidString)/publish.git/refs") == true)
        let legacyBackup = f.root.appendingPathComponent("格式一完整备份")
        try FileManager.default.copyItem(at: backup, to: legacyBackup)
        var legacy = manifest; legacy.format = 1; legacy.directories = nil
        try FileSystem.json(legacy, to: legacyBackup.appendingPathComponent("manifest.json"))
        for (index, directory) in [backup, legacyBackup].enumerated() {
            let restored = f.root.appendingPathComponent("压缩后恢复-\(index)"); _ = try BridgeEngine.restoreBackup(from: directory, to: restored)
            let restart = try BridgeEngine(root: restored); try await restart.startup()
            let roundTrip = try await restart.preparePublish(repositoryIDs: [f.repository.id], targetIDs: [a.id]); XCTAssertTrue(roundTrip.failures.isEmpty, roundTrip.failures.map(\.reason).joined(separator: "\n"))
            XCTAssertEqual(roundTrip.plans.first?.rewrite.created, 0)
            try await restart.shutdown()
        }
        let emptyRefs = backup.appendingPathComponent("repositories/\(f.repository.id.uuidString)/targets/\(a.id.uuidString)/\(a.epochID.uuidString)/publish.git/refs")
        try FileManager.default.removeItem(at: emptyRefs)
        do { _ = try BridgeEngine.validateBackup(backup); XCTFail("format two detects lost empty Git directories") } catch { XCTAssertTrue(error.localizedDescription.contains("目录清单")) }
    }

    func testCompactionMissingMappedObjectStopsBeforeWritingAnyProtectionRefs() async throws {
        let f = try await GitFixture.make(), target = try await f.target(); _ = try await f.publish(target)
        let publish = f.state.appendingPathComponent("repositories/\(f.repository.id.uuidString)/targets/\(target.id.uuidString)/\(target.epochID.uuidString)/publish.git")
        // Lose a complete epoch store while keeping its immutable mappings.
        let saved = f.root.appendingPathComponent("saved-epoch.git"); try FileManager.default.moveItem(at: publish, to: saved)
        let source = f.state.appendingPathComponent("repositories/\(f.repository.id.uuidString)/source.git")
        let refs = try await f.git(source).checked(["for-each-ref"]).stdout
        do { _ = try await f.engine.prepareStorageCompaction(); XCTFail("missing epoch must stop compression") } catch { XCTAssertTrue(error.localizedDescription.contains("完整备份")) }
        let after = try await f.git(source).checked(["for-each-ref"]).stdout; XCTAssertEqual(refs, after)
        try FileManager.default.moveItem(at: saved, to: publish)
    }

    func testMigrationRefreshCommandUsesExactQuotedDestinationAndFailedFetchCannotResetClone() async throws {
        let f = try await GitFixture.make(), target = try await f.target(); _ = try await f.publish(target)
        let clone = try await f.collaborator()
        _ = try await f.commit(at: clone, file: "unpublished.txt", content: "local discarded by explicit refresh\n")
        var changed = target; changed.rules.committer = .unify(Identity(name: "New committer", email: "new@remote.test"))
        _ = try await f.engine.saveTarget(changed)
        let migration = try await f.engine.preparePublish(repositoryIDs: [f.repository.id], targetIDs: [target.id])
        let plan = try XCTUnwrap(migration.plans.first), guidance = try XCTUnwrap(plan.remoteRefreshGuidance)
        XCTAssertTrue(guidance.command.contains("&&")); XCTAssertTrue(guidance.explanation.contains("未跟踪"))
        let before = try await f.git(clone).oid("HEAD")
        var invalid = plan.target; invalid.url = f.root.appendingPathComponent("absent ' ; touch should-not-run.git").path
        let failed = try await GitRunner(executable: "/bin/sh").run(["-c", RemoteRefreshGuidance(target: invalid).command], cwd: clone.path)
        XCTAssertNotEqual(failed.exitCode, 0)
        let unchanged = try await f.git(clone).oid("HEAD"); XCTAssertEqual(before, unchanged)
        let tasks = try await f.engine.executePublish(migration, approvedMigrations: [target.id]); XCTAssertEqual(tasks.first?.state, .succeeded)
        let withQuote = f.root.appendingPathComponent("published ' ; $ repo.git")
        try FileManager.default.moveItem(at: f.remoteA, to: withQuote)
        var quoted = plan.target; quoted.url = withQuote.path
        let refreshed = try await GitRunner(executable: "/bin/sh").run(["-c", RemoteRefreshGuidance(target: quoted).command], cwd: clone.path)
        XCTAssertEqual(refreshed.exitCode, 0, String(decoding: refreshed.stderr, as: UTF8.self))
        let current = try await f.git(clone).oid("HEAD"); XCTAssertEqual(current, plan.rewrite.head)
        XCTAssertFalse(FileManager.default.fileExists(atPath: clone.appendingPathComponent("unpublished.txt").path))
        let status = try await f.git(clone).checked(["status", "--porcelain=v2", "-z"]).stdout; XCTAssertTrue(status.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: clone.appendingPathComponent("should-not-run.git").path))
    }
}
