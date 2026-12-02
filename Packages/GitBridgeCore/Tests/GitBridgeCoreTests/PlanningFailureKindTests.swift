import XCTest
@testable import GitBridgeCore

final class PlanningFailureKindTests: XCTestCase, @unchecked Sendable {
    private let b = Identity(name: "Computer B Dev", email: "b@remote.test")

    private func published() async throws -> (GitFixture, PublishTarget) {
        let f = try await GitFixture.make()
        _ = try await f.commit(at: f.source, file: "second.txt", content: "2\n", message: "second")
        let target = try await f.target()
        _ = try await f.publish(target)
        return (f, target)
    }

    private func failure(_ f: GitFixture) async throws -> PlanningFailure {
        let batch = try await f.engine.preparePublish(repositoryIDs: [f.repository.id])
        XCTAssertTrue(batch.plans.isEmpty)
        return try XCTUnwrap(batch.failures.first)
    }

    func testDivergedRemoteIsRemoteAhead() async throws {
        let (f, _) = try await published()
        let collaborator = try await f.collaborator()
        _ = try await f.commit(at: collaborator, file: "b.txt", content: "b\n", author: b, committer: b)
        try await f.pushCollaborator(collaborator)
        _ = try await f.commit(at: f.source, file: "a.txt", content: "a\n")
        let failure = try await failure(f)
        XCTAssertEqual(failure.kind, .remoteAhead)
        XCTAssertEqual(failure.canReplaceHistory, true)
    }

    func testLocalResetIsLocalHistoryChanged() async throws {
        let (f, _) = try await published()
        _ = try await f.git(f.source).checked(["reset", "--hard", "HEAD~1"])
        _ = try await f.commit(at: f.source, file: "other.txt", content: "other\n")
        let failure = try await failure(f)
        XCTAssertEqual(failure.kind, .localHistoryChanged)
    }

    func testRemoteForcePushIsRemoteHistoryChanged() async throws {
        let (f, _) = try await published()
        let collaborator = try await f.collaborator()
        let git = f.git(collaborator, author: b, committer: b)
        _ = try await git.checked(["commit", "--amend", "--no-gpg-sign", "-m", "rewritten on B"])
        _ = try await git.checked(["push", "--force", "--", f.remoteA.path, "HEAD:refs/heads/main"])
        let failure = try await failure(f)
        XCTAssertEqual(failure.kind, .remoteHistoryChanged)
    }

    func testUnreadableRemoteIsAuthentication() async throws {
        let (f, _) = try await published()
        _ = try await f.commit(at: f.source, file: "a.txt", content: "a\n")
        try FileManager.default.moveItem(at: f.remoteA, to: f.root.appendingPathComponent("moved.git"))
        let failure = try await failure(f)
        XCTAssertEqual(failure.kind, .authentication)
    }

    func testKindIsOmittedFromJSONWhenNil() throws {
        let failure = PlanningFailure(id: UUID(), targetID: UUID(), targetName: "t", reason: "r")
        XCTAssertFalse(String(decoding: try Codec.encode(failure), as: UTF8.self).contains("\"kind\""))
        let legacy = #"{"id":"\#(UUID().uuidString)","targetID":"\#(UUID().uuidString)","targetName":"t","reason":"r"}"#
        XCTAssertNil(try Codec.decode(PlanningFailure.self, Data(legacy.utf8)).kind)
    }
}
