import XCTest
@testable import GitBridgeCore

final class PublishSelectionTests: XCTestCase, @unchecked Sendable {
    private func twoRepositoryBatch(_ f: GitFixture) async throws -> (repos: [RepositoryRecord], publish: PublishBatch) {
        let (project, peer, repos) = try await f.handedOffProject(extra: ["前端 仓库"])
        _ = try await f.commit(at: f.source, file: "a.txt", content: "a\n")
        _ = try await f.commit(at: URL(fileURLWithPath: repos[1].path), file: "b.txt", content: "b\n")
        let send = try await f.engine.prepareSend(scope: .project(project.id), peerID: peer.id)
        return (repos, try XCTUnwrap(send.publish))
    }

    private func plan(_ publish: PublishBatch, _ repository: RepositoryRecord) throws -> PublishPlan {
        try XCTUnwrap(publish.plans.first { $0.target.repositoryID == repository.id })
    }

    func testOnlyExecutesSelectedTargetsAndLeavesOthersPrepared() async throws {
        let f = try await GitFixture.make()
        let (repos, publish) = try await twoRepositoryBatch(f)
        let first = try plan(publish, repos[0]), second = try plan(publish, repos[1])
        let remote = try await f.bRemote(repos[1])
        let before = try await f.git(remote).oid("refs/heads/main")
        let tasks = try await f.engine.executePublish(publish, only: [first.target.id])
        XCTAssertEqual(tasks.map(\.state), [.succeeded], "\(tasks.map(\.detail))")
        let after = try await f.git(remote).oid("refs/heads/main")
        XCTAssertEqual(after, before)
        let pending = try await f.engine.store.task(second.id).state
        XCTAssertEqual(pending, .prepared)
        let rest = try await f.engine.executePublish(publish, only: [second.target.id])
        XCTAssertEqual(rest.map(\.state), [.succeeded], "\(rest.map(\.detail))")
        let pushed = try await f.git(remote).oid("refs/heads/main")
        XCTAssertEqual(pushed, second.rewrite.head)
    }

    func testOnlyRejectsEmptyOrForeignSelection() async throws {
        let f = try await GitFixture.make()
        let (repos, publish) = try await twoRepositoryBatch(f)
        var heads: [String?] = []
        for repository in repos { heads.append(try await f.git(try await f.bRemote(repository)).oid("refs/heads/main")) }
        for selection in [Set<UUID>(), [UUID()]] {
            do { _ = try await f.engine.executePublish(publish, only: selection); XCTFail("未知或空的选择必须拒绝") } catch BridgeError.invalid(_) { }
        }
        var after: [String?] = []
        for repository in repos { after.append(try await f.git(try await f.bRemote(repository)).oid("refs/heads/main")) }
        XCTAssertEqual(after, heads)
    }

    func testUnselectedMigrationNeedsNoApproval() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject(extra: ["前端 仓库"])
        try await f.collaboratorCommit(repos[0], file: "b.txt", content: "b\n")
        _ = try await f.commit(at: f.source, file: "a.txt", content: "a\n")
        _ = try await f.commit(at: URL(fileURLWithPath: repos[1].path), file: "c.txt", content: "c\n")
        let firstTry = try await f.engine.prepareSend(scope: .project(project.id), peerID: peer.id)
        let diverged = try XCTUnwrap(firstTry.publish?.failures.first)
        let send = try await f.engine.prepareSend(scope: .project(project.id), peerID: peer.id, replacementTargetIDs: [diverged.targetID])
        let publish = try XCTUnwrap(send.publish)
        let migration = try plan(publish, repos[0]), append = try plan(publish, repos[1])
        XCTAssertEqual(migration.mode, .migration)
        let tasks = try await f.engine.executePublish(publish, only: [append.target.id])
        XCTAssertEqual(tasks.map(\.state), [.succeeded], "\(tasks.map(\.detail))")
        do { _ = try await f.engine.executePublish(publish, only: [migration.target.id]); XCTFail("覆盖历史仍需逐分支批准") } catch BridgeError.invalid(_) { }
    }

    func testDiscardPreparedPublish() async throws {
        let f = try await GitFixture.make()
        let (repos, publish) = try await twoRepositoryBatch(f)
        let first = try plan(publish, repos[0]), second = try plan(publish, repos[1])
        _ = try await f.engine.executePublish(publish, only: [first.target.id])
        try await f.engine.discardPreparedPublish(taskID: second.id)
        let discarded = try await f.engine.store.task(second.id)
        XCTAssertEqual(discarded.state, .cancelled)
        XCTAssertEqual(discarded.detail, "已丢弃未执行的推送计划")
        do { try await f.engine.discardPreparedPublish(taskID: first.id); XCTFail("已执行的任务不能丢弃") } catch BridgeError.invalid(_) { }
    }
}
