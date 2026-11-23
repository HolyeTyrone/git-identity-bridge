import XCTest
@testable import GitBridgeCore

final class RemoteManagementTests: XCTestCase, @unchecked Sendable {
    func testMultipleFetchAndPushURLsChangeOnlyViaIndependentPlan() async throws {
        let f = try await GitFixture.make()
        let git = f.git(f.source)
        _ = try await git.checked(["remote", "add", "origin", f.remoteA.path])
        _ = try await git.checked(["config", "--add", "remote.origin.url", f.remoteB.path])
        _ = try await git.checked(["config", "--add", "remote.origin.pushurl", f.remoteB.path])
        _ = try await git.checked(["config", "--add", "remote.origin.pushurl", f.remoteA.path])
        let inspection = try await f.engine.inspect(f.repository.id)
        XCTAssertEqual(inspection.remotes[0].fetchConfigured, [f.remoteA.path, f.remoteB.path])
        XCTAssertEqual(inspection.remotes[0].pushConfigured, [f.remoteB.path, f.remoteA.path])
        let beforeHead = try await git.oid("HEAD")
        let plan = try await f.engine.prepareRemoteEdit(repositoryID: f.repository.id, remoteName: "origin", fetchURLs: [f.remoteB.path, f.remoteA.path], pushURLs: [f.remoteA.path, f.remoteB.path])
        let unchanged = try await git.text(["config", "--get-all", "remote.origin.url"]); XCTAssertEqual(unchanged, [f.remoteA.path, f.remoteB.path].joined(separator: "\n"))
        let result = try await f.engine.applyRemoteEdit(planID: plan.id); XCTAssertEqual(result.state, .succeeded, result.detail)
        let after = try await f.engine.inspect(f.repository.id)
        XCTAssertEqual(after.remotes[0].fetchConfigured, plan.newFetchURLs); XCTAssertEqual(after.remotes[0].pushConfigured, plan.newPushURLs)
        XCTAssertEqual(after.snapshot.head, beforeHead); XCTAssertEqual(after.author, f.localAuthor); XCTAssertEqual(after.committer, f.localCommitter)
        let remoteHead = try await f.git(f.remoteA).oid("refs/heads/main"); XCTAssertNil(remoteHead)
    }
    func testSourceHooksNotExecutedByScanPublishOrApply() async throws {
        let f = try await GitFixture.make(), target = try await f.target()
        let marker = f.source.appendingPathComponent("HOOK_EXECUTED")
        let hook = f.source.appendingPathComponent(".git/hooks/post-merge")
        try FileSystem.write(Data("#!/bin/sh\ntouch HOOK_EXECUTED\n".utf8), to: hook)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hook.path)
        _ = try await f.publish(target)
        let other = try await f.collaborator(); _ = try await f.commit(at: other, file: "incoming.txt", content: "new\n"); try await f.pushCollaborator(other)
        let plan = try await f.engine.analyzeSync(targetID: target.id)
        let applied = try await f.engine.applySync(planID: plan.id); XCTAssertEqual(applied.task.state, .succeeded, applied.task.detail)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: hook.path))
    }
}
