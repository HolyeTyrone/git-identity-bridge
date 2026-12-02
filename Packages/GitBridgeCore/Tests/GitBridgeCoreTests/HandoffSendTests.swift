import XCTest
@testable import GitBridgeCore

final class HandoffSendTests: XCTestCase, @unchecked Sendable {
    private func send(_ f: GitFixture, _ project: ProjectRecord, _ peer: PeerProfile, excluding: Set<UUID> = [], replacing: Set<UUID> = []) async throws -> SendBatch {
        try await f.engine.prepareSend(scope: .project(project.id), peerID: peer.id, excluding: excluding, replacementTargetIDs: replacing)
    }
    private func target(_ f: GitFixture, _ repo: RepositoryRecord, _ ref: String) async throws -> PublishTarget {
        let targets = try await f.engine.store.targets(repositoryID: repo.id)
        return try XCTUnwrap(targets.first { $0.sourceRef == ref })
    }

    func testScopeIsLocalChangesAndNeverPublished() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject(extra: ["前端 仓库"])
        let tools = try await f.addSource("工具 仓库")
        try await f.bRemote(tools)
        _ = try await f.engine.saveProject(project, repositoryIDs: Set(repos.map(\.id) + [tools.id]))
        var drafts: [HandoffRepositoryDraft] = []
        for repo in repos { drafts.append(try await f.engine.handoffDraft(repositoryID: repo.id, peerID: peer.id)) }
        drafts.append(HandoffRepositoryDraft(repositoryID: tools.id, selectedBranches: ["refs/heads/main"]))
        let defaults = try await f.engine.handoffDefaults(scope: .project(project.id), peerID: peer.id)
        _ = try await f.engine.saveHandoff(scope: .project(project.id), peerID: peer.id, defaults: defaults, repositories: drafts)
        _ = try await f.commit(at: f.source, file: "a.txt", content: "a\n")
        let batch = try await send(f, project, peer)
        let publish = try XCTUnwrap(batch.publish)
        XCTAssertEqual(Set(publish.plans.map(\.target.repositoryID)), [repos[0].id, tools.id])
        XCTAssertEqual(publish.plans.first { $0.target.repositoryID == tools.id }?.mode, .initial)
        XCTAssertEqual(publish.plans.first { $0.target.repositoryID == repos[0].id }?.mode, .incremental)
        XCTAssertEqual(batch.unchangedRepositoryIDs, [repos[1].id])
        let tasks = try await f.engine.executePublish(publish)
        XCTAssertEqual(tasks.map(\.state), [.succeeded, .succeeded], "\(tasks.map(\.detail))")
    }

    func testDivergedFailsAsRemoteAheadAndReplacementNeedsApproval() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject()
        try await f.collaboratorCommit(repos[0], file: "b.txt", content: "b\n")
        _ = try await f.commit(at: f.source, file: "a.txt", content: "a\n")
        let first = try await send(f, project, peer)
        let failure = try XCTUnwrap(first.publish?.failures.first)
        XCTAssertEqual(failure.kind, .remoteAhead)
        let batch = try await send(f, project, peer, replacing: [failure.targetID])
        let publish = try XCTUnwrap(batch.publish)
        let plan = try XCTUnwrap(publish.plans.first)
        XCTAssertEqual(plan.mode, .migration); XCTAssertNotNil(plan.historyReplacement)
        do { _ = try await f.engine.executePublish(publish); XCTFail("覆盖远端历史必须逐分支明确批准") } catch BridgeError.invalid(_) { }
        let tasks = try await f.engine.executePublish(publish, approvedMigrations: [failure.targetID])
        XCTAssertEqual(tasks.map(\.state), [.succeeded], "\(tasks.map(\.detail))")
        let remote = try await f.bRemote(repos[0])
        let head = try await f.git(remote).oid("refs/heads/main")
        XCTAssertEqual(head, plan.rewrite.head)
    }

    func testAllModeCreatesTargetsForNewLocalBranches() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject()
        var draft = try await f.engine.handoffDraft(repositoryID: repos[0].id, peerID: peer.id)
        draft.branchMode = .all
        let defaults = try await f.engine.handoffDefaults(scope: .project(project.id), peerID: peer.id)
        _ = try await f.engine.saveHandoff(scope: .project(project.id), peerID: peer.id, defaults: defaults, repositories: [draft])
        _ = try await f.git(f.source).checked(["branch", "feature"])
        _ = try await f.git(f.source).checked(["branch", "shared"])
        try await f.collaboratorCommit(repos[0], branch: "shared", file: "s.txt", content: "s\n")
        let batch = try await send(f, project, peer)
        XCTAssertEqual(batch.createdTargetIDs.count, 1)
        let created = try await f.engine.store.target(try XCTUnwrap(batch.createdTargetIDs.first))
        XCTAssertEqual(created.sourceRef, "refs/heads/feature")
        let publish = try XCTUnwrap(batch.publish)
        XCTAssertEqual(publish.plans.map(\.target.sourceRef), ["refs/heads/feature"])
        XCTAssertEqual(publish.plans.first?.mode, .initial)
        let tasks = try await f.engine.executePublish(publish)
        XCTAssertEqual(tasks.map(\.state), [.succeeded], "\(tasks.map(\.detail))")
        let remote = try await f.bRemote(repos[0])
        let feature = try await f.git(remote).oid("refs/heads/feature")
        XCTAssertNotNil(feature)
        let targets = try await f.engine.store.targets(repositoryID: repos[0].id)
        XCTAssertFalse(targets.contains { $0.sourceRef == "refs/heads/shared" }, "B 上已有同名分支的本机分支交给取回处理")
    }

    func testLocalDeletedBranchDoesNotBlockAndStopHandoffKeepsBaseline() async throws {
        let f = try await GitFixture.make()
        _ = try await f.git(f.source).checked(["branch", "develop"])
        let (project, peer, repos) = try await f.handedOffProject(branches: ["refs/heads/develop", "refs/heads/main"])
        let develop = try await target(f, repos[0], "refs/heads/develop")
        let checkpoint = try await f.engine.store.checkpoint(develop.id)
        let maps = try await f.engine.store.mappings(epochID: develop.epochID)
        _ = try await f.git(f.source).checked(["branch", "-D", "develop"])
        _ = try await f.commit(at: f.source, file: "a.txt", content: "a\n")
        let batch = try await send(f, project, peer)
        XCTAssertEqual(batch.localDeletedTargetIDs, [develop.id])
        XCTAssertEqual(batch.publish?.plans.map(\.target.sourceRef), ["refs/heads/main"])
        try await f.engine.stopHandoff(targetID: develop.id)
        let stopped = try await f.engine.store.target(develop.id)
        XCTAssertFalse(stopped.enabled); XCTAssertEqual(stopped.epochID, develop.epochID)
        let checkpointAfter = try await f.engine.store.checkpoint(develop.id)
        XCTAssertEqual(checkpointAfter, checkpoint)
        let mapsAfter = try await f.engine.store.mappings(epochID: develop.epochID)
        XCTAssertEqual(try Codec.encode(mapsAfter), try Codec.encode(maps))
        let status = try await f.engine.handoffStatus(scope: .project(project.id), peerID: peer.id)
        XCTAssertFalse(status.repositories.first?.branches.contains { $0.sourceRef == "refs/heads/develop" } ?? true)
    }

    func testRemoteDeletedIsSkippedAndRepushUsesEmptyLease() async throws {
        let f = try await GitFixture.make()
        _ = try await f.git(f.source).checked(["branch", "develop"])
        let (project, peer, repos) = try await f.handedOffProject(branches: ["refs/heads/develop", "refs/heads/main"])
        let remote = try await f.bRemote(repos[0])
        _ = try await f.git(remote).checked(["update-ref", "-d", "refs/heads/develop"])
        let develop = try await target(f, repos[0], "refs/heads/develop")
        _ = try await f.commit(at: f.source, file: "a.txt", content: "a\n")
        let first = try await send(f, project, peer)
        XCTAssertEqual(first.remoteDeletedTargetIDs, [develop.id])
        XCTAssertEqual(first.publish?.plans.map(\.target.sourceRef), ["refs/heads/main"])
        let batch = try await send(f, project, peer, replacing: [develop.id])
        let publish = try XCTUnwrap(batch.publish)
        let repush = try XCTUnwrap(publish.plans.first { $0.target.id == develop.id })
        XCTAssertNil(repush.expectedRemote); XCTAssertEqual(repush.mode, .migration)
        let tasks = try await f.engine.executePublish(publish, approvedMigrations: [develop.id])
        XCTAssertTrue(tasks.allSatisfy { $0.state == .succeeded }, "\(tasks.map(\.detail))")
        let restored = try await f.git(remote).oid("refs/heads/develop")
        XCTAssertNotNil(restored)
    }

    func testDirtyRepositoryBlocksSendAndExcludingSkipsIt() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject(extra: ["前端 仓库"])
        _ = try await f.commit(at: f.source, file: "a.txt", content: "a\n")
        let frontend = URL(fileURLWithPath: repos[1].path)
        _ = try await f.commit(at: frontend, file: "b.txt", content: "b\n")
        try FileSystem.write(Data("dirty\n".utf8), to: frontend.appendingPathComponent("未跟踪.txt"))
        let blocked = try await send(f, project, peer)
        XCTAssertFalse(blocked.blocked.isEmpty); XCTAssertNil(blocked.publish)
        let skipped = try await send(f, project, peer, excluding: [repos[1].id])
        XCTAssertTrue(skipped.blocked.isEmpty, "\(skipped.blocked)")
        XCTAssertEqual(skipped.publish?.plans.map(\.target.repositoryID), [repos[0].id])
    }

    func testStaleRecordSourceRefDoesNotBlockSend() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject()
        _ = try await f.git(f.source).checked(["branch", "tmp"])
        var record = try await f.engine.store.repository(repos[0].id)
        record.sourceRef = "refs/heads/tmp"
        try await f.engine.saveRepository(record)
        _ = try await f.git(f.source).checked(["branch", "-D", "tmp"])
        _ = try await f.commit(at: f.source, file: "a.txt", content: "a\n")
        let batch = try await send(f, project, peer)
        XCTAssertTrue(batch.blocked.isEmpty, "\(batch.blocked)")
        XCTAssertEqual(batch.publish?.plans.count, 1)
    }

    func testUngroupedRepositoryHandsOffEndToEnd() async throws {
        let f = try await GitFixture.make()
        try await f.bRemote(f.repository)
        let peer = try await f.makePeer()
        let scope = HandoffScope.repository(f.repository.id)
        let defaults = try await f.engine.handoffDefaults(scope: scope, peerID: peer.id)
        _ = try await f.engine.saveHandoff(scope: scope, peerID: peer.id, defaults: defaults,
                                           repositories: [HandoffRepositoryDraft(repositoryID: f.repository.id, selectedBranches: ["refs/heads/main"])])
        let sent = try await f.engine.prepareSend(scope: scope, peerID: peer.id)
        let tasks = try await f.engine.executePublish(try XCTUnwrap(sent.publish))
        XCTAssertEqual(tasks.map(\.state), [.succeeded], "\(tasks.map(\.detail))")
        try await f.collaboratorCommit(f.repository, file: "b.txt", content: "b\n")
        let batch = try await f.engine.prepareReceive(scope: scope, peerID: peer.id)
        let results = try await f.engine.applyReceive(batchID: batch.id, selection: Set(batch.items.map(\.id)))
        XCTAssertEqual(results.map(\.state), [.applied], "\(results.map(\.detail))")
        let author = try await f.git(f.source).text(["log", "-1", "--format=%an <%ae>"])
        XCTAssertEqual(author, f.localAuthor.display)
    }
}
