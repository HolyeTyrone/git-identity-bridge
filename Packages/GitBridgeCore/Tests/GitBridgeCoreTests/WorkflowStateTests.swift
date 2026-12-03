import XCTest
@testable import GitBridgeCore
@testable import GitBridgeWorkflow

final class WorkflowStateTests: XCTestCase, @unchecked Sendable {
    @MainActor private func objects(_ f: GitFixture) async throws -> (LibraryStore, HandoffController) {
        let library = LibraryStore(engine: f.engine)
        try await library.reload()
        return (library, HandoffController(library: library, tasks: TaskCenter(engine: f.engine)))
    }

    private func bare(_ f: GitFixture, _ name: String) async throws -> URL {
        let url = f.root.appendingPathComponent("B/\(name).git")
        _ = try await f.git(f.root).checked(["init", "--bare", "-b", "main", url.path])
        return url
    }

    @MainActor func testCheckStoresStatusCountsAndStaleness() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject()
        try await f.collaboratorCommit(repos[0], file: "b.txt", content: "b\n")
        let (library, handoff) = try await objects(f)
        let scope = HandoffScope.project(project.id)
        XCTAssertTrue(handoff.isStale(scope, peerID: peer.id))
        await handoff.check(scope, peerID: peer.id)
        XCTAssertNil(handoff.checkError)
        XCTAssertEqual(library.status(scope, peerID: peer.id)?.incomingCount, 1)
        XCTAssertFalse(handoff.isStale(scope, peerID: peer.id))
        let form = HandoffSettingsForm(scope: scope, peerID: peer.id, library: library)
        try await form.load()
        form.rows[0].draft.url = try await bare(f, "新地址").path
        _ = try await form.save()
        XCTAssertTrue(handoff.isStale(scope, peerID: peer.id))
        await handoff.check(scope, peerID: peer.id)
        XCTAssertFalse(handoff.isStale(scope, peerID: peer.id))
    }

    @MainActor func testSettingsFormFirstOpenCopiesPeerDefaultsAndSaves() async throws {
        let f = try await GitFixture.make()
        let tools = try await f.addSource("工具 仓库")
        try await f.bRemote(f.repository); try await f.bRemote(tools)
        let project = try await f.engine.saveProject(ProjectRecord(name: "项目"), repositoryIDs: [f.repository.id, tools.id])
        let peer = try await f.makePeer()
        let (library, _) = try await objects(f)
        let form = HandoffSettingsForm(scope: .project(project.id), peerID: peer.id, library: library)
        try await form.load()
        XCTAssertEqual(form.defaults?.settings, peer.initial)
        XCTAssertEqual(form.rows.count, 2)
        for row in form.rows {
            XCTAssertTrue(row.draft.participates)
            XCTAssertEqual(row.draft.selectedBranches, ["refs/heads/main"])
            XCTAssertEqual(row.currentBranch, "refs/heads/main")
            XCTAssertEqual(form.effectiveURL(row), peer.initial.expandURL(repositoryName: row.repository.name))
        }
        XCTAssertTrue(form.problems.isEmpty, "\(form.problems)")
        XCTAssertTrue(form.canSave)
        let migrations = try await form.save()
        XCTAssertTrue(migrations.isEmpty)
        XCTAssertFalse(form.hasUnsavedChanges)
        for repository in [f.repository!, tools] {
            let enabled = try await f.engine.store.targets(repositoryID: repository.id).filter(\.enabled)
            XCTAssertEqual(enabled.map(\.url), [peer.initial.expandURL(repositoryName: repository.name)])
        }
    }

    @MainActor func testSettingsFormFlagsInvalidURLAndMissingLocalIdentity() async throws {
        let f = try await GitFixture.make()
        let frontend = try await f.addSource("前端 仓库")
        let tools = try await f.addSource("tools")
        let project = try await f.engine.saveProject(ProjectRecord(name: "项目"), repositoryIDs: [frontend.id, tools.id])
        let peer = try await f.engine.savePeer(PeerProfile(name: "云", initial: HandoffSettings(author: f.bAuthor, urlTemplate: "https://git.example.test/team/{repoName}.git")))
        let (library, _) = try await objects(f)
        let form = HandoffSettingsForm(scope: .project(project.id), peerID: peer.id, library: library)
        try await form.load()
        let invalid = try XCTUnwrap(form.problems[frontend.id])
        XCTAssertTrue(invalid.contains("地址无效") && invalid.contains("前端 仓库"), invalid)
        XCTAssertNil(form.problems[tools.id])
        XCTAssertFalse(form.canSave)
        let index = try XCTUnwrap(form.rows.firstIndex { $0.repository.id == frontend.id })
        form.rows[index].draft.url = "https://git.example.test/team/frontend.git"
        XCTAssertNil(form.problems[frontend.id])
        XCTAssertTrue(form.canSave)

        var record = try await f.engine.store.repository(tools.id)
        record.localAuthor = nil; record.localCommitter = nil
        try await f.engine.saveRepository(record)
        try await library.reload()
        try await form.load()
        let reloaded = try XCTUnwrap(form.rows.firstIndex { $0.repository.id == frontend.id })
        form.rows[reloaded].draft.url = "https://git.example.test/team/frontend.git"
        XCTAssertEqual(form.problems[tools.id], "缺少本机身份")
        XCTAssertFalse(form.canSave)
        try await form.setLocalIdentity(repositoryID: tools.id, author: f.localAuthor, committer: f.localCommitter)
        XCTAssertNil(form.problems[tools.id])
        XCTAssertTrue(form.canSave)
        XCTAssertEqual(form.rows[reloaded].draft.url, "https://git.example.test/team/frontend.git")
    }

    @MainActor func testSettingsFormReportsMigrationForChangedAddress() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject()
        let (library, _) = try await objects(f)
        let form = HandoffSettingsForm(scope: .project(project.id), peerID: peer.id, library: library)
        try await form.load()
        form.rows[0].draft.url = try await bare(f, "迁移").path
        XCTAssertTrue(form.hasUnsavedChanges)
        let migrations = try await form.save()
        XCTAssertEqual(migrations.map(\.id), [repos[0].id])
    }

    @MainActor func testRecentHandoffsListsSendThenReceive() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject()
        let (_, handoff) = try await objects(f)
        let scope = HandoffScope.project(project.id)
        let sent = await handoff.recent(scope, peerID: peer.id)
        XCTAssertEqual(sent.map(\.incoming), [false])
        XCTAssertEqual(sent.first?.repositoryCount, 1)
        try await f.collaboratorCommit(repos[0], file: "b.txt", content: "b\n")
        let batch = try await f.engine.prepareReceive(scope: scope, peerID: peer.id)
        _ = try await f.engine.applyReceive(batchID: batch.id, selection: Set(batch.items.map(\.id)))
        let both = await handoff.recent(scope, peerID: peer.id)
        XCTAssertEqual(both.map(\.incoming), [true, false])
    }

    @MainActor func testHandoffCheckDrainsProgressEventsAndTracksPeerGranularity() async throws {
        let f = try await GitFixture.make()
        let (project, peer, _) = try await f.handedOffProject()
        let otherPeer = try await f.makePeer(name: "C 电脑")
        let (_, handoff) = try await objects(f)
        let scope = HandoffScope.project(project.id)
        XCTAssertFalse(handoff.isChecking(scope, peerID: peer.id))
        await handoff.check(scope, peerID: peer.id)
        await handoff.check(scope, peerID: otherPeer.id)
        XCTAssertFalse(handoff.isChecking(scope, peerID: peer.id))
        XCTAssertFalse(handoff.isChecking(scope, peerID: otherPeer.id))
        XCTAssertFalse(handoff.tasks.events.isEmpty, "只读状态检查也应把进度事件刷新到 TaskCenter")
    }
}
