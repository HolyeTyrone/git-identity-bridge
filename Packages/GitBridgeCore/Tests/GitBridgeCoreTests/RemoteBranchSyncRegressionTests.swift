import XCTest
@testable import GitBridgeCore

/// Regression tests for pulling branches created on the remote by another computer.
/// Except for the compatibility test 9b, every test fails on bb736c2 (the first
/// remote-branch implementation).
final class RemoteBranchSyncRegressionTests: XCTestCase, @unchecked Sendable {
    private func rules(_ f: GitFixture) -> IdentityRules {
        IdentityRules(author: .unify(f.publicAuthor), committer: .unify(f.publicCommitter), importAuthor: .unify(f.localAuthor), importCommitter: .unify(f.localCommitter))
    }

    private func sourceCache(_ f: GitFixture) -> GitClient {
        GitClient(path: f.state.appendingPathComponent("repositories/\(f.repository.id.uuidString)/source.git").path, managed: true)
    }

    @discardableResult
    private func pushRemoteBranch(_ f: GitFixture, branch: String, file: String, content: String, from start: String = "origin/main") async throws -> String {
        let collaborator = try await f.collaborator()
        let git = f.git(collaborator)
        _ = try await git.checked(["switch", "-c", branch, start])
        let oid = try await f.commit(at: collaborator, file: file, content: content, message: "remote \(branch)",
                                     author: Identity(name: "Computer B", email: "b@remote.test"))
        _ = try await git.checked(["push", "--", f.remoteA.path, "HEAD:refs/heads/\(branch)"])
        return oid
    }

    // 1. An existing, diverged same-name local branch is merged in the isolated stage. The stage
    //    clone only carries refs/heads/*, so the local head has to be fetched explicitly.
    func testUntrackedDivergedLocalBranchProducesMergeCandidate() async throws {
        let f = try await GitFixture.make()
        let mainTarget = try await f.target()
        _ = try await f.publish(mainTarget)
        let sourceGit = f.git(f.source)
        _ = try await sourceGit.checked(["switch", "-c", "feature/x"])
        let localOnly = try await f.commit(at: f.source, file: "local-only.txt", content: "local\n", message: "local feature work")
        try await pushRemoteBranch(f, branch: "feature/x", file: "remote-only.txt", content: "remote\n")
        let before = try await f.sourceFingerprint()

        let plan = try await f.engine.analyzeRemoteBranch(donorTargetID: mainTarget.id, remoteRef: "refs/heads/feature/x")
        XCTAssertEqual(plan.outcome, .mergeReady)
        XCTAssertEqual(plan.sourceSnapshot.selectedOID, localOnly)
        let candidate = try await GitObjects.commit(try XCTUnwrap(plan.candidateHead), in: sourceCache(f))
        XCTAssertEqual(candidate.parents, [localOnly, plan.restoredHead])
        let unchanged = try await f.sourceFingerprint()
        XCTAssertEqual(unchanged, before)

        let applied = try await f.engine.applySync(planID: plan.id)
        XCTAssertEqual(applied.task.state, .succeeded, applied.task.detail)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.source.appendingPathComponent("local-only.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.source.appendingPathComponent("remote-only.txt").path))
        let active = try await f.engine.store.target(plan.target.id)
        let checkpoint = try await f.engine.store.checkpoint(active.id)
        XCTAssertTrue(active.enabled)
        XCTAssertEqual(checkpoint?.epochID, active.epochID)
    }

    // 2. Only donor branches and the target branch are copied into source.git, under an
    //    analysis-scoped namespace that is removed on success and on failure.
    func testUntrackedAnalysisDoesNotCopyUnselectedBranchesOrLeakRefs() async throws {
        let f = try await GitFixture.make()
        let mainTarget = try await f.target()
        _ = try await f.publish(mainTarget)
        let sourceGit = f.git(f.source)
        _ = try await sourceGit.checked(["switch", "-c", "private/never-selected"])
        let privateCommit = try await f.commit(at: f.source, file: "private-notes.txt", content: "private\n", message: "private work")
        _ = try await sourceGit.checked(["switch", "main"])
        try await pushRemoteBranch(f, branch: "feature/y", file: "y.txt", content: "y\n")

        _ = try await f.engine.analyzeRemoteBranch(donorTargetID: mainTarget.id, remoteRef: "refs/heads/feature/y")
        _ = try await f.engine.analyzeRemoteBranch(donorTargetID: mainTarget.id, remoteRef: "refs/heads/feature/y")
        // A failing analysis (independent root) must clean up as well.
        let collaborator = try await f.collaborator()
        let collabGit = f.git(collaborator)
        _ = try await collabGit.checked(["checkout", "--orphan", "unrelated"])
        _ = try await collabGit.checked(["rm", "-rf", "."])
        _ = try await f.commit(at: collaborator, file: "orphan.txt", content: "orphan\n", message: "orphan root")
        _ = try await collabGit.checked(["push", "--", f.remoteA.path, "HEAD:refs/heads/unrelated"])
        do {
            _ = try await f.engine.analyzeRemoteBranch(donorTargetID: mainTarget.id, remoteRef: "refs/heads/unrelated")
            XCTFail("independent root must be rejected")
        } catch {}

        let cache = sourceCache(f)
        let leftover = try await cache.text(["for-each-ref", "--format=%(refname)", "refs/bridge/local-heads/", "refs/bridge/analysis/"])
        XCTAssertEqual(leftover, "", "analysis-scoped refs accumulate:\n\(leftover)")
        let copied = try await cache.oid(privateCommit)
        XCTAssertNil(copied, "an unselected private branch was copied into the managed source.git")
    }

    // 2b. Same root cause: copying every branch through the fsck-checking managed fetch let an
    //     unrelated legacy branch with an fsck-invalid object break the remote-branch pull.
    func testUnrelatedLegacyBranchDoesNotBreakRemoteBranchPull() async throws {
        let f = try await GitFixture.make()
        let mainTarget = try await f.target()
        _ = try await f.publish(mainTarget)
        let sourceGit = f.git(f.source)
        let tree = try await sourceGit.text(["rev-parse", "HEAD^{tree}"])
        let legacy = Data("tree \(tree)\nauthor Legacy <legacy@x> 1234567890 +25000\ncommitter Legacy <legacy@x> 1234567890 +25000\n\nlegacy import\n".utf8)
        let oid = try await sourceGit.text(["hash-object", "--literally", "-t", "commit", "-w", "--stdin"], input: legacy)
        _ = try await sourceGit.checked(["update-ref", "refs/heads/legacy/svn-import", oid])
        try await pushRemoteBranch(f, branch: "feature/l", file: "l.txt", content: "l\n")

        let plan = try await f.engine.analyzeRemoteBranch(donorTargetID: mainTarget.id, remoteRef: "refs/heads/feature/l")
        XCTAssertEqual(plan.outcome, .createBranch)
    }

    // 3. A confirmed sibling whose local branch was deleted (normal "delete merged branch"
    //    workflow) or rewritten is skipped instead of blocking every remote-branch pull.
    func testDeletedSiblingBranchDoesNotBlockRemoteBranchPull() async throws {
        let f = try await GitFixture.make()
        let group = UUID()
        let sourceGit = f.git(f.source)
        _ = try await sourceGit.checked(["switch", "-c", "old-feature"])
        _ = try await f.commit(at: f.source, file: "old.txt", content: "old\n")
        _ = try await sourceGit.checked(["switch", "-c", "reset-feature"])
        _ = try await f.commit(at: f.source, file: "reset.txt", content: "reset\n")
        _ = try await sourceGit.checked(["switch", "main"])
        let mainTarget = try await f.engine.saveTarget(PublishTarget(repositoryID: f.repository.id, name: "目标 A", url: f.remoteA.path,
                                                                     sourceRef: "refs/heads/main", targetRef: "refs/heads/main", rules: rules(f), groupID: group))
        for branch in ["old-feature", "reset-feature"] {
            _ = try await f.engine.saveTarget(PublishTarget(repositoryID: f.repository.id, name: "目标 A", url: f.remoteA.path,
                                                            sourceRef: "refs/heads/\(branch)", targetRef: "refs/heads/\(branch)", rules: rules(f), groupID: group))
        }
        _ = try await f.publish()
        _ = try await sourceGit.checked(["branch", "-D", "old-feature"])
        // reset-feature no longer contains its published history (reset + new commit).
        _ = try await sourceGit.checked(["branch", "-f", "reset-feature", "main"])
        _ = try await sourceGit.checked(["switch", "reset-feature"])
        _ = try await f.commit(at: f.source, file: "rewritten.txt", content: "rewritten\n")
        _ = try await sourceGit.checked(["switch", "main"])
        try await pushRemoteBranch(f, branch: "topic", file: "topic.txt", content: "topic\n")
        try await pushRemoteBranch(f, branch: "topic-3", file: "topic-3.txt", content: "topic 3\n")

        let plan = try await f.engine.analyzeRemoteBranch(donorTargetID: mainTarget.id, remoteRef: "refs/heads/topic")
        XCTAssertEqual(plan.outcome, .createBranch)
        let mainHead = try await sourceGit.oid("main")
        XCTAssertEqual(plan.checkpoint.canonicalAnchor, mainHead)

        // With every donor unusable the existing "no confirmed baseline" error remains.
        _ = try await sourceGit.checked(["switch", "-c", "only"])
        _ = try await sourceGit.checked(["branch", "-D", "main", "reset-feature"])
        do {
            _ = try await f.engine.analyzeRemoteBranch(donorTargetID: mainTarget.id, remoteRef: "refs/heads/topic-3")
            XCTFail("analysis without any usable donor must fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("尚无已同步的基准分支"), error.localizedDescription)
        }
    }

    // 9. The discovery record has its own derived plan id: it never overwrites (or is
    //    overwritten by) the ssh-diagnostic row of a target whose group id is its own id.
    func testDiscoveryDoesNotOverwriteSSHDiagnostic() async throws {
        let f = try await GitFixture.make()
        let mainTarget = try await f.target()
        _ = try await f.publish(mainTarget)
        _ = try await f.engine.diagnostic(targetID: mainTarget.id)
        let before = try await f.engine.store.plans(SSHDiagnostic.self, kind: "ssh-diagnostic")
        XCTAssertEqual(before.count, 1)
        _ = try await f.engine.discoverRemoteBranches(targetID: mainTarget.id)
        let after = try await f.engine.store.plans(SSHDiagnostic.self, kind: "ssh-diagnostic")
        XCTAssertEqual(after.count, 1, "discovery overwrote the ssh-diagnostic plan row")
        _ = try await f.engine.diagnostic(targetID: mainTarget.id)
        let discoveries = try await f.engine.store.plans(RemoteBranchDiscovery.self, kind: "remote-branch-discovery")
        XCTAssertEqual(discoveries.count, 1, "diagnostic overwrote the discovery plan row")
    }

    // 9b. A discovery row written by an earlier build (plan id == group id) is retired when the
    //     group is rediscovered, so readers never see two rows for one group.
    func testLegacyDiscoveryRowIsReplacedNotDuplicated() async throws {
        let f = try await GitFixture.make()
        let mainTarget = try await f.target()
        _ = try await f.publish(mainTarget)
        let legacy = RemoteBranchDiscovery(groupID: mainTarget.presentationID, donorTargetID: mainTarget.id, repositoryID: f.repository.id,
                                           url: mainTarget.url, checkedAt: Date(timeIntervalSince1970: 0), hasConfirmedBaseline: true, items: [])
        try await f.engine.store.savePlan(legacy, id: mainTarget.presentationID, kind: "remote-branch-discovery")
        _ = try await f.engine.discoverRemoteBranches(targetID: mainTarget.id)
        let rows = try await f.engine.store.plans(RemoteBranchDiscovery.self, kind: "remote-branch-discovery")
        XCTAssertEqual(rows.count, 1)
        XCTAssertGreaterThan(rows.first?.checkedAt ?? .distantPast, Date(timeIntervalSince1970: 0))
    }

    // 4. Unapplied preview maps of a pending branch (customised import identity, as in
    //    RemoteBranchSyncTests) must not block inheriting the donor's confirmed maps later.
    //    Activation switches the target to the checkpoint's epoch, so publishing does not inherit.
    func testSpeculativePendingImportMapDoesNotBlockConfirmedDonorInheritance() async throws {
        let f = try await GitFixture.make()
        let mainTarget = try await f.target()
        _ = try await f.publish(mainTarget)
        let collaborator = try await f.collaborator()
        let git = f.git(collaborator)
        let b = Identity(name: "Computer B", email: "b@remote.test")
        _ = try await f.commit(at: collaborator, file: "main-r1.txt", content: "r1\n", message: "main r1", author: b)
        _ = try await git.checked(["push", "--", f.remoteA.path, "HEAD:refs/heads/main"])
        _ = try await git.checked(["switch", "-c", "feature/s"])
        let featureCommit = try await f.commit(at: collaborator, file: "feature-s.txt", content: "s\n", message: "feature s", author: b)
        _ = try await git.checked(["push", "--", f.remoteA.path, "HEAD:refs/heads/feature/s"])

        let preview = try await f.engine.analyzeRemoteBranch(donorTargetID: mainTarget.id, remoteRef: "refs/heads/feature/s")
        var pending = try await f.engine.store.target(preview.target.id)
        pending.rules.importAuthor = .unify(Identity(name: "Restored On A", email: "restored-a@local.test"))
        pending = try await f.engine.saveTarget(pending)
        let customPreview = try await f.engine.analyzeSync(targetID: pending.id)
        XCTAssertEqual(customPreview.outcome, .createBranch)

        let mainPlan = try await f.engine.analyzeSync(targetID: mainTarget.id)
        XCTAssertEqual(mainPlan.outcome, .fastForward)
        let appliedMain = try await f.engine.applySync(planID: mainPlan.id)
        XCTAssertEqual(appliedMain.task.state, .succeeded, appliedMain.task.detail)

        let again = try await f.engine.analyzeSync(targetID: pending.id)
        XCTAssertEqual(again.outcome, .createBranch)
        XCTAssertNotEqual(again.epochID, customPreview.epochID, "a conflicting preview epoch must not be reused")
        let restoredTip = try await GitObjects.commit(again.restoredHead, in: sourceCache(f))
        XCTAssertEqual(restoredTip.parents, [mainPlan.restoredHead], "the branch must sit on the confirmed donor commit")
        // A plain re-analysis reuses the same (compatible) epoch instead of creating one per preview.
        let stable = try await f.engine.analyzeSync(targetID: pending.id)
        XCTAssertEqual(stable.epochID, again.epochID)
        let applied = try await f.engine.applySync(planID: stable.id)
        XCTAssertEqual(applied.task.state, .succeeded, applied.task.detail)
        let active = try await f.engine.store.target(pending.id)
        XCTAssertEqual(active.epochID, stable.epochID, "activation must switch the target epoch with the checkpoint")
        let checkpoint = try await f.engine.store.checkpoint(pending.id)
        XCTAssertEqual(checkpoint?.epochID, active.epochID)
        // The stale custom preview cannot be applied after the newer one activated the target.
        do {
            _ = try await f.engine.applySync(planID: customPreview.id)
            XCTFail("old preview must be stale after activation")
        } catch {}

        _ = try await f.git(f.source).checked(["switch", "feature/s"])
        _ = try await f.commit(at: f.source, file: "a.txt", content: "a\n", message: "on A")
        let batch = try await f.engine.preparePublish(repositoryIDs: [f.repository.id], targetIDs: [pending.id])
        XCTAssertTrue(batch.failures.isEmpty, batch.failures.map(\.reason).joined())
        XCTAssertEqual(batch.plans.first?.mode, .incremental)
        XCTAssertEqual(batch.plans.first?.rewrite.created, 1)
        let pushed = try await f.engine.executePublish(batch)
        XCTAssertEqual(pushed.first?.state, .succeeded, pushed.first?.detail ?? "")
        let remoteTip = try await f.git(f.remoteA).oid("refs/heads/feature/s")
        let remoteCommit = try await GitObjects.commit(try XCTUnwrap(remoteTip), in: f.git(f.remoteA))
        XCTAssertEqual(remoteCommit.parents, [featureCommit])
    }

    // 5. At most one enabled target may manage a remote branch: re-checked at analysis time,
    //    before an apply touches the source repo, and inside the activation transaction.
    func testRemoteBranchIsNotActivatedForTwoEnabledTargets() async throws {
        let f = try await GitFixture.make()
        let sourceGit = f.git(f.source)
        _ = try await sourceGit.checked(["switch", "-c", "dev"])
        _ = try await f.commit(at: f.source, file: "dev.txt", content: "dev\n")
        _ = try await sourceGit.checked(["switch", "main"])
        let mainTarget = try await f.target()
        let devTarget = try await f.engine.saveTarget(PublishTarget(repositoryID: f.repository.id, name: "目标 dev", url: f.remoteA.path,
                                                                    sourceRef: "refs/heads/dev", targetRef: "refs/heads/dev", rules: rules(f)))
        _ = try await f.publish()
        try await pushRemoteBranch(f, branch: "feature/two", file: "two.txt", content: "two\n")

        let first = try await f.engine.analyzeRemoteBranch(donorTargetID: mainTarget.id, remoteRef: "refs/heads/feature/two")
        let second = try await f.engine.analyzeRemoteBranch(donorTargetID: devTarget.id, remoteRef: "refs/heads/feature/two", localRef: "refs/heads/feature/two-b")
        XCTAssertNotEqual(first.target.id, second.target.id)
        let applied = try await f.engine.applySync(planID: first.id)
        XCTAssertEqual(applied.task.state, .succeeded, applied.task.detail)
        let before = try await f.sourceFingerprint()
        do {
            _ = try await f.engine.applySync(planID: second.id)
            XCTFail("a second target must not be activated for the same remote branch")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("另一个启用目标"), error.localizedDescription)
        }
        let unchanged = try await f.sourceFingerprint()
        XCTAssertEqual(unchanged, before, "the rejected apply touched the source repository")
        _ = try? await f.engine.analyzeSync(targetID: second.target.id)

        let enabled = try await f.engine.store.targets().filter { $0.enabled && $0.targetRef == "refs/heads/feature/two" }
        XCTAssertLessThanOrEqual(enabled.count, 1, "two enabled targets now manage the same remote ref")
    }

    // 7. The pending target is persisted only after preflight and the remote-ref check pass.
    func testBlockedRemoteBranchAnalysisDoesNotPersistPendingTarget() async throws {
        let f = try await GitFixture.make()
        let mainTarget = try await f.target()
        _ = try await f.publish(mainTarget)
        try await pushRemoteBranch(f, branch: "feature/dirty", file: "d.txt", content: "d\n")
        let scratch = f.source.appendingPathComponent("scratch.txt")
        try FileSystem.write(Data("untracked\n".utf8), to: scratch)
        let before = try await f.engine.store.targets().count
        do {
            _ = try await f.engine.analyzeRemoteBranch(donorTargetID: mainTarget.id, remoteRef: "refs/heads/feature/dirty")
            XCTFail("dirty workspace must block")
        } catch {}
        try FileManager.default.removeItem(at: scratch)
        do {
            _ = try await f.engine.analyzeRemoteBranch(donorTargetID: mainTarget.id, remoteRef: "refs/heads/does-not-exist")
            XCTFail("missing remote branch must fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("已不存在"), error.localizedDescription)
        }
        let after = try await f.engine.store.targets().count
        XCTAssertEqual(after, before, "blocked/failed analyses left pending targets behind")
        let plan = try await f.engine.analyzeRemoteBranch(donorTargetID: mainTarget.id, remoteRef: "refs/heads/feature/dirty")
        XCTAssertEqual(plan.outcome, .createBranch)
        let saved = try await f.engine.store.target(plan.target.id)
        XCTAssertFalse(saved.enabled)
        let task = try await f.engine.store.task(plan.id)
        XCTAssertEqual(task.targetID, plan.target.id)
    }

    // 6. Untracked `.localOnly` (remote branch == a mapped donor commit, local same-name branch
    //    ahead) records the baseline and activates like `.alreadyIntegrated`.
    func testUntrackedLocalOnlyBranchGetsBaseline() async throws {
        let f = try await GitFixture.make()
        let mainTarget = try await f.target()
        let published = try await f.publish(mainTarget).plans[0].rewrite.head
        let sourceGit = f.git(f.source)
        _ = try await sourceGit.checked(["switch", "-c", "feature/ahead"])
        _ = try await f.commit(at: f.source, file: "ahead.txt", content: "ahead\n")
        let collaborator = try await f.collaborator()
        _ = try await f.git(collaborator).checked(["push", "--", f.remoteA.path, "\(published):refs/heads/feature/ahead"])

        let plan = try await f.engine.analyzeRemoteBranch(donorTargetID: mainTarget.id, remoteRef: "refs/heads/feature/ahead")
        XCTAssertEqual(plan.outcome, .localOnly)
        let checkpoint = try await f.engine.store.checkpoint(plan.target.id)
        XCTAssertNotNil(checkpoint, "localOnly untracked branch left without a sync baseline")
        var target = try await f.engine.store.target(plan.target.id)
        XCTAssertTrue(target.enabled)
        target = try await f.engine.saveTarget(target)
        let batch = try await f.engine.preparePublish(repositoryIDs: [f.repository.id], targetIDs: [target.id])
        XCTAssertEqual(batch.plans.first?.mode, .incremental, batch.failures.map(\.reason).joined())
    }

    // 8. createBranch must be creatable by plain `git branch`: D/F conflicts are rejected during
    //    analysis, before anything is written to the source repository.
    func testCreateBranchDirectoryFileConflictIsRejectedBeforeTouchingSource() async throws {
        let f = try await GitFixture.make()
        let mainTarget = try await f.target()
        _ = try await f.publish(mainTarget)
        _ = try await f.git(f.source).checked(["branch", "topic/local"])
        try await pushRemoteBranch(f, branch: "topic", file: "t.txt", content: "t\n")
        let before = try await f.sourceFingerprint()
        do {
            _ = try await f.engine.analyzeRemoteBranch(donorTargetID: mainTarget.id, remoteRef: "refs/heads/topic")
            XCTFail("a branch that git cannot create must be rejected during analysis")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("路径冲突"), error.localizedDescription)
        }
        let after = try await f.sourceFingerprint()
        XCTAssertEqual(after, before)
    }

    // 8b. ...and again right before the first write, when the conflicting branch appears after analysis.
    func testCreateBranchConflictAppearingAfterAnalysisIsRejectedBeforeWrite() async throws {
        let f = try await GitFixture.make()
        let mainTarget = try await f.target()
        _ = try await f.publish(mainTarget)
        try await pushRemoteBranch(f, branch: "topic", file: "t.txt", content: "t\n")
        let plan = try await f.engine.analyzeRemoteBranch(donorTargetID: mainTarget.id, remoteRef: "refs/heads/topic")
        XCTAssertEqual(plan.outcome, .createBranch)
        _ = try await f.git(f.source).checked(["branch", "topic/late"])
        let before = try await f.sourceFingerprint()
        do {
            let result = try await f.engine.applySync(planID: plan.id)
            XCTAssertNotEqual(result.task.state, .needsRecovery, result.task.detail)
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("路径冲突"), error.localizedDescription)
        }
        let after = try await f.sourceFingerprint()
        XCTAssertEqual(after, before, "failed branch creation left refs/objects in the source repo")
    }
}
