import XCTest
@testable import GitBridgeCore

final class HandoffReceiveTests: XCTestCase, @unchecked Sendable {
    private func receive(_ f: GitFixture, _ project: ProjectRecord, _ peer: PeerProfile, excluding: Set<UUID> = [],
                         names: [ReceiveBranchKey: String] = [:]) async throws -> ReceiveBatch {
        try await f.engine.prepareReceive(scope: .project(project.id), peerID: peer.id, excluding: excluding, localBranchNames: names)
    }
    private func applyAll(_ f: GitFixture, _ batch: ReceiveBatch) async throws -> [ReceiveResult] {
        try await f.engine.applyReceive(batchID: batch.id, selection: Set(batch.items.map(\.id)))
    }

    func testFastForwardMergeAndNewBranchAcrossRepositoriesInOneBatch() async throws {
        let f = try await GitFixture.make()
        let git = f.git(f.source)
        _ = try await git.checked(["branch", "develop"])
        let (project, peer, repos) = try await f.handedOffProject(extra: ["前端 仓库"], branches: ["refs/heads/develop", "refs/heads/main"])
        try await f.collaboratorCommit(repos[0], file: "b-main.txt", content: "b\n")
        _ = try await git.checked(["switch", "develop"])
        _ = try await f.commit(at: f.source, file: "a-dev.txt", content: "a\n")
        _ = try await git.checked(["switch", "main"])
        try await f.collaboratorCommit(repos[0], branch: "develop", file: "b-dev.txt", content: "b\n")
        try await f.collaboratorCommit(repos[1], branch: "feature", file: "b-feature.txt", content: "f\n")
        let batch = try await receive(f, project, peer)
        XCTAssertTrue(batch.blocked.isEmpty, "\(batch.blocked)")
        XCTAssertTrue(batch.items.allSatisfy { $0.failure == nil }, "\(batch.items.compactMap(\.failure))")
        XCTAssertEqual(batch.items.filter { $0.repositoryID == repos[0].id }.map(\.localRef), ["refs/heads/develop", "refs/heads/main"])
        let results = try await applyAll(f, batch)
        XCTAssertEqual(results.map(\.state), [.applied, .applied, .applied], "\(results.map(\.detail))")
        let mainAuthor = try await git.text(["log", "-1", "--format=%an <%ae>", "refs/heads/main"])
        XCTAssertEqual(mainAuthor, f.localAuthor.display)
        let developLine = try await git.text(["rev-list", "--parents", "-n", "1", "refs/heads/develop"])
        XCTAssertEqual(developLine.split(separator: " ").count, 3, "develop 是两个 parent 的合并提交")
        let frontend = f.git(URL(fileURLWithPath: repos[1].path))
        let featureAuthor = try await frontend.text(["log", "-1", "--format=%an <%ae>", "refs/heads/feature"])
        XCTAssertEqual(featureAuthor, f.localAuthor.display)
        let targets = try await f.engine.store.targets(repositoryID: repos[1].id)
        let feature = try XCTUnwrap(targets.first { $0.sourceRef == "refs/heads/feature" })
        XCTAssertTrue(feature.enabled)
        let checkpoint = try await f.engine.store.checkpoint(feature.id)
        XCTAssertNotNil(checkpoint)
    }

    func testDirtyRepositoryBlocksWholeBatchAndSkippingItLetsOthersApply() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject(extra: ["前端 仓库"])
        try await f.collaboratorCommit(repos[0], file: "b0.txt", content: "0\n")
        try await f.collaboratorCommit(repos[1], file: "b1.txt", content: "1\n")
        let frontend = URL(fileURLWithPath: repos[1].path)
        try FileSystem.write(Data("dirty\n".utf8), to: frontend.appendingPathComponent("未跟踪.txt"))
        let syncTasks = try await f.engine.store.tasks().filter { $0.kind == "sync" }.count
        let blocked = try await receive(f, project, peer)
        XCTAssertFalse(blocked.blocked.isEmpty)
        XCTAssertTrue(blocked.blocked.allSatisfy { $0.path == repos[1].path }, "\(blocked.blocked)")
        XCTAssertTrue(blocked.items.isEmpty)
        let afterTasks = try await f.engine.store.tasks().filter { $0.kind == "sync" }.count
        XCTAssertEqual(afterTasks, syncTasks, "整批阻断时不做任何分析")
        let before = try await f.fingerprint(frontend)
        let skipped = try await receive(f, project, peer, excluding: [repos[1].id])
        XCTAssertEqual(Set(skipped.items.map(\.repositoryID)), [repos[0].id])
        let results = try await applyAll(f, skipped)
        XCTAssertEqual(results.map(\.state), [.applied])
        let after = try await f.fingerprint(frontend)
        XCTAssertEqual(after, before)
    }

    func testRewrittenBranchFailsAloneWhileOthersApply() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject(extra: ["前端 仓库"])
        let remote = try await f.bRemote(repos[0])
        let clone = f.root.appendingPathComponent("改写 克隆")
        _ = try await f.git(f.root).checked(["clone", "--no-local", "--", remote.path, clone.path])
        let g = f.git(clone, author: f.bAuthor, committer: f.bAuthor)
        _ = try await g.checked(["commit", "--amend", "--no-gpg-sign", "-m", "rewritten on B"])
        _ = try await g.checked(["push", "--force", "--", remote.path, "HEAD:refs/heads/main"])
        try await f.collaboratorCommit(repos[1], file: "b1.txt", content: "1\n")
        let batch = try await receive(f, project, peer)
        let rewritten = try XCTUnwrap(batch.items.first { $0.repositoryID == repos[0].id })
        XCTAssertNotNil(rewritten.failure); XCTAssertNil(rewritten.planID)
        let ok = try XCTUnwrap(batch.items.first { $0.repositoryID == repos[1].id })
        let results = try await f.engine.applyReceive(batchID: batch.id, selection: [ok.id])
        XCTAssertEqual(results.map(\.state), [.applied], "\(results.map(\.detail))")
    }

    func testConflictMustBeResolvedBeforeApply() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject(extra: ["前端 仓库"])
        _ = try await f.commit(at: f.source, file: "共同 文件.txt", content: "A side\n")
        try await f.collaboratorCommit(repos[0], file: "共同 文件.txt", content: "B side\n")
        try await f.collaboratorCommit(repos[1], file: "b1.txt", content: "1\n")
        let batch = try await receive(f, project, peer)
        let conflict = try XCTUnwrap(batch.items.first { $0.repositoryID == repos[0].id })
        let planID = try XCTUnwrap(conflict.planID)
        let plan = try await f.engine.store.plan(SyncPlan.self, id: planID)
        XCTAssertEqual(plan.outcome, .conflicts)
        let frontend = URL(fileURLWithPath: repos[1].path)
        let before = try await f.fingerprint(frontend)
        do { _ = try await applyAll(f, batch); XCTFail("未解决冲突时不能合入") } catch BridgeError.invalid(_) { }
        let after = try await f.fingerprint(frontend)
        XCTAssertEqual(after, before, "未通过检查时整批不写入")
        let stage = f.engine.isolatedMergeDirectory(planID: planID)
        try FileSystem.write(Data("resolved\n".utf8), to: stage.appendingPathComponent("共同 文件.txt"))
        _ = try await GitClient(path: stage.path, managed: true).checked(["add", "--", "共同 文件.txt"])
        let resolved = try await f.engine.readResolvedConflict(planID: planID)
        XCTAssertEqual(resolved.outcome, .mergeReady)
        let results = try await applyAll(f, batch)
        XCTAssertEqual(results.map(\.state), [.applied, .applied], "\(results.map(\.detail))")
    }

    func testBatchAndResultsSurviveRestart() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject()
        try await f.collaboratorCommit(repos[0], file: "b.txt", content: "b\n")
        let batch = try await receive(f, project, peer)
        _ = try await applyAll(f, batch)
        try await f.engine.shutdown()
        let reopened = try BridgeEngine(root: f.state)
        let saved = try await reopened.store.plan(ReceiveBatch.self, id: batch.id)
        XCTAssertEqual(saved.results?.map(\.state), [.applied])
        try await reopened.shutdown()
    }

    func testIgnoredRemoteBranchIsHiddenUntilUnignored() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject()
        try await f.collaboratorCommit(repos[0], branch: "feature", file: "f.txt", content: "f\n")
        try await f.engine.setRemoteBranchIgnored(repositoryID: repos[0].id, peerID: peer.id, remoteRef: "refs/heads/feature", ignored: true)
        var batch = try await receive(f, project, peer)
        XCTAssertTrue(batch.items.isEmpty)
        XCTAssertEqual(batch.unchangedRepositoryIDs, [repos[0].id])
        try await f.engine.setRemoteBranchIgnored(repositoryID: repos[0].id, peerID: peer.id, remoteRef: "refs/heads/feature", ignored: false)
        batch = try await receive(f, project, peer)
        XCTAssertEqual(batch.items.map(\.remoteRef), ["refs/heads/feature"])
    }

    func testCustomLocalNameForNewRemoteBranch() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject()
        try await f.collaboratorCommit(repos[0], branch: "feature", file: "f.txt", content: "f\n")
        let key = ReceiveBranchKey(repositoryID: repos[0].id, remoteRef: "refs/heads/feature")
        let batch = try await receive(f, project, peer, names: [key: "refs/heads/b-feature"])
        XCTAssertEqual(batch.items.map(\.localRef), ["refs/heads/b-feature"])
        let results = try await applyAll(f, batch)
        XCTAssertEqual(results.map(\.state), [.applied], "\(results.map(\.detail))")
        let created = try await f.git(f.source).oid("refs/heads/b-feature")
        XCTAssertNotNil(created)
        let missing = try await f.git(f.source).oid("refs/heads/feature")
        XCTAssertNil(missing)
    }

    func testReanalyzeReplacesOnlyThatRepository() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject(extra: ["前端 仓库"])
        try await f.collaboratorCommit(repos[0], file: "b0.txt", content: "0\n")
        try await f.collaboratorCommit(repos[1], file: "b1.txt", content: "1\n")
        let batch = try await receive(f, project, peer)
        let x = Identity(name: "X 还原", email: "x@local.test")
        var first = try await f.engine.handoffDraft(repositoryID: repos[0].id, peerID: peer.id)
        first.restore = .identity(x)
        let second = try await f.engine.handoffDraft(repositoryID: repos[1].id, peerID: peer.id)
        let defaults = try await f.engine.handoffDefaults(scope: .project(project.id), peerID: peer.id)
        _ = try await f.engine.saveHandoff(scope: .project(project.id), peerID: peer.id, defaults: defaults, repositories: [first, second])
        let updated = try await f.engine.reanalyzeReceive(batchID: batch.id, repositoryID: repos[0].id)
        func plan(_ b: ReceiveBatch, _ repo: RepositoryRecord) -> UUID? { b.items.first { $0.repositoryID == repo.id }?.planID }
        XCTAssertNotEqual(plan(updated, repos[0]), plan(batch, repos[0]))
        XCTAssertEqual(plan(updated, repos[1]), plan(batch, repos[1]))
        let results = try await applyAll(f, updated)
        XCTAssertEqual(results.map(\.state), [.applied, .applied], "\(results.map(\.detail))")
        let author = try await f.git(f.source).text(["log", "-1", "--format=%an <%ae>"])
        XCTAssertEqual(author, x.display)
    }

    func testRemoteDeletedBranchIsListedNotAnalyzed() async throws {
        let f = try await GitFixture.make()
        _ = try await f.git(f.source).checked(["branch", "develop"])
        let (project, peer, repos) = try await f.handedOffProject(branches: ["refs/heads/develop", "refs/heads/main"])
        let remote = try await f.bRemote(repos[0])
        _ = try await f.git(remote).checked(["update-ref", "-d", "refs/heads/develop"])
        let targets = try await f.engine.store.targets(repositoryID: repos[0].id)
        let develop = try XCTUnwrap(targets.first { $0.sourceRef == "refs/heads/develop" })
        let batch = try await receive(f, project, peer)
        XCTAssertEqual(batch.remoteDeletedTargetIDs, [develop.id])
        XCTAssertTrue(batch.items.isEmpty)
    }

    func testDetachedHeadReceivesThroughUpdateRef() async throws {
        let f = try await GitFixture.make()
        _ = try await f.git(f.source).checked(["branch", "develop"])
        let (project, peer, repos) = try await f.handedOffProject(branches: ["refs/heads/develop", "refs/heads/main"])
        try await f.collaboratorCommit(repos[0], file: "b-main.txt", content: "m\n")
        try await f.collaboratorCommit(repos[0], branch: "develop", file: "b-dev.txt", content: "d\n")
        _ = try await f.git(f.source).checked(["switch", "--detach"])
        let head = try await f.git(f.source).oid("HEAD")
        let batch = try await receive(f, project, peer)
        let results = try await applyAll(f, batch)
        XCTAssertEqual(results.map(\.state), [.applied, .applied], "\(results.map(\.detail))")
        let headAfter = try await f.git(f.source).oid("HEAD")
        XCTAssertEqual(headAfter, head)
        let symbolic = try await f.git(f.source).run(["symbolic-ref", "-q", "HEAD"]).exitCode
        XCTAssertNotEqual(symbolic, 0, "HEAD 仍是 detached")
    }

    func testStaleRecordSourceRefDoesNotBlockReceive() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject()
        _ = try await f.git(f.source).checked(["branch", "tmp"])
        var record = try await f.engine.store.repository(repos[0].id)
        record.sourceRef = "refs/heads/tmp"
        try await f.engine.saveRepository(record)
        _ = try await f.git(f.source).checked(["branch", "-D", "tmp"])
        try await f.collaboratorCommit(repos[0], file: "b.txt", content: "b\n")
        let batch = try await receive(f, project, peer)
        XCTAssertTrue(batch.blocked.isEmpty, "\(batch.blocked)")
        let results = try await applyAll(f, batch)
        XCTAssertEqual(results.map(\.state), [.applied], "\(results.map(\.detail))")
    }

    func testSameNameBranchOnBothSidesIsMerged() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject()
        var draft = try await f.engine.handoffDraft(repositoryID: repos[0].id, peerID: peer.id)
        draft.branchMode = .all
        let defaults = try await f.engine.handoffDefaults(scope: .project(project.id), peerID: peer.id)
        _ = try await f.engine.saveHandoff(scope: .project(project.id), peerID: peer.id, defaults: defaults, repositories: [draft])
        let git = f.git(f.source)
        _ = try await git.checked(["switch", "-c", "feature"])
        _ = try await f.commit(at: f.source, file: "a-feature.txt", content: "a\n")
        _ = try await git.checked(["switch", "main"])
        try await f.collaboratorCommit(repos[0], branch: "feature", file: "b-feature.txt", content: "b\n")
        let batch = try await receive(f, project, peer)
        let item = try XCTUnwrap(batch.items.first)
        XCTAssertEqual(item.localRef, "refs/heads/feature")
        let plan = try await f.engine.store.plan(SyncPlan.self, id: try XCTUnwrap(item.planID))
        XCTAssertTrue([.mergeReady, .fastForward].contains(plan.outcome), "\(plan.outcome)")
        let results = try await f.engine.applyReceive(batchID: batch.id, selection: [item.id])
        XCTAssertEqual(results.map(\.state), [.applied], "\(results.map(\.detail))")
        let targets = try await f.engine.store.targets(repositoryID: repos[0].id)
        let feature = try XCTUnwrap(targets.first { $0.sourceRef == "refs/heads/feature" })
        XCTAssertTrue(feature.enabled)
        let status = try await f.engine.handoffStatus(scope: .project(project.id), peerID: peer.id)
        XCTAssertEqual(status.repositories.first?.newRemoteBranches, [])
    }

    func testRepositoryChangedAfterSummaryFailsAlone() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject(extra: ["前端 仓库"])
        try await f.collaboratorCommit(repos[0], file: "b0.txt", content: "0\n")
        try await f.collaboratorCommit(repos[1], file: "b1.txt", content: "1\n")
        let batch = try await receive(f, project, peer)
        let frontend = URL(fileURLWithPath: repos[1].path)
        let userCommit = try await f.commit(at: frontend, file: "user.txt", content: "u\n")
        let results = try await applyAll(f, batch)
        let byRepo = Dictionary(uniqueKeysWithValues: zip(batch.items.map(\.repositoryID), results))
        XCTAssertEqual(byRepo[repos[0].id]?.state, .applied)
        XCTAssertEqual(byRepo[repos[1].id]?.state, .failed)
        XCTAssertTrue(byRepo[repos[1].id]?.detail.contains("重新") == true)
        let head = try await f.git(frontend).oid("HEAD")
        XCTAssertEqual(head, userCommit)
    }
}
