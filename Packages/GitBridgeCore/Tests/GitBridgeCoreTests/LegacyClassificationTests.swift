import XCTest
@testable import GitBridgeCore

final class LegacyClassificationTests: XCTestCase, @unchecked Sendable {
    private func state(_ f: GitFixture, _ target: PublishTarget) async throws -> Data {
        var data = try Codec.encode(try await f.engine.store.targets())
        data.append(try Codec.encode(try await f.engine.store.epochs(targetID: target.id).sorted { $0.id.uuidString < $1.id.uuidString }))
        data.append(try Codec.encode(try await f.engine.store.checkpoint(target.id)))
        data.append(try Codec.encode(try await f.engine.store.mappings(epochID: target.epochID)))
        return data
    }

    func testUnboundGroupsListOnlyEnabledUnclaimedGroups() async throws {
        let f = try await GitFixture.make()
        let legacy = try await f.target()
        _ = try await f.publish(legacy)
        _ = try await f.engine.saveTarget(PublishTarget(repositoryID: f.repository.id, name: "停用", url: f.remoteB.path, enabled: false, rules: legacy.rules))
        var groups = try await f.engine.unboundTargetGroups()
        XCTAssertEqual(groups.map(\.groupID), [legacy.presentationID])
        let checkpoint = try await f.engine.store.checkpoint(legacy.id)
        XCTAssertEqual(groups.first?.lastSynced, checkpoint?.updated)
        XCTAssertEqual(groups.first?.enabledBranches, ["refs/heads/main"])
        let peer = try await f.makePeer()
        try await f.engine.bindTargetGroup(groupID: legacy.presentationID, to: peer.id)
        groups = try await f.engine.unboundTargetGroups()
        XCTAssertTrue(groups.isEmpty)
    }

    func testBindTargetGroupWritesOnlyTheBinding() async throws {
        let f = try await GitFixture.make()
        let legacy = try await f.target()
        _ = try await f.publish(legacy)
        let before = try await state(f, legacy)
        let peer = try await f.makePeer()
        try await f.engine.bindTargetGroup(groupID: legacy.presentationID, to: peer.id)
        let after = try await state(f, legacy)
        XCTAssertEqual(after, before, "归类只写绑定")
        let bound = try await f.engine.peer(peer.id)
        let binding = try XCTUnwrap(bound.binding(for: f.repository.id))
        XCTAssertFalse(binding.urlFollowsDefault || binding.identityFollowsDefault || binding.sshFollowsDefault)
        XCTAssertEqual(binding.restore, .explicit(author: legacy.rules.importAuthor, committer: legacy.rules.importCommitter))
        XCTAssertEqual(binding.branchMode, .selected)

        let other = try await f.makePeer(name: "C 电脑")
        do { try await f.engine.bindTargetGroup(groupID: legacy.presentationID, to: other.id); XCTFail("一个组只能属于一台电脑") } catch BridgeError.invalid(_) { }
        let second = try await f.engine.saveTarget(PublishTarget(repositoryID: f.repository.id, name: "第二组", url: f.remoteB.path, rules: legacy.rules))
        do { try await f.engine.bindTargetGroup(groupID: second.presentationID, to: peer.id); XCTFail("同一电脑同一仓库只能有一个组") } catch BridgeError.invalid(_) { }

        let draft = try await f.engine.handoffDraft(repositoryID: f.repository.id, peerID: peer.id)
        XCTAssertEqual(draft.url, legacy.url)
        XCTAssertEqual(draft.exportRules, HandoffExportRules(legacy.rules))
        let scope = try await f.engine.handoffScope(of: f.repository.id)
        let defaults = try await f.engine.handoffDefaults(scope: scope, peerID: peer.id)
        _ = try await f.engine.saveHandoff(scope: scope, peerID: peer.id, defaults: defaults, repositories: [draft])
        let saved = try await f.engine.store.target(legacy.id)
        XCTAssertEqual(saved.epochID, legacy.epochID, "归类后按原值保存不 bump epoch")
        XCTAssertEqual(saved.rules, legacy.rules)
    }
}
