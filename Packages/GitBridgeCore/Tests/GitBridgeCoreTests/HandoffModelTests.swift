import XCTest
@testable import GitBridgeCore

final class HandoffModelTests: XCTestCase, @unchecked Sendable {
    private let l = Identity(name: "本机 Author", email: "author@local.test")
    private let c = Identity(name: "本机 Committer", email: "committer@local.test")
    private let bDev = Identity(name: "B Dev", email: "dev@b.test")
    private let x = Identity(name: "X", email: "x@a.test")

    private func repository(author: Identity? = nil, committer: Identity? = nil) -> RepositoryRecord {
        RepositoryRecord(path: "/tmp/r", gitDirectory: "/tmp/r/.git", commonDirectory: "/tmp/r/.git", sourceRef: "refs/heads/main", localAuthor: author, localCommitter: committer)
    }
    private func settings(_ restore: RestoreMode = .localDefault, template: String = "/tmp/B/{repoName}.git") -> HandoffSettings {
        HandoffSettings(author: bDev, restore: restore, urlTemplate: template)
    }

    func testDerivedUUIDMatchesDiscoveryIDsAndIsVersion5() {
        let g = UUID()
        XCTAssertEqual(Codec.derivedUUID("remote-branch-discovery:\(g.uuidString)"), BridgeEngine.remoteBranchDiscoveryPlanID(g))
        XCTAssertEqual(Array(Codec.derivedUUID("x").uuidString)[14], "5")
        XCTAssertNotEqual(Codec.derivedUUID("a"), Codec.derivedUUID("b"))
    }

    func testRestoreModesExpandToImportRules() throws {
        let repo = repository(author: l, committer: c)
        let draft = HandoffRepositoryDraft(repositoryID: repo.id)
        var rules = try HandoffRules.make(defaults: settings(.localDefault), draft: draft, repository: repo)
        XCTAssertEqual(rules.author, .unify(bDev)); XCTAssertEqual(rules.committer, .unify(bDev)); XCTAssertEqual(rules.coAuthors, .preserve)
        XCTAssertEqual(rules.importAuthor, .unify(l)); XCTAssertEqual(rules.importCommitter, .unify(c)); XCTAssertEqual(rules.importCoAuthors, .preserve)
        rules = try HandoffRules.make(defaults: settings(.preserve), draft: draft, repository: repo)
        XCTAssertEqual(rules.importAuthor, .preserve); XCTAssertEqual(rules.importCommitter, .preserve)
        rules = try HandoffRules.make(defaults: settings(.identity(x)), draft: draft, repository: repo)
        XCTAssertEqual(rules.importAuthor, .unify(x)); XCTAssertEqual(rules.importCommitter, .unify(x))
        rules = try HandoffRules.make(defaults: settings(.explicit(author: .unify(x), committer: .preserve)), draft: draft, repository: repo)
        XCTAssertEqual(rules.importAuthor, .unify(x)); XCTAssertEqual(rules.importCommitter, .preserve)
        var withCommitter = settings(); withCommitter.committer = x
        rules = try HandoffRules.make(defaults: withCommitter, draft: draft, repository: repo)
        XCTAssertEqual(rules.committer, .unify(x))

        let p = Identity(name: "P", email: "p@a.test"), q = Identity(name: "Q", email: "q@b.test")
        var mapped = draft
        mapped.exportRules = HandoffExportRules(author: .mapping([IdentityReplacement(from: p, to: q)]), committer: .mapping([IdentityReplacement(from: p, to: q)]))
        mapped.restore = .reverseMapping
        rules = try HandoffRules.make(defaults: settings(), draft: mapped, repository: repo)
        XCTAssertEqual(rules.importAuthor, .mapping([IdentityReplacement(from: q, to: p)]))
        XCTAssertEqual(rules.author, .mapping([IdentityReplacement(from: p, to: q)]))

        var unifyReverse = draft; unifyReverse.restore = .reverseMapping
        XCTAssertThrowsError(try HandoffRules.make(defaults: settings(), draft: unifyReverse, repository: repo))
        var ambiguous = mapped
        ambiguous.exportRules = HandoffExportRules(author: .mapping([IdentityReplacement(from: p, to: q), IdentityReplacement(from: x, to: q)]), committer: .preserve)
        XCTAssertThrowsError(try HandoffRules.make(defaults: settings(), draft: ambiguous, repository: repo))
        XCTAssertThrowsError(try HandoffRules.make(defaults: settings(.localDefault), draft: draft, repository: repository())) { error in
            XCTAssertTrue(error.localizedDescription.contains("r"), "错误需写出仓库名")
        }
    }

    func testSettingsValidation() throws {
        XCTAssertNoThrow(try settings().validate())
        XCTAssertNoThrow(try settings(template: "").validate())
        XCTAssertNil(settings(template: "").expandURL(repositoryName: "r"))
        XCTAssertEqual(settings().expandURL(repositoryName: "源 工作区"), "/tmp/B/源 工作区.git")
        var bad = settings(); bad.author = Identity(name: "", email: "")
        XCTAssertThrowsError(try bad.validate())
        XCTAssertThrowsError(try settings(.reverseMapping).validate())
        XCTAssertThrowsError(try settings(template: "ext::sh {repoName}").validate())
        XCTAssertThrowsError(try settings(template: "relative/{repoName}").validate())
        var fixed = settings(); fixed.ssh = SSHProfile(mode: .fixed)
        XCTAssertThrowsError(try fixed.validate())
    }

    func testPeerNamesAreUniqueAndBindingsArePreservedOnSave() async throws {
        let f = try await GitFixture.make()
        let peer = try await f.engine.savePeer(PeerProfile(name: " B 电脑 ", initial: settings()))
        XCTAssertEqual(peer.name, "B 电脑")
        do { _ = try await f.engine.savePeer(PeerProfile(name: "b 电脑", initial: settings())); XCTFail("重名需拒绝") } catch BridgeError.invalid(_) { }
        var stored = peer
        stored.bindings = [HandoffBinding(groupID: UUID(), repositoryID: f.repository.id)]
        try await f.engine.store.savePlan(stored, id: peer.id, kind: "peer-profile")
        var renamed = peer; renamed.name = "B 笔记本"
        let saved = try await f.engine.savePeer(renamed)
        XCTAssertEqual(saved.bindings, stored.bindings, "旧副本不得覆盖已存储的绑定")
        let names = try await f.engine.peers().map(\.name)
        XCTAssertEqual(names, ["B 笔记本"])
    }

    func testDefaultsAreCopiedFromPeerUntilSaved() async throws {
        let f = try await GitFixture.make()
        let peer = try await f.engine.savePeer(PeerProfile(name: "B 电脑", initial: settings()))
        let defaults = try await f.engine.handoffDefaults(scope: .repository(f.repository.id), peerID: peer.id)
        XCTAssertEqual(defaults.settings, peer.initial)
        XCTAssertEqual(defaults.scope, .repository(f.repository.id))
        let rows = try await f.engine.store.plans(HandoffDefaults.self, kind: "handoff-defaults")
        XCTAssertTrue(rows.isEmpty)
    }

    func testRepositoryScope() async throws {
        let f = try await GitFixture.make()
        var scope = try await f.engine.handoffScope(of: f.repository.id)
        XCTAssertEqual(scope, .repository(f.repository.id))
        var repos = try await f.engine.repositories(in: scope)
        XCTAssertEqual(repos.map(\.id), [f.repository.id])
        let project = try await f.engine.saveProject(ProjectRecord(name: "项目"), repositoryIDs: [f.repository.id])
        scope = try await f.engine.handoffScope(of: f.repository.id)
        XCTAssertEqual(scope, .project(project.id))
        repos = try await f.engine.repositories(in: .project(project.id))
        XCTAssertEqual(repos.map(\.id), [f.repository.id])
        do { _ = try await f.engine.repositories(in: .repository(f.repository.id)); XCTFail("项目内仓库不能作为单独范围") } catch BridgeError.invalid(_) { }
    }

    func testDeletePeerRefusesWhileBound() async throws {
        let f = try await GitFixture.make()
        let peer = try await f.engine.savePeer(PeerProfile(name: "B 电脑", initial: settings()))
        let defaults = HandoffDefaults(scope: .repository(f.repository.id), peerID: peer.id, settings: peer.initial)
        try await f.engine.store.savePlan(defaults, id: HandoffDefaults.planID(scope: defaults.scope, peerID: peer.id), kind: "handoff-defaults")
        var bound = peer; bound.bindings = [HandoffBinding(groupID: UUID(), repositoryID: f.repository.id)]
        try await f.engine.store.savePlan(bound, id: peer.id, kind: "peer-profile")
        do { try await f.engine.deletePeer(peer.id); XCTFail("有绑定时不能删除") } catch BridgeError.invalid(_) { }
        try await f.engine.store.savePlan(peer, id: peer.id, kind: "peer-profile")
        try await f.engine.deletePeer(peer.id)
        let peers = try await f.engine.peers()
        XCTAssertTrue(peers.isEmpty)
        let rows = try await f.engine.store.plans(HandoffDefaults.self, kind: "handoff-defaults")
        XCTAssertTrue(rows.isEmpty)
    }
}
