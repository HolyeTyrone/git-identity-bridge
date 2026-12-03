import XCTest
@testable import GitBridgeCore
@testable import GitBridgeWorkflow

final class WorkflowFlowTests: XCTestCase, @unchecked Sendable {
    @MainActor private func objects(_ f: GitFixture) async throws -> (LibraryStore, TaskCenter) {
        let library = LibraryStore(engine: f.engine)
        try await library.reload()
        return (library, TaskCenter(engine: f.engine))
    }

    @MainActor private func receive(_ f: GitFixture, _ project: ProjectRecord, _ peer: PeerProfile) async throws -> (ReceiveFlow, TaskCenter) {
        let (library, tasks) = try await objects(f)
        let flow = ReceiveFlow(scope: .project(project.id), peerID: peer.id, library: library, tasks: tasks)
        await flow.start()
        return (flow, tasks)
    }

    @MainActor private func send(_ f: GitFixture, _ project: ProjectRecord, _ peer: PeerProfile) async throws -> (SendFlow, TaskCenter) {
        let (library, tasks) = try await objects(f)
        let flow = SendFlow(scope: .project(project.id), peerID: peer.id, library: library, tasks: tasks)
        await flow.start()
        return (flow, tasks)
    }

    private func suite() -> UserDefaults { UserDefaults(suiteName: "WorkflowFlowTests-\(UUID().uuidString)")! }

    // MARK: Receive

    @MainActor func testReceiveAcrossRepositoriesFastForwardNewBranchAndMerge() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject(extra: ["工具 仓库"])
        try await f.collaboratorCommit(repos[0], file: "b.txt", content: "b\n")
        try await f.collaboratorCommit(repos[0], branch: "feature", file: "f.txt", content: "f\n")
        try await f.collaboratorCommit(repos[1], file: "c.txt", content: "c\n")
        _ = try await f.commit(at: URL(fileURLWithPath: repos[1].path), file: "d.txt", content: "d\n")
        let (flow, tasks) = try await receive(f, project, peer)
        XCTAssertEqual(flow.phase, .review, tasks.lastError ?? "")
        let items = try XCTUnwrap(flow.batch?.items)
        XCTAssertEqual(items.count, 3)
        XCTAssertEqual(flow.selection, Set(items.map(\.id)))
        XCTAssertEqual(flow.confirmCount, 2)
        await flow.apply()
        XCTAssertEqual(flow.phase, .done, tasks.lastError ?? "")
        XCTAssertEqual(flow.results.map(\.state), [.applied, .applied, .applied], "\(flow.results.map(\.detail))")
        let feature = try await f.git(f.source).oid("refs/heads/feature")
        XCTAssertNotNil(feature)
        let author = try await f.git(f.source).text(["log", "-1", "--format=%an <%ae>", "refs/heads/main"])
        XCTAssertEqual(author, f.localAuthor.display)
    }

    @MainActor func testReceiveBlockedByDirtyRepositoryThenSkip() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject(extra: ["工具 仓库"])
        try await f.collaboratorCommit(repos[0], file: "b.txt", content: "b\n")
        try await f.collaboratorCommit(repos[1], file: "c.txt", content: "c\n")
        try FileSystem.write(Data("dirty\n".utf8), to: URL(fileURLWithPath: repos[1].path).appendingPathComponent("草稿.txt"))
        let (flow, _) = try await receive(f, project, peer)
        XCTAssertEqual(flow.phase, .blocked)
        XCTAssertTrue(flow.batch?.blocked.contains { $0.path.contains("工具 仓库") } ?? false, "\(flow.batch?.blocked ?? [])")
        await flow.skip(repos[1].id)
        XCTAssertEqual(flow.phase, .review)
        XCTAssertEqual(Set(flow.batch?.items.map(\.repositoryID) ?? []), [repos[0].id])
    }

    @MainActor func testReceiveRenameAndIgnoreNewBranch() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject()
        try await f.collaboratorCommit(repos[0], branch: "feature", file: "f.txt", content: "f\n")
        try await f.collaboratorCommit(repos[0], branch: "spike", file: "s.txt", content: "s\n")
        let (flow, tasks) = try await receive(f, project, peer)
        let feature = try XCTUnwrap(flow.batch?.items.first { $0.remoteRef == "refs/heads/feature" })
        await flow.rename(feature, to: "b-feature")
        XCTAssertEqual(flow.batch?.items.first { $0.remoteRef == "refs/heads/feature" }?.localRef, "refs/heads/b-feature", tasks.lastError ?? "")
        let spike = try XCTUnwrap(flow.batch?.items.first { $0.remoteRef == "refs/heads/spike" })
        await flow.ignore(spike)
        XCTAssertNil(flow.batch?.items.first { $0.remoteRef == "refs/heads/spike" })
        XCTAssertFalse(flow.selection.contains(spike.id))
        let status = try await f.engine.handoffStatus(scope: .project(project.id), peerID: peer.id)
        XCTAssertEqual(status.repositories.first?.newRemoteBranches, ["refs/heads/feature"])
    }

    @MainActor func testReceiveChangeRestoreReanalyzes() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject()
        try await f.collaboratorCommit(repos[0], file: "b.txt", content: "b\n")
        let (flow, tasks) = try await receive(f, project, peer)
        await flow.changeRestore(repos[0].id, to: .preserve)
        XCTAssertEqual(flow.phase, .review)
        XCTAssertEqual(flow.confirmCount, 1, tasks.lastError ?? "")
        await flow.apply()
        XCTAssertEqual(flow.results.map(\.state), [.applied], "\(flow.results.map(\.detail))")
        let author = try await f.git(f.source).text(["log", "-1", "--format=%an <%ae>", "refs/heads/main"])
        XCTAssertEqual(author, f.bAuthor.display)
    }

    /// A project usually has several repositories; changing one repository's restore must keep the others' settings.
    @MainActor func testReceiveChangeRestoreInMultiRepositoryProject() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject(extra: ["第二 仓库"])
        let otherBefore = try await f.engine.store.targets().filter { $0.repositoryID == repos[1].id }
        try await f.collaboratorCommit(repos[0], file: "b.txt", content: "b\n")
        let (flow, tasks) = try await receive(f, project, peer)
        await flow.changeRestore(repos[0].id, to: .preserve)
        XCTAssertNil(tasks.lastError)
        XCTAssertEqual(flow.phase, .review)
        await flow.apply()
        XCTAssertEqual(flow.results.map(\.state), [.applied], "\(flow.results.map(\.detail))")
        let author = try await f.git(f.source).text(["log", "-1", "--format=%an <%ae>", "refs/heads/main"])
        XCTAssertEqual(author, f.bAuthor.display, "保留原样：取回的提交保持 B 的作者")
        let otherAfter = try await f.engine.store.targets().filter { $0.repositoryID == repos[1].id }
        XCTAssertEqual(otherAfter.map(\.epochID), otherBefore.map(\.epochID), "其他仓库的交接设置不变")
        XCTAssertEqual(otherAfter.map(\.rules), otherBefore.map(\.rules))
    }

    @MainActor func testReceiveConflictMarkedResolvedThenApplies() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject()
        try await f.collaboratorCommit(repos[0], file: "same.txt", content: "remote\n")
        _ = try await f.commit(at: f.source, file: "same.txt", content: "local\n")
        let (flow, tasks) = try await receive(f, project, peer)
        let item = try XCTUnwrap(flow.batch?.items.first)
        let planID = try XCTUnwrap(item.planID)
        XCTAssertEqual(flow.plans[planID]?.outcome, .conflicts)
        XCTAssertFalse(flow.selection.contains(item.id))
        XCTAssertEqual(flow.confirmCount, 0)
        let isolated = f.engine.isolatedMergeDirectory(planID: planID)
        try FileSystem.write(Data("resolved\n".utf8), to: isolated.appendingPathComponent("same.txt"))
        _ = try await f.git(isolated).checked(["add", "same.txt"])
        await flow.markResolved(item)
        XCTAssertEqual(flow.plans[planID]?.outcome, .mergeReady, tasks.lastError ?? "")
        XCTAssertTrue(flow.selection.contains(item.id))
        await flow.apply()
        XCTAssertEqual(flow.results.map(\.state), [.applied], "\(flow.results.map(\.detail))")
        XCTAssertEqual(try String(contentsOf: f.source.appendingPathComponent("same.txt"), encoding: .utf8), "resolved\n")
    }

    @MainActor func testReceiveSkipConflictItemRemovesItAndRestoresOnRecheck() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject(extra: ["工具 仓库"])
        try await f.collaboratorCommit(repos[0], file: "same.txt", content: "remote\n")
        _ = try await f.commit(at: f.source, file: "same.txt", content: "local\n")
        try await f.collaboratorCommit(repos[1], file: "ok.txt", content: "ok\n")
        let (flow, _) = try await receive(f, project, peer)
        XCTAssertEqual(flow.batch?.items.count, 2)
        let conflicting = try XCTUnwrap(flow.batch?.items.first { $0.repositoryID == repos[0].id })
        flow.skipItem(conflicting)
        XCTAssertEqual(flow.batch?.items.map(\.repositoryID), [repos[1].id])
        XCTAssertEqual(flow.confirmCount, 1)
        await flow.changeRestore(repos[1].id, to: .preserve)
        XCTAssertEqual(flow.batch?.items.map(\.repositoryID), [repos[1].id], "重查其他仓库后，已跳过的冲突分支仍保持跳过")
        await flow.start()
        XCTAssertEqual(flow.batch?.items.count, 2, "显式重新检查后，恢复显示被跳过的冲突分支")
    }

    @MainActor func testApplyAfterSourceChangedFailsOnlyThatRepository() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject(extra: ["工具 仓库"])
        try await f.collaboratorCommit(repos[0], file: "b.txt", content: "b\n")
        try await f.collaboratorCommit(repos[1], file: "c.txt", content: "c\n")
        let (flow, _) = try await receive(f, project, peer)
        XCTAssertEqual(flow.confirmCount, 2)
        let tools = URL(fileURLWithPath: repos[1].path)
        let moved = try await f.commit(at: tools, file: "late.txt", content: "late\n")
        await flow.apply()
        let byRepository = Dictionary(grouping: flow.results, by: \.repositoryID)
        XCTAssertEqual(byRepository[repos[0].id]?.map(\.state), [.applied])
        XCTAssertEqual(byRepository[repos[1].id]?.map(\.state), [.failed])
        XCTAssertFalse(byRepository[repos[1].id]?.first?.detail.isEmpty ?? true)
        let head = try await f.git(tools).oid("HEAD")
        XCTAssertEqual(head, moved)
    }

    // MARK: Send

    @MainActor func testSendPushesOnlySelectedRepositories() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject(extra: ["工具 仓库"])
        _ = try await f.commit(at: f.source, file: "a.txt", content: "a\n")
        _ = try await f.commit(at: URL(fileURLWithPath: repos[1].path), file: "b.txt", content: "b\n")
        let (flow, tasks) = try await send(f, project, peer)
        XCTAssertEqual(flow.phase, .review, tasks.lastError ?? "")
        let plans = try XCTUnwrap(flow.publish?.plans)
        XCTAssertEqual(flow.selection, Set(plans.map(\.target.id)))
        let second = try XCTUnwrap(plans.first { $0.target.repositoryID == repos[1].id })
        flow.selection.remove(second.target.id)
        XCTAssertEqual(flow.confirmCount, 1)
        let remote = try await f.bRemote(repos[1])
        let before = try await f.git(remote).oid("refs/heads/main")
        await flow.push()
        XCTAssertEqual(flow.phase, .done, tasks.lastError ?? "")
        XCTAssertEqual(flow.results.map(\.state), [.succeeded])
        let after = try await f.git(remote).oid("refs/heads/main")
        XCTAssertEqual(after, before)
    }

    @MainActor func testSendOverrideNeedsApprovalPerBranch() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject()
        try await f.collaboratorCommit(repos[0], file: "b.txt", content: "b\n")
        _ = try await f.commit(at: f.source, file: "a.txt", content: "a\n")
        let (flow, tasks) = try await send(f, project, peer)
        let failure = try XCTUnwrap(flow.publish?.failures.first)
        XCTAssertEqual(failure.kind, .remoteAhead)
        await flow.requestReplacement(failure.targetID)
        let plan = try XCTUnwrap(flow.publish?.plans.first { $0.target.id == failure.targetID }, tasks.lastError ?? "")
        XCTAssertEqual(plan.mode, .migration)
        XCTAssertFalse(flow.selection.contains(failure.targetID))
        XCTAssertEqual(flow.confirmCount, 0)
        flow.approve(failure.targetID)
        XCTAssertTrue(flow.selection.contains(failure.targetID))
        await flow.push()
        XCTAssertEqual(flow.results.map(\.state), [.succeeded], "\(flow.results.map(\.detail))")
        let head = try await f.git(try await f.bRemote(repos[0])).oid("refs/heads/main")
        XCTAssertEqual(head, plan.rewrite.head)
    }

    @MainActor func testSendRemoteDeletedRepushAndStop() async throws {
        let f = try await GitFixture.make()
        _ = try await f.git(f.source).checked(["branch", "develop"])
        _ = try await f.git(f.source).checked(["branch", "release"])
        let (project, peer, repos) = try await f.handedOffProject(branches: ["refs/heads/develop", "refs/heads/main", "refs/heads/release"])
        let remote = try await f.bRemote(repos[0])
        _ = try await f.git(remote).checked(["update-ref", "-d", "refs/heads/develop"])
        _ = try await f.git(remote).checked(["update-ref", "-d", "refs/heads/release"])
        let targets = try await f.engine.store.targets(repositoryID: repos[0].id)
        let develop = try XCTUnwrap(targets.first { $0.sourceRef == "refs/heads/develop" })
        let release = try XCTUnwrap(targets.first { $0.sourceRef == "refs/heads/release" })
        let (flow, tasks) = try await send(f, project, peer)
        XCTAssertEqual(Set(flow.batch?.remoteDeletedTargetIDs ?? []), [develop.id, release.id])
        await flow.stopHandoff(release.id)
        let stopped = try await f.engine.store.target(release.id)
        XCTAssertFalse(stopped.enabled)
        await flow.requestReplacement(develop.id)
        XCTAssertEqual(flow.batch?.remoteDeletedTargetIDs ?? [], [], tasks.lastError ?? "")
        let repush = try XCTUnwrap(flow.publish?.plans.first { $0.target.id == develop.id })
        XCTAssertNil(repush.expectedRemote)
        XCTAssertEqual(repush.mode, .migration)
        flow.approve(develop.id)
        await flow.push()
        XCTAssertEqual(flow.results.map(\.state), [.succeeded], "\(flow.results.map(\.detail))")
        let restored = try await f.git(remote).oid("refs/heads/develop")
        XCTAssertNotNil(restored)
    }

    @MainActor func testSendResumePreparedBatch() async throws {
        let f = try await GitFixture.make()
        let (project, peer, _) = try await f.handedOffProject()
        _ = try await f.commit(at: f.source, file: "a.txt", content: "a\n")
        let prepared = try await f.engine.prepareSend(scope: .project(project.id), peerID: peer.id)
        let publish = try XCTUnwrap(prepared.publish)
        let (library, tasks) = try await objects(f)
        let flow = await SendFlow.resuming(publish, scope: .project(project.id), peerID: peer.id, library: library, tasks: tasks)
        XCTAssertEqual(flow.phase, .review)
        XCTAssertEqual(flow.selection, Set(publish.plans.map(\.target.id)))
        await flow.push()
        XCTAssertEqual(flow.results.map(\.state), [.succeeded], "\(flow.results.map(\.detail))")
        let again = await SendFlow.resuming(publish, scope: .project(project.id), peerID: peer.id, library: library, tasks: tasks)
        XCTAssertTrue(again.selection.isEmpty, "已执行的计划不能再次选中")
    }

    /// A plan discarded in the task center stays closed when a sibling plan of the same batch is reopened.
    @MainActor func testSendResumeSkipsDiscardedPlan() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject(extra: ["第二 仓库"])
        _ = try await f.commit(at: f.source, file: "a.txt", content: "a\n")
        _ = try await f.commit(at: URL(fileURLWithPath: repos[1].path), file: "c.txt", content: "c\n")
        let prepared = try await f.engine.prepareSend(scope: .project(project.id), peerID: peer.id)
        let publish = try XCTUnwrap(prepared.publish)
        XCTAssertEqual(publish.plans.count, 2)
        let discarded = try XCTUnwrap(publish.plans.first { $0.target.repositoryID == repos[1].id })
        try await f.engine.discardPreparedPublish(taskID: discarded.id)
        let (library, tasks) = try await objects(f)
        let flow = await SendFlow.resuming(publish, scope: .project(project.id), peerID: peer.id, library: library, tasks: tasks)
        XCTAssertFalse(flow.selection.contains(discarded.target.id), "已丢弃的计划不能再次选中")
        XCTAssertEqual(flow.confirmCount, 1)
    }

    // MARK: App state

    @MainActor func testStartSendWithoutPeerOrBindingRoutesToSetup() async throws {
        let f = try await GitFixture.make()
        let state = AppState(engine: f.engine, defaults: suite())
        try await state.library.reload()
        let scope = HandoffScope.repository(f.repository.id)
        state.selection = .repository(f.repository.id)
        state.startReceive()
        guard case .addPeer(let receiveThen, let receiveThenSend)? = state.sheet else { return XCTFail("\(String(describing: state.sheet))") }
        XCTAssertEqual(receiveThen, scope); XCTAssertFalse(receiveThenSend)
        state.sheet = nil
        state.startSend()
        guard case .addPeer(let then, let thenSend)? = state.sheet else { return XCTFail("\(String(describing: state.sheet))") }
        XCTAssertEqual(then, scope); XCTAssertTrue(thenSend)
        let peer = try await f.makePeer()
        try await state.library.reload()
        state.sheet = nil
        state.startSend()
        guard case .handoffSettings(let settingsScope, let peerID, let thenSend)? = state.sheet else { return XCTFail("\(String(describing: state.sheet))") }
        XCTAssertEqual(settingsScope, scope); XCTAssertEqual(peerID, peer.id); XCTAssertTrue(thenSend)
        try await f.bRemote(f.repository)
        let defaults = try await f.engine.handoffDefaults(scope: scope, peerID: peer.id)
        _ = try await f.engine.saveHandoff(scope: scope, peerID: peer.id, defaults: defaults,
                                           repositories: [HandoffRepositoryDraft(repositoryID: f.repository.id, selectedBranches: ["refs/heads/main"])])
        try await state.library.reload()
        state.sheet = nil
        state.startSend()
        guard case .send(let flow)? = state.sheet else { return XCTFail("\(String(describing: state.sheet))") }
        XCTAssertEqual(flow.peerID, peer.id)
        await state.tasks.waitForIdle()
    }

    @MainActor func testSelectionFallsBackWhenItemDisappears() async throws {
        let f = try await GitFixture.make()
        let loose = try await f.addSource("草稿")
        let project = try await f.engine.saveProject(ProjectRecord(name: "项目"), repositoryIDs: [f.repository.id])
        let state = AppState(engine: f.engine, defaults: suite())
        try await state.library.reload()
        state.selection = .project(project.id)
        state.detailRepositoryID = f.repository.id
        try await state.library.removeRepository(f.repository.id)
        try await state.library.removeProject(project.id)
        state.validateSelection()
        XCTAssertEqual(state.selection, .repository(loose.id))
        XCTAssertNil(state.detailRepositoryID)
        let peer = try await f.makePeer()
        try await state.library.reload()
        state.selection = .peer(peer.id)
        try await state.library.deletePeer(peer.id)
        state.validateSelection()
        XCTAssertEqual(state.selection, .repository(loose.id))
        let moved = try await state.library.saveProject(ProjectRecord(name: "新项目"), repositoryIDs: [loose.id])
        state.validateSelection()
        XCTAssertEqual(state.selection, .project(moved.id))
    }

    @MainActor func testPeerChoiceRememberedPerScope() async throws {
        let f = try await GitFixture.make()
        let other = try await f.addSource("其他")
        let first = try await f.engine.saveProject(ProjectRecord(name: "一"), repositoryIDs: [f.repository.id])
        let second = try await f.engine.saveProject(ProjectRecord(name: "二"), repositoryIDs: [other.id])
        let a = try await f.makePeer(name: "A 电脑"), b = try await f.makePeer(name: "B 电脑")
        let defaults = suite()
        let state = AppState(engine: f.engine, defaults: defaults)
        try await state.library.reload()
        XCTAssertEqual(state.peerID(for: .project(first.id)), a.id)
        state.setPeer(b.id, for: .project(first.id))
        XCTAssertEqual(state.peerID(for: .project(first.id)), b.id)
        XCTAssertEqual(state.peerID(for: .project(second.id)), a.id)
        let again = AppState(engine: f.engine, defaults: defaults)
        try await again.library.reload()
        XCTAssertEqual(again.peerID(for: .project(first.id)), b.id)
        try await state.library.deletePeer(b.id)
        XCTAssertEqual(state.peerID(for: .project(first.id)), a.id)
    }
}
