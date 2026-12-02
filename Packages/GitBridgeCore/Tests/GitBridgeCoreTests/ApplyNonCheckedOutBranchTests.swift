import XCTest
@testable import GitBridgeCore

final class ApplyNonCheckedOutBranchTests: XCTestCase, @unchecked Sendable {
    private let collaboratorIdentity = Identity(name: "Computer B Dev", email: "b@remote.test")

    /// `main` stays checked out; `develop` is published to remoteA and B adds a commit on it.
    /// With `localCommit`, A also commits on develop (switching back to main afterwards).
    private func developFixture(localCommit: Bool = false) async throws -> (GitFixture, PublishTarget) {
        let f = try await GitFixture.make()
        let git = f.git(f.source)
        _ = try await git.checked(["branch", "develop"])
        let develop = try await f.target(branch: "develop")
        _ = try await f.publish(develop)
        if localCommit {
            _ = try await git.checked(["switch", "develop"])
            _ = try await f.commit(at: f.source, file: "a-develop.txt", content: "from A\n", message: "A develop")
            _ = try await git.checked(["switch", "main"])
        }
        let collaborator = try await f.collaborator()
        _ = try await f.git(collaborator).checked(["switch", "develop"])
        _ = try await f.commit(at: collaborator, file: "b-develop.txt", content: "from B\n", message: "B develop",
                               author: collaboratorIdentity, committer: collaboratorIdentity)
        try await f.pushCollaborator(collaborator, branch: "develop")
        return (f, develop)
    }

    func testFastForwardsBranchThatIsNotCheckedOut() async throws {
        let (f, develop) = try await developFixture()
        let before = try await f.worktreeFingerprint(f.source)
        let plan = try await f.engine.analyzeSync(targetID: develop.id)
        XCTAssertEqual(plan.outcome, .fastForward)
        XCTAssertEqual(plan.sourceSnapshot.branch, "refs/heads/main")
        let result = try await f.engine.applySync(planID: plan.id)
        XCTAssertEqual(result.task.state, .succeeded, result.task.detail)
        let developOID = try await f.git(f.source).oid("refs/heads/develop")
        XCTAssertEqual(developOID, plan.candidateHead)
        let after = try await f.worktreeFingerprint(f.source)
        XCTAssertEqual(after, before, "HEAD、index、工作文件都不变")
        let checkpoint = try await f.engine.store.checkpoint(develop.id)
        XCTAssertEqual(checkpoint?.localHeadAtSync, plan.candidateHead)
        let author = try await f.git(f.source).text(["log", "-1", "--format=%an <%ae>", "refs/heads/develop"])
        XCTAssertEqual(author, f.localAuthor.display)
    }

    func testAppliesMergeCandidateToBranchThatIsNotCheckedOut() async throws {
        let (f, develop) = try await developFixture(localCommit: true)
        let localTip = try await f.git(f.source).oid("refs/heads/develop")
        let before = try await f.worktreeFingerprint(f.source)
        let plan = try await f.engine.analyzeSync(targetID: develop.id)
        XCTAssertEqual(plan.outcome, .mergeReady)
        let result = try await f.engine.applySync(planID: plan.id)
        XCTAssertEqual(result.task.state, .succeeded, result.task.detail)
        let tip = try await f.git(f.source).oid("refs/heads/develop")
        XCTAssertEqual(tip, plan.candidateHead)
        let parents = try await f.git(f.source).text(["rev-list", "--parents", "-n", "1", "refs/heads/develop"]).split(separator: " ").dropFirst().map(String.init)
        XCTAssertEqual(parents, [localTip, plan.restoredHead].compactMap { $0 })
        let after = try await f.worktreeFingerprint(f.source)
        XCTAssertEqual(after, before)
    }

    func testBlocksWhenBranchIsCheckedOutInLinkedWorktree() async throws {
        let (f, develop) = try await developFixture()
        let plan = try await f.engine.analyzeSync(targetID: develop.id)
        let before = try await f.git(f.source).oid("refs/heads/develop")
        _ = try await f.git(f.source).checked(["worktree", "add", f.root.appendingPathComponent("linked wt").path, "develop"])
        do {
            _ = try await f.engine.applySync(planID: plan.id)
            XCTFail("被 linked worktree 检出的分支不得更新")
        } catch BridgeError.blocked(let issues) {
            XCTAssertTrue(issues.first?.reason.contains("develop") == true, "\(issues)")
        }
        let after = try await f.git(f.source).oid("refs/heads/develop")
        XCTAssertEqual(after, before)
        let recoveries = try await f.engine.store.plans(RecoveryRecord.self, kind: "recovery")
        XCTAssertTrue(recoveries.isEmpty)
    }

    func testRejectsWhenBranchMovedAfterPlanning() async throws {
        let (f, develop) = try await developFixture()
        let plan = try await f.engine.analyzeSync(targetID: develop.id)
        let git = f.git(f.source)
        let tree = try await git.text(["rev-parse", "refs/heads/develop^{tree}"])
        let moved = try await git.text(["commit-tree", tree, "-p", "refs/heads/develop", "-m", "moved elsewhere"])
        _ = try await git.checked(["update-ref", "refs/heads/develop", moved])
        let before = try await f.worktreeFingerprint(f.source)
        do {
            _ = try await f.engine.applySync(planID: plan.id)
            XCTFail("计划后分支被移动必须拒绝")
        } catch BridgeError.stale(_) { }
        let developOID = try await git.oid("refs/heads/develop")
        XCTAssertEqual(developOID, moved)
        let after = try await f.worktreeFingerprint(f.source)
        XCTAssertEqual(after, before)
    }
}
