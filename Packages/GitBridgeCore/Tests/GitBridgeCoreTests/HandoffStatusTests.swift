import XCTest
@testable import GitBridgeCore

final class HandoffStatusTests: XCTestCase, @unchecked Sendable {
    private func status(_ f: GitFixture, _ project: ProjectRecord, _ peer: PeerProfile) async throws -> [UUID: RepositoryHandoffStatus] {
        let status = try await f.engine.handoffStatus(scope: .project(project.id), peerID: peer.id)
        return Dictionary(uniqueKeysWithValues: status.repositories.map { ($0.repositoryID, $0) })
    }

    func testAheadDivergedAndNewBranchesWithoutTouchingSources() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject(extra: ["前端 仓库"])
        try await f.collaboratorCommit(repos[0], file: "b1.txt", content: "1\n")
        try await f.collaboratorCommit(repos[0], file: "b2.txt", content: "2\n")
        _ = try await f.commit(at: URL(fileURLWithPath: repos[1].path), file: "a.txt", content: "a\n")
        try await f.collaboratorCommit(repos[1], branch: "feature", file: "f.txt", content: "f\n")
        let before = try await repos.asyncMap { try await f.fingerprint(URL(fileURLWithPath: $0.path)) }
        let status = try await f.engine.handoffStatus(scope: .project(project.id), peerID: peer.id)
        let byID = Dictionary(uniqueKeysWithValues: status.repositories.map { ($0.repositoryID, $0) })
        XCTAssertEqual(byID[repos[0].id]?.branches.map(\.state), [.remoteAhead(2)])
        XCTAssertEqual(byID[repos[1].id]?.branches.map(\.state), [.localAhead(1)])
        XCTAssertEqual(byID[repos[1].id]?.newRemoteBranches, ["refs/heads/feature"])
        XCTAssertEqual(status.incomingCount, 2); XCTAssertEqual(status.outgoingCount, 1)
        let after = try await repos.asyncMap { try await f.fingerprint(URL(fileURLWithPath: $0.path)) }
        XCTAssertEqual(after, before, "状态检查不得修改源仓库")
        let saved = try await f.engine.savedHandoffStatus(scope: .project(project.id), peerID: peer.id)
        XCTAssertEqual(saved, status)
        _ = try await f.commit(at: f.source, file: "a0.txt", content: "a0\n")
        let diverged = try await self.status(f, project, peer)
        XCTAssertEqual(diverged[repos[0].id]?.branches.map(\.state), [.diverged(remote: 2, local: 1)])
    }

    func testRewrittenDeletedAndLocallyResetBranches() async throws {
        let f = try await GitFixture.make()
        _ = try await f.commit(at: f.source, file: "second.txt", content: "2\n", message: "second")
        _ = try await f.git(f.source).checked(["branch", "develop"])
        let (project, peer, repos) = try await f.handedOffProject(extra: ["前端 仓库", "工具 仓库"], branches: ["refs/heads/develop", "refs/heads/main"])
        _ = try await f.git(f.source).checked(["branch", "-D", "develop"])
        _ = try await f.git(f.source).checked(["reset", "--hard", "HEAD~1"])
        _ = try await f.commit(at: f.source, file: "other.txt", content: "other\n")
        let clone = f.root.appendingPathComponent("改写 克隆")
        let remote1 = try await f.bRemote(repos[1])
        _ = try await f.git(f.root).checked(["clone", "--no-local", "--", remote1.path, clone.path])
        let git = f.git(clone, author: f.bAuthor, committer: f.bAuthor)
        _ = try await git.checked(["commit", "--amend", "--no-gpg-sign", "-m", "rewritten on B"])
        _ = try await git.checked(["push", "--force", "--", remote1.path, "HEAD:refs/heads/main"])
        let remote2 = try await f.bRemote(repos[2])
        _ = try await f.git(remote2).checked(["update-ref", "-d", "refs/heads/main"])
        let byID = try await status(f, project, peer)
        let first = Dictionary(uniqueKeysWithValues: (byID[repos[0].id]?.branches ?? []).map { ($0.sourceRef, $0.state) })
        XCTAssertEqual(first["refs/heads/develop"], .localDeleted)
        XCTAssertEqual(first["refs/heads/main"], .localRewritten)
        XCTAssertEqual(byID[repos[1].id]?.branches.map(\.state), [.remoteRewritten])
        XCTAssertEqual(byID[repos[2].id]?.branches.map(\.state), [.remoteDeleted])
    }

    func testUnreachableRemoteOnlyAffectsItsRepository() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject(extra: ["前端 仓库"])
        let remote = try await f.bRemote(repos[1])
        try FileManager.default.moveItem(at: remote, to: f.root.appendingPathComponent("moved.git"))
        let byID = try await status(f, project, peer)
        XCTAssertNotNil(byID[repos[1].id]?.connectionError)
        if case .error = byID[repos[1].id]?.branches.first?.state {} else { XCTFail("连接失败的仓库分支应为 .error") }
        XCTAssertEqual(byID[repos[0].id]?.branches.map(\.state), [.synced])
    }

    func testIgnoredAndStoppedBranchesAreNotCounted() async throws {
        let f = try await GitFixture.make()
        _ = try await f.git(f.source).checked(["branch", "develop"])
        let (project, peer, repos) = try await f.handedOffProject(branches: ["refs/heads/develop", "refs/heads/main"])
        try await f.collaboratorCommit(repos[0], branch: "feature", file: "f.txt", content: "f\n")
        var draft = try await f.engine.handoffDraft(repositoryID: repos[0].id, peerID: peer.id)
        draft.ignoredRemoteBranches = ["refs/heads/feature"]
        let defaults = try await f.engine.handoffDefaults(scope: .project(project.id), peerID: peer.id)
        _ = try await f.engine.saveHandoff(scope: .project(project.id), peerID: peer.id, defaults: defaults, repositories: [draft])
        let targets = try await f.engine.store.targets(repositoryID: repos[0].id)
        var develop = try XCTUnwrap(targets.first { $0.sourceRef == "refs/heads/develop" })
        develop.enabled = false
        _ = try await f.engine.saveTargets([develop])
        try await f.collaboratorCommit(repos[0], branch: "develop", file: "d.txt", content: "d\n")
        let byID = try await status(f, project, peer)
        XCTAssertEqual(byID[repos[0].id]?.newRemoteBranches, [])
        XCTAssertEqual(byID[repos[0].id]?.branches.map(\.sourceRef), ["refs/heads/main"])
        XCTAssertEqual(byID[repos[0].id]?.hasIncoming, false)
    }

    func testNotHandedOffRepositoryReportsLocalStateOnly() async throws {
        let f = try await GitFixture.make()
        let project = try await f.engine.saveProject(ProjectRecord(name: "未交接"), repositoryIDs: [f.repository.id])
        let peer = try await f.makePeer()
        try FileSystem.write(Data("x\n".utf8), to: f.source.appendingPathComponent("untracked.txt"))
        let byID = try await status(f, project, peer)
        let repo = try XCTUnwrap(byID[f.repository.id])
        XCTAssertNil(repo.groupID); XCTAssertTrue(repo.branches.isEmpty)
        XCTAssertEqual(repo.currentBranch, "refs/heads/main")
        XCTAssertTrue(repo.issues.contains { $0.file == "untracked.txt" }, "\(repo.issues)")
    }

    func testSameNameBranchOnBothSidesIsIncoming() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject()
        var draft = try await f.engine.handoffDraft(repositoryID: repos[0].id, peerID: peer.id)
        draft.branchMode = .all
        let defaults = try await f.engine.handoffDefaults(scope: .project(project.id), peerID: peer.id)
        _ = try await f.engine.saveHandoff(scope: .project(project.id), peerID: peer.id, defaults: defaults, repositories: [draft])
        _ = try await f.git(f.source).checked(["switch", "-c", "feature"])
        _ = try await f.commit(at: f.source, file: "a-feature.txt", content: "a\n")
        _ = try await f.git(f.source).checked(["switch", "main"])
        try await f.collaboratorCommit(repos[0], branch: "feature", file: "b-feature.txt", content: "b\n")
        let all = try await status(f, project, peer)
        let repo = try XCTUnwrap(all[repos[0].id])
        XCTAssertEqual(repo.newRemoteBranches, ["refs/heads/feature"])
        XCTAssertEqual(repo.newLocalBranches, [])
        XCTAssertFalse(repo.branches.contains { $0.sourceRef == "refs/heads/feature" })
    }

    func testDetachedHeadStatus() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject()
        try await f.collaboratorCommit(repos[0], file: "b.txt", content: "b\n")
        _ = try await f.git(f.source).checked(["switch", "--detach"])
        let all = try await status(f, project, peer)
        let repo = try XCTUnwrap(all[repos[0].id])
        XCTAssertNil(repo.currentBranch)
        XCTAssertTrue(repo.issues.isEmpty, "\(repo.issues)")
        XCTAssertEqual(repo.branches.map(\.state), [.remoteAhead(1)])
    }
}
