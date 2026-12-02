import XCTest
@testable import GitBridgeCore

final class HandoffConfigurationTests: XCTestCase, @unchecked Sendable {
    func testSaveHandoffLandsOneGroupPerRepositoryWithExpandedRules() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject(extra: ["前端 仓库"], publish: false)
        for repo in repos {
            let targets = try await f.engine.store.targets(repositoryID: repo.id)
            XCTAssertEqual(targets.count, 1)
            let t = try XCTUnwrap(targets.first)
            let remote = try await f.bRemote(repo)
            XCTAssertEqual(t.url, remote.path)
            XCTAssertEqual(t.rules.author, .unify(f.bAuthor)); XCTAssertEqual(t.rules.committer, .unify(f.bAuthor))
            XCTAssertEqual(t.rules.importAuthor, .unify(f.localAuthor)); XCTAssertEqual(t.rules.importCommitter, .unify(f.localCommitter))
            XCTAssertEqual(t.name, peer.name); XCTAssertTrue(t.enabled)
            let binding = try XCTUnwrap(peer.binding(for: repo.id))
            XCTAssertEqual(binding.groupID, t.groupID)
            XCTAssertTrue(binding.urlFollowsDefault && binding.identityFollowsDefault && binding.sshFollowsDefault)
            XCTAssertNil(binding.restore)
        }
        let scopes = try await f.engine.store.plans(HandoffDefaults.self, kind: "handoff-defaults").map(\.scope)
        XCTAssertEqual(scopes, [.project(project.id)])
    }

    func testConflictingDestinationsWriteNothing() async throws {
        let f = try await GitFixture.make()
        let second = try await f.addSource("前端 仓库")
        let project = try await f.engine.saveProject(ProjectRecord(name: "P"), repositoryIDs: [f.repository.id, second.id])
        let shared = try await f.bRemote(f.repository)
        let peer = try await f.makePeer()
        let defaults = try await f.engine.handoffDefaults(scope: .project(project.id), peerID: peer.id)
        let drafts = [f.repository.id, second.id].map { HandoffRepositoryDraft(repositoryID: $0, selectedBranches: ["refs/heads/main"], url: shared.path) }
        do {
            _ = try await f.engine.saveHandoff(scope: .project(project.id), peerID: peer.id, defaults: defaults, repositories: drafts)
            XCTFail("同一地址与分支不能交给两个仓库")
        } catch BridgeError.invalid(_) { }
        let targets = try await f.engine.store.targets()
        XCTAssertTrue(targets.isEmpty)
        let stored = try await f.engine.peer(peer.id)
        XCTAssertTrue(stored.bindings.isEmpty)
        let rows = try await f.engine.store.plans(HandoffDefaults.self, kind: "handoff-defaults")
        XCTAssertTrue(rows.isEmpty)

        _ = try await f.engine.saveTarget(PublishTarget(repositoryID: second.id, name: "旧目标", url: shared.path,
                                                        rules: IdentityRules(author: .preserve, committer: .preserve, importAuthor: .preserve, importCommitter: .preserve)))
        let single = [HandoffRepositoryDraft(repositoryID: f.repository.id, selectedBranches: ["refs/heads/main"], url: shared.path),
                      HandoffRepositoryDraft(repositoryID: second.id, participates: false)]
        do {
            _ = try await f.engine.saveHandoff(scope: .project(project.id), peerID: peer.id, defaults: defaults, repositories: single)
            XCTFail("与已有启用目标冲突")
        } catch BridgeError.invalid(_) { }
    }

    func testBranchModesAndRenames() async throws {
        let f = try await GitFixture.make()
        _ = try await f.git(f.source).checked(["branch", "develop"])
        try await f.bRemote(f.repository)
        let peer = try await f.makePeer()
        let scope = HandoffScope.repository(f.repository.id)
        let defaults = try await f.engine.handoffDefaults(scope: scope, peerID: peer.id)
        var draft = HandoffRepositoryDraft(repositoryID: f.repository.id, branchMode: .all, remoteBranchNames: ["refs/heads/develop": "refs/heads/dev"])
        _ = try await f.engine.saveHandoff(scope: scope, peerID: peer.id, defaults: defaults, repositories: [draft])
        var targets = try await f.engine.store.targets(repositoryID: f.repository.id)
        XCTAssertEqual(Set(targets.filter(\.enabled).map(\.sourceRef)), ["refs/heads/main", "refs/heads/develop"])
        let develop = try XCTUnwrap(targets.first { $0.sourceRef == "refs/heads/develop" })
        XCTAssertEqual(develop.targetRef, "refs/heads/dev")
        draft.branchMode = .selected; draft.selectedBranches = ["refs/heads/main"]
        _ = try await f.engine.saveHandoff(scope: scope, peerID: peer.id, defaults: defaults, repositories: [draft])
        targets = try await f.engine.store.targets(repositoryID: f.repository.id)
        let disabled = try XCTUnwrap(targets.first { $0.id == develop.id })
        XCTAssertFalse(disabled.enabled); XCTAssertEqual(disabled.epochID, develop.epochID)
        draft.selectedBranches = ["refs/heads/missing"]
        do {
            _ = try await f.engine.saveHandoff(scope: scope, peerID: peer.id, defaults: defaults, repositories: [draft])
            XCTFail("不存在的分支不能选择")
        } catch BridgeError.invalid(_) { }
    }

    func testUnchangedSaveKeepsEpochsAndReportsMigrations() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject(extra: ["前端 仓库"])
        let scope = HandoffScope.project(project.id)
        let before = try await f.engine.store.targets()
        var defaults = try await f.engine.handoffDefaults(scope: scope, peerID: peer.id)
        var drafts: [HandoffRepositoryDraft] = []
        for repo in repos { drafts.append(try await f.engine.handoffDraft(repositoryID: repo.id, peerID: peer.id)) }
        var result = try await f.engine.saveHandoff(scope: scope, peerID: peer.id, defaults: defaults, repositories: drafts)
        XCTAssertTrue(result.migrationRepositoryIDs.isEmpty)
        let same = try await f.engine.store.targets()
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: same.map { ($0.id, $0.epochID) }), Dictionary(uniqueKeysWithValues: before.map { ($0.id, $0.epochID) }))
        defaults.settings.author = Identity(name: "B Other", email: "other@b.test")
        result = try await f.engine.saveHandoff(scope: scope, peerID: peer.id, defaults: defaults, repositories: drafts)
        XCTAssertEqual(Set(result.migrationRepositoryIDs), Set(repos.map(\.id)))
        let after = try await f.engine.store.targets()
        XCTAssertTrue(after.allSatisfy { t in before.first { $0.id == t.id }?.epochID != t.epochID })
    }

    func testOverridesAreKeptWhenDefaultsChange() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject(extra: ["前端 仓库"], publish: false)
        let scope = HandoffScope.project(project.id)
        var defaults = try await f.engine.handoffDefaults(scope: scope, peerID: peer.id)
        let first = try await f.engine.handoffDraft(repositoryID: repos[0].id, peerID: peer.id)
        var second = try await f.engine.handoffDraft(repositoryID: repos[1].id, peerID: peer.id)
        let custom = Identity(name: "Mobile", email: "mobile@client.test")
        second.exportRules = HandoffExportRules(author: .unify(custom), committer: .unify(custom))
        defaults.settings.author = Identity(name: "B Other", email: "other@b.test")
        _ = try await f.engine.saveHandoff(scope: scope, peerID: peer.id, defaults: defaults, repositories: [first, second])
        let t1 = try await f.engine.store.targets(repositoryID: repos[0].id)[0]
        let t2 = try await f.engine.store.targets(repositoryID: repos[1].id)[0]
        XCTAssertEqual(t1.rules.author, .unify(defaults.settings.author)); XCTAssertEqual(t2.rules.author, .unify(custom))
        let saved = try await f.engine.peer(peer.id)
        XCTAssertEqual(saved.binding(for: repos[0].id)?.identityFollowsDefault, true)
        XCTAssertEqual(saved.binding(for: repos[1].id)?.identityFollowsDefault, false)
    }

    func testNonParticipatingRepositoryDisablesItsTargetsButKeepsBaseline() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject()
        let target = try await f.engine.store.targets(repositoryID: repos[0].id)[0]
        let checkpoint = try await f.engine.store.checkpoint(target.id)
        let maps = try await f.engine.store.mappings(epochID: target.epochID)
        let defaults = try await f.engine.handoffDefaults(scope: .project(project.id), peerID: peer.id)
        _ = try await f.engine.saveHandoff(scope: .project(project.id), peerID: peer.id, defaults: defaults,
                                           repositories: [HandoffRepositoryDraft(repositoryID: repos[0].id, participates: false)])
        let after = try await f.engine.store.target(target.id)
        XCTAssertFalse(after.enabled); XCTAssertEqual(after.epochID, target.epochID)
        let checkpointAfter = try await f.engine.store.checkpoint(target.id)
        XCTAssertEqual(checkpointAfter, checkpoint)
        let mapsAfter = try await f.engine.store.mappings(epochID: target.epochID)
        XCTAssertEqual(try Codec.encode(mapsAfter), try Codec.encode(maps))
        let binding = try await f.engine.peer(peer.id).binding(for: repos[0].id)
        XCTAssertNotNil(binding)
    }

    func testTemplateExpansionWithSpacesAndInvalidURLs() async throws {
        let f = try await GitFixture.make()
        let (project, _, repos) = try await f.handedOffProject(publish: false)
        let target = try await f.engine.store.targets(repositoryID: repos[0].id)[0]
        XCTAssertTrue(target.url.hasSuffix("/B/源 工作区.git"), target.url)
        let other = try await f.engine.savePeer(PeerProfile(name: "C 电脑", initial: HandoffSettings(author: f.bAuthor, urlTemplate: "https://b.example/team/{repoName}.git")))
        let defaults = try await f.engine.handoffDefaults(scope: .project(project.id), peerID: other.id)
        do {
            _ = try await f.engine.saveHandoff(scope: .project(project.id), peerID: other.id, defaults: defaults,
                                               repositories: [HandoffRepositoryDraft(repositoryID: repos[0].id, selectedBranches: ["refs/heads/main"])])
            XCTFail("含空格的 HTTPS 地址需在保存时拒绝")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("源 工作区"), error.localizedDescription)
        }
        let count = try await f.engine.store.targets().count
        XCTAssertEqual(count, 1)
    }

    func testHandoffDraftReflectsStoredState() async throws {
        let f = try await GitFixture.make()
        try await f.bRemote(f.repository)
        let peer = try await f.makePeer()
        let fresh = try await f.engine.handoffDraft(repositoryID: f.repository.id, peerID: peer.id)
        XCTAssertEqual(fresh, HandoffRepositoryDraft(repositoryID: f.repository.id, selectedBranches: ["refs/heads/main"]))
        let scope = HandoffScope.repository(f.repository.id)
        let defaults = try await f.engine.handoffDefaults(scope: scope, peerID: peer.id)
        let custom = HandoffRepositoryDraft(repositoryID: f.repository.id, selectedBranches: ["refs/heads/main"], remoteBranchNames: ["refs/heads/main": "refs/heads/trunk"],
                                            url: f.root.appendingPathComponent("B/custom.git").path, exportRules: HandoffExportRules(author: .preserve, committer: .preserve),
                                            restore: .preserve, ignoredRemoteBranches: ["refs/heads/tmp"])
        _ = try await f.engine.saveHandoff(scope: scope, peerID: peer.id, defaults: defaults, repositories: [custom])
        let read = try await f.engine.handoffDraft(repositoryID: f.repository.id, peerID: peer.id)
        XCTAssertEqual(read, custom)
    }

    func testPeerChangesDoNotTouchExistingScopesUnlessApplied() async throws {
        let f = try await GitFixture.make()
        let (project, peer, repos) = try await f.handedOffProject(extra: ["前端 仓库"])
        let scope = HandoffScope.project(project.id)
        let before = try await f.engine.store.targets()
        let defaultsBefore = try await f.engine.handoffDefaults(scope: scope, peerID: peer.id)
        var changed = peer
        changed.initial.author = Identity(name: "B New", email: "new@b.test")
        _ = try await f.engine.savePeer(changed)
        let defaultsAfter = try await f.engine.handoffDefaults(scope: scope, peerID: peer.id)
        XCTAssertEqual(defaultsAfter, defaultsBefore)
        let unchanged = try await f.engine.store.targets()
        XCTAssertEqual(unchanged, before)
        let usage = try await f.engine.handoffScopes(peerID: peer.id)
        XCTAssertEqual(usage.map(\.scope), [scope])
        XCTAssertEqual(Set(usage.first?.followingRepositoryIDs ?? []), Set(repos.map(\.id)))
        let result = try await f.engine.applyPeerDefaults(peerID: peer.id, to: [scope])
        XCTAssertEqual(Set(result.migrationRepositoryIDs), Set(repos.map(\.id)))
        let applied = try await f.engine.handoffDefaults(scope: scope, peerID: peer.id)
        XCTAssertEqual(applied.settings, changed.initial)
        let targets = try await f.engine.store.targets()
        XCTAssertTrue(targets.allSatisfy { $0.rules.author == .unify(changed.initial.author) })
    }

    func testLocalIdentityChangeRelandsLocalDefaultRestoreAndNextSendStaysIncremental() async throws {
        let f = try await GitFixture.make()
        let (_, _, repos) = try await f.handedOffProject()
        let target = try await f.engine.store.targets(repositoryID: repos[0].id)[0]
        var repository = try await f.engine.store.repository(repos[0].id)
        let newAuthor = Identity(name: "本机 新作者", email: "new-author@local.test"), newCommitter = Identity(name: "本机 新提交者", email: "new-committer@local.test")
        repository.localAuthor = newAuthor; repository.localCommitter = newCommitter
        try await f.engine.saveRepository(repository)
        let relanded = try await f.engine.store.target(target.id)
        XCTAssertEqual(relanded.rules.importAuthor, .unify(newAuthor)); XCTAssertEqual(relanded.rules.importCommitter, .unify(newCommitter))
        XCTAssertNotEqual(relanded.epochID, target.epochID)
        XCTAssertTrue(relanded.rules.hasSameExportIdentity(as: target.rules))
        _ = try await f.commit(at: f.source, file: "local.txt", content: "local\n")
        let batch = try await f.engine.preparePublish(repositoryIDs: [repos[0].id])
        XCTAssertEqual(batch.plans.first?.mode, .incremental, "\(batch.failures.map(\.reason))")
        let tasks = try await f.engine.executePublish(batch)
        XCTAssertEqual(tasks.map(\.state), [.succeeded])
        _ = try await f.collaboratorCommit(repos[0], file: "b.txt", content: "b\n")
        let plan = try await f.engine.analyzeSync(targetID: target.id)
        XCTAssertEqual(plan.outcome, .fastForward)
        let applied = try await f.engine.applySync(planID: plan.id)
        XCTAssertEqual(applied.task.state, .succeeded)
        let author = try await f.git(f.source).text(["log", "-1", "--format=%an <%ae>"])
        XCTAssertEqual(author, newAuthor.display)
    }

    func testClearingLocalIdentityIsRejectedWhileRestoreDependsOnIt() async throws {
        let f = try await GitFixture.make()
        let (_, _, repos) = try await f.handedOffProject(publish: false)
        let before = try await f.engine.store.targets()
        var repository = try await f.engine.store.repository(repos[0].id)
        repository.localAuthor = nil
        do { try await f.engine.saveRepository(repository); XCTFail("还原依赖本机身份时不能清除") } catch BridgeError.invalid(_) { }
        let stored = try await f.engine.store.repository(repos[0].id)
        XCTAssertEqual(stored.localAuthor, f.localAuthor)
        let after = try await f.engine.store.targets()
        XCTAssertEqual(after, before)
    }

    func testMovingRepositoryKeepsTargetsAndMarksDifferingValuesAsOverrides() async throws {
        let f = try await GitFixture.make()
        let (_, peer, repos) = try await f.handedOffProject()
        let p2 = try await f.engine.saveProject(ProjectRecord(name: "另一个项目"), repositoryIDs: [])
        var d2 = try await f.engine.handoffDefaults(scope: .project(p2.id), peerID: peer.id)
        d2.settings.author = Identity(name: "P2 Author", email: "p2@b.test"); d2.settings.restore = .preserve
        _ = try await f.engine.saveHandoff(scope: .project(p2.id), peerID: peer.id, defaults: d2, repositories: [])
        let before = try await f.engine.store.targets()
        try await f.engine.assignRepositories([repos[0].id], to: p2.id)
        let after = try await f.engine.store.targets()
        XCTAssertEqual(after, before, "换范围不改目标")
        let moved = try await f.engine.peer(peer.id)
        let binding = try XCTUnwrap(moved.binding(for: repos[0].id))
        XCTAssertFalse(binding.identityFollowsDefault); XCTAssertTrue(binding.urlFollowsDefault); XCTAssertTrue(binding.sshFollowsDefault)
        XCTAssertEqual(binding.restore, .localDefault)
        try await f.engine.removeProject(p2.id)
        let ungrouped = try await f.engine.peer(peer.id)
        XCTAssertEqual(ungrouped.binding(for: repos[0].id)?.urlFollowsDefault, true)
        XCTAssertEqual(ungrouped.binding(for: repos[0].id)?.restore, .localDefault)
        let scope = try await f.engine.handoffScope(of: repos[0].id)
        XCTAssertEqual(scope, .repository(repos[0].id))
        let final = try await f.engine.store.targets()
        XCTAssertEqual(final, before)
    }
}
