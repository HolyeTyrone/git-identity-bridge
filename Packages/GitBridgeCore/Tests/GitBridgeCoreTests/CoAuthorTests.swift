import XCTest
@testable import GitBridgeCore

final class CoAuthorTests: XCTestCase, @unchecked Sendable {
    let opus = Identity(name: "Claude Opus 5.5", email: "noreply@anthropic.com")
    let colleague = Identity(name: "协作者 Two", email: "two@example.test")

    func message(_ identities: [Identity], title: String = "协作开发") -> String {
        title + "\n\n" + identities.map { "Co-Authored-By: \($0.display)" }.joined(separator: "\n") + "\n"
    }

    func rawCommit(_ original: CommitObject, message: Data, signature: Bool = false, parents: [String]? = nil) -> Data {
        var raw = Data("tree \(original.tree)\n".utf8)
        for parent in parents ?? original.parents { raw.append(contentsOf: "parent \(parent)\n".utf8) }
        raw.append(contentsOf: "author ".utf8); raw.append(original.author.raw); raw.append(10)
        raw.append(contentsOf: "committer ".utf8); raw.append(original.committer.raw); raw.append(10)
        raw.append(contentsOf: "encoding ISO-8859-1\n".utf8)
        if signature { raw.append(contentsOf: "gpgsig -----BEGIN SIGNATURE-----\n fake-signature\n -----END SIGNATURE-----\n".utf8) }
        raw.append(10); raw.append(message)
        return raw
    }

    func object(_ ref: String, in git: GitClient) async throws -> CommitObject {
        let resolved = try await git.oid(ref)
        let oid = try XCTUnwrap(resolved)
        return try await GitObjects.commit(oid, in: git)
    }

    func testLegacyRulesAndPlanPreviewEncodingKeepFingerprintsAndDefaultToPreserve() throws {
        struct LegacyRules: Codable {
            var version = 3
            var author: IdentityTransform = .preserve
            var committer: IdentityTransform = .unify(Identity(name: "Existing", email: "old@example.test"))
            var importAuthor: IdentityTransform = .preserve
            var importCommitter: IdentityTransform = .preserve
        }
        let legacy = try Codec.encode(LegacyRules())
        let rules = try Codec.decode(IdentityRules.self, legacy)
        XCTAssertEqual(rules.coAuthors, .preserve); XCTAssertEqual(rules.importCoAuthors, .preserve)
        XCTAssertEqual(try Codec.encode(rules), legacy)
        var changed = rules; changed.coAuthors = .remove
        XCTAssertFalse(changed.hasSameExportIdentity(as: rules)); XCTAssertTrue(changed.hasSameImportIdentity(as: rules))
        changed = rules; changed.importCoAuthors = .mapping([IdentityReplacement(from: opus, to: colleague)])
        XCTAssertTrue(changed.hasSameExportIdentity(as: rules)); XCTAssertFalse(changed.hasSameImportIdentity(as: rules))
        XCTAssertEqual(try Codec.decode(IdentityRules.self, Codec.encode(changed)), changed)
        struct LegacyPreview: Codable { var role: IdentityRole; var from: Identity; var to: Identity; var commitCount: Int }
        let previewJSON = try Codec.encode(LegacyPreview(role: .author, from: opus, to: colleague, commitCount: 2))
        let preview = try Codec.decode(IdentityChangePreview.self, previewJSON)
        XCTAssertEqual(try Codec.encode(preview), previewJSON)
        let removal = IdentityChangePreview(role: .coAuthor, from: opus, to: nil, commitCount: 2)
        XCTAssertEqual(try Codec.decode(IdentityChangePreview.self, Codec.encode(removal)), removal)
        var duplicate = changed
        duplicate.coAuthors = .mapping([IdentityReplacement(from: opus, to: colleague), IdentityReplacement(from: opus, to: colleague)])
        XCTAssertThrowsError(try duplicate.validate())
    }

    func testCaseInsensitiveTrailersMappingPreservesBinaryBodyOtherFieldsAndLineEndings() async throws {
        let f = try await GitFixture.make()
        var data = Data("标题\r\n\r\n正文示例 Co-Authored-By: \(opus.display)\r\n".utf8)
        data.append(contentsOf: [0xff, 0xfe, 0x80])
        data.append(contentsOf: "\r\n\r\nCo-Authored-By:\t\(opus.display)  \r\nco-authored-by: \(colleague.display)\r\nSigned-off-by: \(opus.display)\r\nReviewed-by: Reviewer <reviewer@example.test>\r\n\r\n".utf8)
        let trailers = CoAuthorTrailers(message: data)
        XCTAssertEqual(trailers.identities, [opus, colleague])
        XCTAssertEqual(try trailers.rewrite(.preserve), data)
        let nameOnly = Identity(name: "发布协作者", email: opus.email)
        let changed = try trailers.rewrite(.mapping([IdentityReplacement(from: opus, to: nameOnly)]))
        var expected = Data("标题\r\n\r\n正文示例 Co-Authored-By: \(opus.display)\r\n".utf8)
        expected.append(contentsOf: [0xff, 0xfe, 0x80])
        expected.append(contentsOf: "\r\n\r\nCo-Authored-By:\t\(nameOnly.display)  \r\nco-authored-by: \(colleague.display)\r\nSigned-off-by: \(opus.display)\r\nReviewed-by: Reviewer <reviewer@example.test>\r\n\r\n".utf8)
        XCTAssertEqual(changed, expected)
        let base = try await object("HEAD", in: f.git(f.source))
        let sourceObject = try CommitObject(data: rawCommit(base, message: data))
        let rewritten = try sourceObject.rewrite(author: .preserve, committer: .preserve, parents: sourceObject.parents, coAuthors: .mapping([IdentityReplacement(from: opus, to: nameOnly)]))
        let oid = try await GitObjects.writeCommit(rewritten.data, in: f.git(f.source))
        let actual = try await GitObjects.commit(oid, in: f.git(f.source))
        XCTAssertEqual(actual.message, expected); XCTAssertEqual(actual.tree, base.tree)
        XCTAssertEqual(actual.author.raw, base.author.raw); XCTAssertEqual(actual.committer.raw, base.committer.raw)
        _ = try await f.git(f.source).checked(["fsck", "--strict", "--no-dangling", oid])
        let gitTrailers = try await f.git(f.root).checked(["interpret-trailers", "--parse"], input: data).stdout
        XCTAssertTrue(String(decoding: gitTrailers, as: UTF8.self).contains(opus.display))
    }

    func testRemovalHandlesMultipleDuplicateMalformedAndFoldedTrailersWithoutChangingProse() throws {
        let body = "标题\n\nCo-Authored-By: \(opus.display) 是正文示例，不是 trailer。\n普通正文\n\n"
        let footer = "Co-Authored-By: \(opus.display)\nCO-AUTHORED-BY: \(opus.display)\nCo-authored-by: Missing email\n continuation\nSigned-off-by: Reviewer <r@example.test>\n\n"
        let data = Data((body + footer).utf8)
        let trailers = CoAuthorTrailers(message: data)
        XCTAssertEqual(trailers.entries.count, 3); XCTAssertEqual(trailers.identities, [opus, opus])
        XCTAssertEqual(try trailers.rewrite(.remove), Data((body + "Signed-off-by: Reviewer <r@example.test>\n\n").utf8))
        XCTAssertThrowsError(try trailers.rewrite(.mapping([IdentityReplacement(from: opus, to: colleague)])))
        let prose = Data("标题\n\nCo-authored-by: \(opus.display)\n这段是普通说明。\n".utf8)
        XCTAssertEqual(try CoAuthorTrailers(message: prose).rewrite(.remove), prose)
        let folded = Data("标题\r\n\r\nCo-authored-by: Claude Opus\r\n 5.5 <noreply@anthropic.com>\r\nAcked-by: Reviewer <r@example.test>\r\n\r\n---\r\npatch bytes\r\nCo-authored-by: \(opus.display)\r\n".utf8)
        XCTAssertEqual(CoAuthorTrailers(message: folded).identities, [opus])
        XCTAssertEqual(try CoAuthorTrailers(message: folded).rewrite(.remove), Data("标题\r\n\r\nAcked-by: Reviewer <r@example.test>\r\n\r\n---\r\npatch bytes\r\nCo-authored-by: \(opus.display)\r\n".utf8))
        let mapped = try CoAuthorTrailers(message: folded).rewrite(.unify(colleague))
        XCTAssertEqual(CoAuthorTrailers(message: mapped).identities, [colleague])
    }

    func testCoAuthorOnlyRewriteDropsInvalidatedSignatureAndPreservesTimeTreeAndParents() async throws {
        let f = try await GitFixture.make()
        let base = try await object("HEAD", in: f.git(f.source))
        let original = try CommitObject(data: rawCommit(base, message: Data(message([opus]).utf8), signature: true))
        let unchanged = try original.rewrite(author: .preserve, committer: .preserve, parents: original.parents)
        XCTAssertEqual(unchanged.data, original.raw); XCTAssertEqual(unchanged.signaturesRemoved, 0)
        let rewritten = try original.rewrite(author: .preserve, committer: .preserve, parents: original.parents, coAuthors: .remove)
        XCTAssertTrue(rewritten.changedIdentity); XCTAssertEqual(rewritten.signaturesRemoved, 1)
        let oid = try await GitObjects.writeCommit(rewritten.data, in: f.git(f.source))
        let actual = try await GitObjects.commit(oid, in: f.git(f.source))
        XCTAssertEqual(actual.tree, original.tree); XCTAssertEqual(actual.parents, original.parents)
        XCTAssertEqual(actual.author.raw, original.author.raw); XCTAssertEqual(actual.committer.raw, original.committer.raw)
        XCTAssertTrue(actual.coAuthors.entries.isEmpty)
        XCTAssertFalse(actual.headers.contains { $0.key == "gpgsig" })
        XCTAssertTrue(actual.headers.contains { $0.key == "encoding" })
        _ = try await f.git(f.source).checked(["fsck", "--strict", "--no-dangling", oid])
    }

    func testFullHistoryScanFindsReferenceFormatAndCountsEachIdentityOncePerCommitAcrossBranches() async throws {
        let f = try await GitFixture.make()
        let first = try await f.commit(at: f.source, file: "one.txt", content: "one\n", message: message([opus, opus]))
        _ = try await f.git(f.source).checked(["branch", "feature/tablet", first])
        _ = try await f.commit(at: f.source, file: "two.txt", content: "two\n", message: message([opus, colleague]))
        let before = try await f.sourceFingerprint()
        let scan = try await f.engine.scanBranchHistory(repositoryID: f.repository.id, refs: ["refs/heads/main", "refs/heads/feature/tablet"])
        XCTAssertEqual(scan.commitCount, 3)
        XCTAssertEqual(scan.history.first { $0.role == "Co-Author" && $0.identity == opus }?.count, 2)
        XCTAssertEqual(scan.history.first { $0.role == "Co-Author" && $0.identity == colleague }?.count, 1)
        let inspection = try await f.engine.inspect(f.repository.id)
        XCTAssertEqual(inspection.history.first { $0.role == "Co-Author" && $0.identity == opus }?.count, 2)
        let after = try await f.sourceFingerprint(); XCTAssertEqual(after, before)
    }

    func testTwoTargetsRemoveAndMapIndependentlyWithAccuratePreviewsAndUnchangedSource() async throws {
        let f = try await GitFixture.make()
        let head = try await f.commit(at: f.source, file: "co.txt", content: "co\n", message: message([opus, colleague, opus]))
        var a = try await f.target(), b = try await f.target(remote: f.remoteB, name: "目标 B")
        a.rules.coAuthors = .remove
        let emailOnly = Identity(name: opus.name, email: "coauthor@publish.test")
        b.rules.coAuthors = .mapping([IdentityReplacement(from: opus, to: emailOnly)])
        a = try await f.engine.saveTarget(a); b = try await f.engine.saveTarget(b)
        let before = try await f.sourceFingerprint()
        let batch = try await f.publish()
        let ap = try XCTUnwrap(batch.plans.first { $0.target.id == a.id })
        let bp = try XCTUnwrap(batch.plans.first { $0.target.id == b.id })
        XCTAssertEqual(ap.rewrite.identityPreview?.first { $0.role == .coAuthor && $0.from == opus }?.commitCount, 1)
        XCTAssertNil(ap.rewrite.identityPreview?.first { $0.role == .coAuthor && $0.from == opus }?.to)
        XCTAssertEqual(bp.rewrite.identityPreview?.first { $0.role == .coAuthor && $0.from == opus }?.to, emailOnly)
        let source = try await GitObjects.commit(head, in: f.git(f.source))
        let remoteA = try await object("HEAD", in: f.git(f.remoteA))
        let remoteB = try await object("HEAD", in: f.git(f.remoteB))
        XCTAssertTrue(remoteA.coAuthors.entries.isEmpty)
        XCTAssertEqual(remoteB.coAuthors.identities, [emailOnly, colleague, emailOnly])
        XCTAssertEqual(remoteA.tree, source.tree); XCTAssertEqual(remoteB.tree, source.tree)
        let mapsA = try await f.engine.store.mappings(epochID: a.epochID)
        let mapsB = try await f.engine.store.mappings(epochID: b.epochID)
        XCTAssertNotEqual(mapsA.first { $0.canonical == head }?.published, mapsB.first { $0.canonical == head }?.published)
        let after = try await f.sourceFingerprint(); XCTAssertEqual(after, before)
    }

    func testImportRemovalFastForwardAndRoundTripUseObservedRemoteCoAuthorsRatherThanCurrentRule() async throws {
        let f = try await GitFixture.make()
        let anchor = try await f.commit(at: f.source, file: "local.txt", content: "local\n", message: message([opus]))
        var target = try await f.target(); target.rules.coAuthors = .remove; target.rules.importCoAuthors = .remove
        target = try await f.engine.saveTarget(target); _ = try await f.publish(target)
        let other = try await f.collaborator()
        let observed = try await f.commit(at: other, file: "remote.txt", content: "remote\n", message: message([opus, colleague]))
        try await f.pushCollaborator(other)
        let before = try await f.sourceFingerprint()
        let plan = try await f.engine.analyzeSync(targetID: target.id)
        XCTAssertEqual(plan.outcome, .fastForward)
        XCTAssertEqual(plan.restore.commitPreviews?.first?.coAuthors, [opus, colleague])
        XCTAssertEqual(plan.restore.identityPreview?.filter { $0.role == .coAuthor && $0.to == nil }.count, 2)
        let cache = f.git(await f.engine.sourceURL(f.repository.id))
        let imported = try await GitObjects.commit(plan.restoredHead, in: cache)
        XCTAssertTrue(imported.coAuthors.entries.isEmpty); XCTAssertEqual(imported.parents, [anchor])
        let known = try await GitObjects.commit(anchor, in: cache)
        XCTAssertEqual(known.coAuthors.identities, [opus], "已知原历史不因移除规则再次改写")
        let after = try await f.sourceFingerprint(); XCTAssertEqual(after, before)
        let applied = try await f.engine.applySync(planID: plan.id); XCTAssertEqual(applied.task.state, .succeeded)
        let roundTrip = try await f.engine.preparePublish(repositoryIDs: [f.repository.id], targetIDs: [target.id])
        XCTAssertEqual(roundTrip.plans.first?.mode, .incremental)
        XCTAssertEqual(roundTrip.plans.first?.rewrite.head, observed)
        XCTAssertEqual(roundTrip.plans.first?.rewrite.created, 0)
        let actualPreview = try XCTUnwrap(roundTrip.plans.first?.rewrite.identityPreview)
        XCTAssertTrue(actualPreview.contains { $0.role == .coAuthor && $0.from == nil && $0.to == opus }, "复用远端对象时展示实际署名，不能按当前移除规则猜测预览")
        _ = try await f.engine.executePublish(roundTrip)
        let remoteHead = try await f.git(f.remoteA).oid("HEAD"); XCTAssertEqual(remoteHead, observed)
    }

    func testEditedImportCoAuthorRuleRebuildsUnappliedNodesRejectsStalePlanAndSurvivesBackupRestart() async throws {
        let f = try await GitFixture.make(), target = try await f.target()
        _ = try await f.publish(target)
        let other = try await f.collaborator()
        let observed = try await f.commit(at: other, file: "incoming.txt", content: "incoming\n", message: message([opus]))
        try await f.pushCollaborator(other)
        let old = try await f.engine.analyzeSync(targetID: target.id)
        var proposed = target
        proposed.rules.importCoAuthors = .mapping([IdentityReplacement(from: opus, to: colleague)])
        var current = try await f.engine.saveTarget(proposed)
        let mapped = try await f.engine.analyzeSync(targetID: current.id)
        XCTAssertNotEqual(mapped.restoredHead, old.restoredHead)
        XCTAssertEqual(mapped.epochID, current.epochID)
        let cache = f.git(await f.engine.sourceURL(f.repository.id))
        let mappedObject = try await GitObjects.commit(mapped.restoredHead, in: cache)
        XCTAssertEqual(mappedObject.coAuthors.identities, [colleague])
        proposed = current; proposed.rules.importCoAuthors = .remove; current = try await f.engine.saveTarget(proposed)
        do { _ = try await f.engine.applySync(planID: mapped.id); XCTFail("过期 Co-Author 规则预演不能应用") }
        catch { XCTAssertTrue(error.localizedDescription.contains("改变") || error.localizedDescription.contains("过期")) }
        let removed = try await f.engine.analyzeSync(targetID: current.id)
        XCTAssertNotEqual(removed.restoredHead, mapped.restoredHead)
        let removedObject = try await GitObjects.commit(removed.restoredHead, in: cache)
        XCTAssertTrue(removedObject.coAuthors.entries.isEmpty)
        let backup = f.root.appendingPathComponent("coauthor-backup")
        _ = try await f.engine.backup(to: backup)
        let recoveredRoot = f.root.appendingPathComponent("coauthor-recovered")
        _ = try BridgeEngine.restoreBackup(from: backup, to: recoveredRoot)
        let recovered = try BridgeEngine(root: recoveredRoot); try await recovered.startup()
        let recoveredPlan: SyncPlan = try await recovered.store.plan(SyncPlan.self, id: removed.id)
        XCTAssertEqual(recoveredPlan.restore.identityPreview, removed.restore.identityPreview)
        let repeated = try await recovered.analyzeSync(targetID: current.id)
        XCTAssertEqual(repeated.restoredHead, removed.restoredHead); XCTAssertEqual(repeated.restore.reused, 1)
        let maps = try await recovered.store.mappings(epochID: repeated.epochID)
        XCTAssertTrue(maps.contains { $0.canonical == removed.restoredHead && $0.published == observed })
        try await recovered.shutdown()
        let applied = try await f.engine.applySync(planID: removed.id); XCTAssertEqual(applied.task.state, .succeeded)
        proposed = current; proposed.rules.importCoAuthors = .unify(colleague); current = try await f.engine.saveTarget(proposed)
        _ = try await f.commit(at: other, file: "next.txt", content: "next\n", message: message([opus]))
        try await f.pushCollaborator(other)
        let next = try await f.engine.analyzeSync(targetID: current.id)
        let nextObject = try await GitObjects.commit(next.restoredHead, in: cache)
        XCTAssertEqual(nextObject.coAuthors.identities, [colleague]); XCTAssertEqual(nextObject.parents, [removed.restoredHead])
        let preserved = try await GitObjects.commit(removed.restoredHead, in: cache)
        XCTAssertTrue(preserved.coAuthors.entries.isEmpty, "已同步节点不受下一版导入规则影响")
        try await f.engine.shutdown()
        let restarted = try BridgeEngine(root: f.state); try await restarted.startup()
        let restartedPlan = try await restarted.analyzeSync(targetID: current.id)
        XCTAssertEqual(restartedPlan.restoredHead, next.restoredHead); XCTAssertEqual(restartedPlan.restore.reused, 1)
        try await restarted.shutdown()
    }

    func testCombinedCoAuthorExportImportChangeUsesConfirmedBaselineAndRequiresLeaseForMigration() async throws {
        let f = try await GitFixture.make()
        _ = try await f.commit(at: f.source, file: "co.txt", content: "co\n", message: message([opus]))
        var target = try await f.target(); target.rules.coAuthors = .mapping([IdentityReplacement(from: opus, to: colleague)])
        target = try await f.engine.saveTarget(target); _ = try await f.publish(target)
        let other = try await f.collaborator()
        let observed = try await f.commit(at: other, file: "remote.txt", content: "remote\n", message: message([opus]))
        try await f.pushCollaborator(other)
        var proposed = target; proposed.rules.coAuthors = .remove; proposed.rules.importCoAuthors = .mapping([IdentityReplacement(from: opus, to: colleague)])
        let current = try await f.engine.saveTarget(proposed)
        let plan = try await f.engine.analyzeSync(targetID: current.id)
        let epoch = try await f.engine.store.epoch(plan.epochID)
        XCTAssertEqual(epoch.rules.coAuthors, target.rules.coAuthors)
        XCTAssertEqual(epoch.rules.importCoAuthors, current.rules.importCoAuthors)
        XCTAssertNotEqual(epoch.id, target.epochID); XCTAssertNotEqual(epoch.id, current.epochID)
        let cache = f.git(await f.engine.sourceURL(f.repository.id))
        let restored = try await GitObjects.commit(plan.restoredHead, in: cache)
        XCTAssertEqual(restored.coAuthors.identities, [colleague])
        let applied = try await f.engine.applySync(planID: plan.id); XCTAssertEqual(applied.task.state, .succeeded)
        let migration = try await f.engine.preparePublish(repositoryIDs: [f.repository.id], targetIDs: [current.id])
        let publish = try XCTUnwrap(migration.plans.first)
        XCTAssertEqual(publish.mode, .migration); XCTAssertEqual(publish.expectedRemote, observed)
        XCTAssertNotNil(publish.oldRemoteBackup)
        do { _ = try await f.engine.executePublish(migration); XCTFail("移除已发布协作者也必须批准历史迁移") }
        catch { XCTAssertTrue(error.localizedDescription.contains("迁移")) }
        let tasks = try await f.engine.executePublish(migration, approvedMigrations: [current.id])
        XCTAssertEqual(tasks.first?.state, .succeeded)
        let remote = try await object("HEAD", in: f.git(f.remoteA))
        XCTAssertTrue(remote.coAuthors.entries.isEmpty)
        let oldMaps = try await f.engine.store.mappings(epochID: target.epochID)
        XCTAssertFalse(oldMaps.isEmpty)
    }

    func testCoAuthorMappingInDivergedThreeWayMergeKeepsSourceIsolatedUntilApply() async throws {
        let f = try await GitFixture.make()
        var target = try await f.target(); target.rules.importCoAuthors = .mapping([IdentityReplacement(from: opus, to: colleague)])
        target = try await f.engine.saveTarget(target); _ = try await f.publish(target)
        let other = try await f.collaborator()
        let localHead = try await f.commit(at: f.source, file: "local.txt", content: "local\n")
        let remoteHead = try await f.commit(at: other, file: "remote.txt", content: "remote\n", message: message([opus]))
        try await f.pushCollaborator(other)
        let before = try await f.sourceFingerprint()
        let plan = try await f.engine.analyzeSync(targetID: target.id)
        XCTAssertEqual(plan.outcome, .mergeReady)
        let cache = f.git(await f.engine.sourceURL(f.repository.id))
        let restored = try await GitObjects.commit(plan.restoredHead, in: cache)
        let candidate = try await GitObjects.commit(plan.candidateHead!, in: cache)
        XCTAssertEqual(restored.coAuthors.identities, [colleague]); XCTAssertEqual(candidate.parents, [localHead, plan.restoredHead])
        let after = try await f.sourceFingerprint(); XCTAssertEqual(after, before)
        let applied = try await f.engine.applySync(planID: plan.id); XCTAssertEqual(applied.task.state, .succeeded)
        XCTAssertEqual(try String(contentsOf: f.source.appendingPathComponent("local.txt"), encoding: .utf8), "local\n")
        XCTAssertEqual(try String(contentsOf: f.source.appendingPathComponent("remote.txt"), encoding: .utf8), "remote\n")
        let republish = try await f.publish(target)
        XCTAssertEqual(republish.plans.first?.mode, .incremental)
        let maps = try await f.engine.store.mappings(epochID: target.epochID)
        XCTAssertTrue(maps.contains { $0.canonical == plan.restoredHead && $0.published == remoteHead })
    }

    func testRemovingOnlyCoAuthorsDetectsManyToOneCommitCollisionBeforeRemoteWrite() async throws {
        let f = try await GitFixture.make()
        let root = try await f.git(f.source).oid("HEAD")!
        let base = try await GitObjects.commit(root, in: f.git(f.source))
        let first = try await GitObjects.writeCommit(rawCommit(base, message: Data(message([opus]).utf8), parents: [root]), in: f.git(f.source))
        let second = try await GitObjects.writeCommit(rawCommit(base, message: Data(message([colleague]).utf8), parents: [root]), in: f.git(f.source))
        let merged = try await GitObjects.writeCommit(rawCommit(base, message: Data("merge\n".utf8), parents: [first, second]), in: f.git(f.source))
        _ = try await f.git(f.source).checked(["update-ref", "refs/heads/main", merged])
        var target = try await f.target(); target.rules.coAuthors = .remove; target.rules.author = .preserve; target.rules.committer = .preserve
        target = try await f.engine.saveTarget(target)
        let batch = try await f.engine.preparePublish(repositoryIDs: [f.repository.id], targetIDs: [target.id])
        XCTAssertTrue(batch.plans.isEmpty); XCTAssertTrue(batch.failures.contains { $0.reason.contains("多对一") })
        let remote = try await f.git(f.remoteA).oid("refs/heads/main"); XCTAssertNil(remote)
    }
}
