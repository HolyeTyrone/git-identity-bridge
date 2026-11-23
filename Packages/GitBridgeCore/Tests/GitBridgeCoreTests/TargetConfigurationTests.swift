import XCTest
@testable import GitBridgeCore

final class TargetConfigurationTests: XCTestCase, @unchecked Sendable {
    func testSelectedBranchHistoryIncludesOtherBranchesAndCountsSharedCommitsOnce() async throws {
        let f = try await GitFixture.make()
        let git = f.git(f.source)
        let base = try await git.oid("HEAD")!
        _ = try await git.checked(["switch", "-c", "feature/中文"])
        let other = Identity(name: "Other Author", email: "other@example.test")
        let featureHead = try await f.commit(at: f.source, file: "feature.txt", content: "feature\n", author: other)
        _ = try await git.checked(["switch", "main"])
        _ = try await git.checked(["switch", "-c", "release", base])
        let releaseAuthor = Identity(name: "Release Author", email: "release@example.test")
        _ = try await f.commit(at: f.source, file: "release.txt", content: "release\n", author: releaseAuthor)
        _ = try await git.checked(["switch", "main"])
        let before = try await f.sourceFingerprint()
        let scan = try await f.engine.scanBranchHistory(repositoryID: f.repository.id, refs: ["refs/heads/main", "refs/heads/feature/中文", "refs/heads/release", "refs/heads/main"])
        XCTAssertEqual(scan.commitCount, 3)
        XCTAssertEqual(scan.refs.count, 3)
        XCTAssertEqual(scan.heads["refs/heads/feature/中文"], featureHead)
        let authors = scan.history.filter { $0.role == "Author" }
        XCTAssertEqual(Set(authors.map(\.identity)), Set([f.localAuthor, other, releaseAuthor]))
        XCTAssertEqual(authors.reduce(0) { $0 + $1.count }, 3)
        XCTAssertEqual(scan.history.first { $0.role == "Committer" }?.count, 3)
        let mainOnly = try await f.engine.scanBranchHistory(repositoryID: f.repository.id, refs: ["refs/heads/main"])
        XCTAssertEqual(mainOnly.commitCount, 1)
        XCTAssertEqual(mainOnly.history.filter { $0.role == "Author" }.map(\.identity), [f.localAuthor])
        let after = try await f.sourceFingerprint(); XCTAssertEqual(after, before)
    }

    func testGroupBranchesPublishIncrementallyPullAndKeepIndependentCheckpointsAfterRestart() async throws {
        let f = try await GitFixture.make()
        let git = f.git(f.source)
        _ = try await git.checked(["switch", "-c", "feature/tablet"])
        _ = try await f.commit(at: f.source, file: "tablet.txt", content: "tablet\n")
        _ = try await git.checked(["branch", "excluded"])
        _ = try await git.checked(["switch", "main"])
        let groupID = UUID()
        let rules = IdentityRules(author: .unify(f.publicAuthor), committer: .unify(f.publicCommitter), importAuthor: .unify(f.localAuthor), importCommitter: .unify(f.localCommitter))
        let saved = try await f.engine.saveTargets(["main", "feature/tablet"].map {
            PublishTarget(repositoryID: f.repository.id, name: "多分支目标", url: f.remoteA.path, sourceRef: "refs/heads/" + $0, targetRef: "refs/heads/" + $0, rules: rules, groupID: groupID)
        })
        let main = saved.first { $0.sourceBranch == "main" }!, feature = saved.first { $0.sourceBranch == "feature/tablet" }!
        let before = try await f.sourceFingerprint()
        let initial = try await f.engine.preparePublish(repositoryIDs: [f.repository.id])
        XCTAssertEqual(initial.plans.count, 2); XCTAssertTrue(initial.failures.isEmpty)
        let results = try await f.engine.executePublish(initial); XCTAssertTrue(results.allSatisfy { $0.state == .succeeded })
        let after = try await f.sourceFingerprint(); XCTAssertEqual(after, before)
        let mainCheckpoint = try await f.engine.store.checkpoint(main.id)!
        let featureCheckpoint = try await f.engine.store.checkpoint(feature.id)!
        XCTAssertNotEqual(main.epochID, feature.epochID)
        XCTAssertNotEqual(mainCheckpoint.canonicalAnchor, featureCheckpoint.canonicalAnchor)
        let excluded = try await f.git(f.remoteA).oid("refs/heads/excluded"); XCTAssertNil(excluded)

        _ = try await git.checked(["switch", "feature/tablet"])
        let appended = try await f.commit(at: f.source, file: "tablet.txt", content: "tablet update\n")
        _ = try await git.checked(["switch", "main"])
        let incremental = try await f.engine.preparePublish(repositoryIDs: [f.repository.id], targetIDs: [feature.id])
        XCTAssertEqual(incremental.plans.first?.mode, .incremental)
        _ = try await f.engine.executePublish(incremental)
        let mainAfter = try await f.engine.store.checkpoint(main.id); XCTAssertEqual(mainAfter, mainCheckpoint)
        let featureAfter = try await f.engine.store.checkpoint(feature.id)!; XCTAssertEqual(featureAfter.canonicalAnchor, appended)
        let publishedMain = try await f.git(f.remoteA).oid(main.targetRef); XCTAssertEqual(publishedMain, mainCheckpoint.remoteHead)

        let other = try await f.collaborator()
        _ = try await f.git(other).checked(["switch", "feature/tablet"])
        _ = try await f.commit(at: other, file: "incoming-tablet.txt", content: "remote tablet\n")
        _ = try await f.git(other).checked(["push", "--", f.remoteA.path, "HEAD:" + feature.targetRef])
        _ = try await git.checked(["switch", "feature/tablet"])
        let plan = try await f.engine.analyzeSync(targetID: feature.id)
        XCTAssertEqual(plan.outcome, .fastForward)
        let applied = try await f.engine.applySync(planID: plan.id); XCTAssertEqual(applied.task.state, .succeeded)
        let actualMain = try await git.oid(main.sourceRef); XCTAssertEqual(actualMain, mainCheckpoint.canonicalAnchor)

        var disabled = feature; disabled.enabled = false
        let updated = try await f.engine.saveTarget(disabled); XCTAssertEqual(updated.epochID, feature.epochID)
        let checkpointBeforeRestart = try await f.engine.store.checkpoint(feature.id)
        try await f.engine.shutdown()
        let reopened = try BridgeEngine(root: f.state); try await reopened.startup()
        let reloaded = try await reopened.store.targets()
        XCTAssertEqual(Set(reloaded.map(\.presentationID)), [groupID])
        XCTAssertFalse(reloaded.first { $0.id == feature.id }!.enabled)
        let featureReloaded = try await reopened.store.checkpoint(feature.id); XCTAssertEqual(featureReloaded, checkpointBeforeRestart)
        let mainReloaded = try await reopened.store.checkpoint(main.id); XCTAssertEqual(mainReloaded, mainCheckpoint)
        let onlyMain = try await reopened.preparePublish(repositoryIDs: [f.repository.id])
        XCTAssertEqual(onlyMain.plans.map { $0.target.id }, [main.id])
        try await reopened.shutdown()
    }

    func testBatchConfigurationValidationAndSQLiteFailureAreAtomic() async throws {
        let f = try await GitFixture.make(), original = try await f.target()
        _ = try await f.publish(original)
        let checkpoint = try await f.engine.store.checkpoint(original.id)
        let valid = PublishTarget(repositoryID: f.repository.id, name: "新目标", url: f.remoteB.path, rules: original.rules)
        var invalid = valid; invalid.id = UUID(); invalid.epochID = UUID(); invalid.targetRef = "refs/heads/invalid ref"
        do { _ = try await f.engine.saveTargets([valid, invalid]); XCTFail("不能部分保存") } catch { }
        let unchanged = try await f.engine.store.targets(); XCTAssertEqual(unchanged.map(\.id), [original.id])
        var collidingEpoch = invalid; collidingEpoch.targetRef = "refs/heads/feature"; collidingEpoch.epochID = original.epochID
        do { try await f.engine.store.saveTargets([valid, collidingEpoch]); XCTFail("事务必须回滚所有配置") } catch BridgeError.mapping { }
        let rolledBack = try await f.engine.store.targets(); XCTAssertEqual(rolledBack.map(\.id), [original.id])
        let afterCheckpoint = try await f.engine.store.checkpoint(original.id); XCTAssertEqual(afterCheckpoint, checkpoint)
    }

    func testLegacyTargetJSONAndPlanFingerprintRemainCompatible() async throws {
        let f = try await GitFixture.make(), target = try await f.target()
        let legacy = try Codec.encode(target)
        XCTAssertFalse(String(decoding: legacy, as: UTF8.self).contains("groupID"))
        let decoded = try Codec.decode(PublishTarget.self, legacy)
        XCTAssertNil(decoded.groupID); XCTAssertEqual(decoded.presentationID, target.id)
        XCTAssertEqual(try Codec.encode(decoded), legacy)
        var grouped = decoded; grouped.groupID = decoded.id
        let saved = try await f.engine.saveTarget(grouped)
        XCTAssertEqual(saved.epochID, target.epochID)
        XCTAssertEqual(saved.id, target.id)
    }
}
