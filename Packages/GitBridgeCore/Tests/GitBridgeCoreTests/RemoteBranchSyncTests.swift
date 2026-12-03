import XCTest
@testable import GitBridgeCore

final class RemoteBranchSyncTests: XCTestCase, @unchecked Sendable {
    func testDiscoverPullCreateLocalBranchAndBidirectionalRoundTripFromCollaboratorPushAll() async throws {
        let f = try await GitFixture.make()
        let firstLocalHead = try await f.git(f.source).oid("HEAD")!
        let secondLocalHead = try await f.commit(at: f.source, file: "main-second.txt", content: "v2\n", message: "main commit 2")
        let mainTarget = try await f.target()
        let publishedMain = try await f.publish(mainTarget)
        let remoteMainHead = publishedMain.plans[0].rewrite.head

        // Collaborator B clones cloud repo, creates TWO new branches:
        // 1) feature/from-tip branched off latest main (R_b)
        // 2) hotfix/from-older branched off first commit (R_a, ancestor of R_b)
        let collaborator = try await f.collaborator()
        let collabGit = f.git(collaborator)
        let collabAuthor = Identity(name: "Computer B Dev", email: "b@remote.test")
        let collabCommitter = Identity(name: "Computer B Committer", email: "bc@remote.test")

        _ = try await collabGit.checked(["switch", "-c", "feature/from-b"])
        let r1 = try await f.commit(at: collaborator, file: "feature-b.txt", content: "feature work 1\n", message: "b work 1", author: collabAuthor, committer: collabCommitter)
        let r2 = try await f.commit(at: collaborator, file: "feature-b-2.txt", content: "feature work 2\n", message: "b work 2", author: collabAuthor, committer: collabCommitter)

        let remoteRootParent = try await collabGit.text(["rev-parse", "\(remoteMainHead)^"])
        _ = try await collabGit.checked(["switch", "-c", "hotfix/from-older", remoteRootParent])
        let hotfixRemoteOID = try await f.commit(at: collaborator, file: "hotfix.txt", content: "hotfix from older\n", message: "older branch commit", author: collabAuthor, committer: collabCommitter)

        // Collaborator pushes all branches to cloud remote
        _ = try await collabGit.checked(["push", "--all", "--", f.remoteA.path])

        let beforeFingerprint = try await f.sourceFingerprint()

        // Computer A discovers remote branches
        let discovery = try await f.engine.discoverRemoteBranches(targetID: mainTarget.id)
        XCTAssertTrue(discovery.hasConfirmedBaseline)
        XCTAssertEqual(Set(discovery.items.map(\.remoteBranch)), ["main", "feature/from-b", "hotfix/from-older"])
        XCTAssertEqual(Set(discovery.untrackedItems.map(\.remoteBranch)), ["feature/from-b", "hotfix/from-older"])
        let afterDiscoveryFingerprint = try await f.sourceFingerprint()
        XCTAssertEqual(afterDiscoveryFingerprint, beforeFingerprint, "远端分支发现不得修改源工作区")

        // Preview pulling feature/from-b
        let preview = try await f.engine.analyzeRemoteBranch(donorTargetID: mainTarget.id, remoteRef: "refs/heads/feature/from-b")
        XCTAssertEqual(preview.outcome, .createBranch)
        XCTAssertTrue(preview.canApply)
        XCTAssertEqual(preview.remoteNewCommits, 2)
        XCTAssertEqual(Set(preview.changedFiles), ["feature-b.txt", "feature-b-2.txt"])
        let diffText = try await f.engine.readSyncDiff(planID: preview.id)
        XCTAssertTrue(diffText.contains("feature work 2"))
        let afterPreviewFingerprint = try await f.sourceFingerprint()
        XCTAssertEqual(afterPreviewFingerprint, beforeFingerprint, "隔离恢复与预演不得修改源工作区或提前创建本地分支")

        // Edit import identity on the newly created pending branch target and re-analyze via analyzeSync
        var pendingBranchTarget = try await f.engine.store.target(preview.target.id)
        XCTAssertFalse(pendingBranchTarget.enabled, "应用前待创建新分支目标保持未启用，避免阻塞其他分支正常发布")
        let customImportAuthor = Identity(name: "Restored On A", email: "restored-a@local.test")
        pendingBranchTarget.rules.importAuthor = .unify(customImportAuthor)
        let updatedBranchTarget = try await f.engine.saveTarget(pendingBranchTarget)
        let reanalyzed = try await f.engine.analyzeSync(targetID: updatedBranchTarget.id)
        XCTAssertEqual(reanalyzed.outcome, .createBranch)
        XCTAssertNotEqual(reanalyzed.restoredHead, preview.restoredHead)

        // Apply to create local branch on Computer A
        let applied = try await f.engine.applySync(planID: reanalyzed.id)
        XCTAssertEqual(applied.task.state, .succeeded, applied.task.detail)
        let sourceGit = f.git(f.source)
        let currentCheckedOut = try await sourceGit.text(["symbolic-ref", "-q", "HEAD"])
        XCTAssertEqual(currentCheckedOut, "refs/heads/main", "创建新分支不得强制切换当前检出分支或改动工作区文件")
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.source.appendingPathComponent("feature-b.txt").path))

        let rawLocalFeatureHead = try await sourceGit.oid("refs/heads/feature/from-b")
        let localFeatureHead = try XCTUnwrap(rawLocalFeatureHead)
        XCTAssertEqual(localFeatureHead, reanalyzed.restoredHead)
        let restoredTip = try await GitObjects.commit(localFeatureHead, in: sourceGit)
        XCTAssertEqual(restoredTip.author.identity, customImportAuthor)
        XCTAssertEqual(restoredTip.committer.identity, f.localCommitter)
        let restoredFirst = try await GitObjects.commit(restoredTip.parents[0], in: sourceGit)
        XCTAssertEqual(restoredFirst.parents, [secondLocalHead], "恢复后的新分支必须精确接回本机 canonical 锚点")

        // Also pull hotfix/from-older (branched from an earlier commit, not tip!)
        let hotfixPlan = try await f.engine.analyzeRemoteBranch(donorTargetID: mainTarget.id, remoteRef: "refs/heads/hotfix/from-older")
        XCTAssertEqual(hotfixPlan.outcome, .createBranch)
        XCTAssertEqual(hotfixPlan.checkpoint.canonicalAnchor, firstLocalHead, "从早期提交切出的远端分支必须精确识别分叉基线")
        let hotfixApplied = try await f.engine.applySync(planID: hotfixPlan.id)
        XCTAssertEqual(hotfixApplied.task.state, .succeeded, hotfixApplied.task.detail)
        let rawLocalHotfixOID = try await sourceGit.oid("refs/heads/hotfix/from-older")
        let localHotfixOID = try XCTUnwrap(rawLocalHotfixOID)
        let restoredHotfix = try await GitObjects.commit(localHotfixOID, in: sourceGit)
        XCTAssertEqual(restoredHotfix.parents, [firstLocalHead])
        let currentRemoteHotfixOID = try await f.git(f.remoteA).oid("refs/heads/hotfix/from-older")
        XCTAssertEqual(currentRemoteHotfixOID, hotfixRemoteOID)

        // Computer A switches to feature/from-b, makes a new commit, and publishes incrementally
        let activeFeatureTarget = try await f.engine.store.target(updatedBranchTarget.id)
        XCTAssertTrue(activeFeatureTarget.enabled, "应用成功后新分支目标自动启用")
        _ = try await sourceGit.checked(["switch", "feature/from-b"])
        XCTAssertEqual(try String(contentsOf: f.source.appendingPathComponent("feature-b.txt"), encoding: .utf8), "feature work 1\n")
        _ = try await f.commit(at: f.source, file: "a-followup.txt", content: "from computer A\n", message: "followup on A")

        let publishBack = try await f.engine.preparePublish(repositoryIDs: [f.repository.id], targetIDs: [activeFeatureTarget.id])
        XCTAssertTrue(publishBack.failures.isEmpty, publishBack.failures.map(\.reason).joined(separator: "\n"))
        let featurePublishPlan = try XCTUnwrap(publishBack.plans.first)
        XCTAssertEqual(featurePublishPlan.mode, .incremental)
        XCTAssertEqual(featurePublishPlan.rewrite.created, 1, "已同步的 B 电脑提交必须直接复用映射，只改写 A 新增的 1 个提交")
        let pushTasks = try await f.engine.executePublish(publishBack)
        XCTAssertEqual(pushTasks.first?.state, .succeeded)

        let rawNewRemoteFeatureOID = try await f.git(f.remoteA).oid("refs/heads/feature/from-b")
        let newRemoteFeatureOID = try XCTUnwrap(rawNewRemoteFeatureOID)
        let newRemoteCommit = try await GitObjects.commit(newRemoteFeatureOID, in: f.git(f.remoteA))
        XCTAssertEqual(newRemoteCommit.parents, [r2], "远端新提交的 parent 必须精确指向 B 电脑原提交 r2")
        let r2ParentCheck = try await GitObjects.commit(r2, in: f.git(f.remoteA))
        XCTAssertEqual(r2ParentCheck.parents, [r1])

        // Verify storage compaction remains 100% healthy with imported branch plans & checkpoints
        let compactPlan = try await f.engine.prepareStorageCompaction()
        let compactReceipt = try await f.engine.executeStorageCompaction(compactPlan)
        XCTAssertEqual(compactReceipt.state, "succeeded", compactReceipt.detail)
    }

    func testOrphanRemoteBranchAndPreExistingLocalBranchCollisionAreSafelyBlocked() async throws {
        let f = try await GitFixture.make()
        let mainTarget = try await f.target()
        _ = try await f.publish(mainTarget)

        let collaborator = try await f.collaborator()
        let collabGit = f.git(collaborator)
        _ = try await collabGit.checked(["checkout", "--orphan", "unrelated-history"])
        _ = try await collabGit.checked(["rm", "-rf", "."])
        _ = try await f.commit(at: collaborator, file: "orphan.txt", content: "unrelated\n", message: "orphan root")
        _ = try await collabGit.checked(["push", "--", f.remoteA.path, "HEAD:refs/heads/unrelated-history"])

        let before = try await f.sourceFingerprint()
        do {
            _ = try await f.engine.analyzeRemoteBranch(donorTargetID: mainTarget.id, remoteRef: "refs/heads/unrelated-history")
            XCTFail("无关孤儿历史必须拒绝自动接入")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("同步记录") || error.localizedDescription.contains("parent"), error.localizedDescription)
        }
        let afterOrphanAttempt = try await f.sourceFingerprint()
        XCTAssertEqual(afterOrphanAttempt, before)

        // Valid remote branch preview, then user manually creates the same local branch before apply
        _ = try await collabGit.checked(["switch", "-c", "feature/race", "origin/main"])
        _ = try await f.commit(at: collaborator, file: "race.txt", content: "race\n")
        _ = try await collabGit.checked(["push", "--", f.remoteA.path, "HEAD:refs/heads/feature/race"])

        let validPlan = try await f.engine.analyzeRemoteBranch(donorTargetID: mainTarget.id, remoteRef: "refs/heads/feature/race")
        XCTAssertEqual(validPlan.outcome, .createBranch)
        _ = try await f.git(f.source).checked(["branch", "feature/race"])
        let localMainOID = try await f.git(f.source).oid("refs/heads/feature/race")
        do {
            _ = try await f.engine.applySync(planID: validPlan.id)
            XCTFail("预演后本机已出现同名分支时必须拒绝覆盖创建")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("变化") || error.localizedDescription.contains("已存在"), error.localizedDescription)
        }
        let finalRaceOID = try await f.git(f.source).oid("refs/heads/feature/race")
        XCTAssertEqual(finalRaceOID, localMainOID)
    }
}
