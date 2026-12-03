import XCTest
@testable import GitBridgeCore
@testable import GitBridgeWorkflow

final class WorkflowLibraryTests: XCTestCase, @unchecked Sendable {
    @MainActor func testReloadGroupsRepositoriesByScope() async throws {
        let f = try await GitFixture.make()
        let tools = try await f.addSource("工具 仓库")
        let loose = try await f.addSource("草稿")
        let project = try await f.engine.saveProject(ProjectRecord(name: "项目甲"), repositoryIDs: [f.repository.id, tools.id])
        let library = LibraryStore(engine: f.engine)
        try await library.reload()
        XCTAssertEqual(Set(library.repositories(in: .project(project.id)).map(\.id)), [f.repository.id, tools.id])
        XCTAssertEqual(library.ungrouped().map(\.id), [loose.id])
        XCTAssertEqual(library.repositories(in: .repository(loose.id)).map(\.id), [loose.id])
        XCTAssertEqual(library.scope(of: loose.id), .repository(loose.id))
        XCTAssertEqual(library.scope(of: tools.id), .project(project.id))
        XCTAssertEqual(library.projects.map(\.name), ["项目甲"])
    }

    @MainActor func testPerformSerializesCancelsAndRedactsErrors() async throws {
        let f = try await GitFixture.make()
        let tasks = TaskCenter(engine: f.engine)
        let running = Task { await tasks.perform("长操作") { try await Task.sleep(for: .seconds(30)) } }
        while !tasks.isBusy { await Task.yield() }
        XCTAssertEqual(tasks.activeTitle, "长操作")
        let refused = await tasks.perform("第二个") {}
        XCTAssertFalse(refused)
        XCTAssertTrue(tasks.lastError?.contains("已有操作在进行") == true, "\(tasks.lastError ?? "")")
        tasks.cancel()
        let finished = await running.value
        XCTAssertFalse(finished)
        XCTAssertEqual(tasks.lastError, "已取消")
        XCTAssertFalse(tasks.isBusy)
        let failed = await tasks.perform("失败") { throw BridgeError.invalid("推送失败 token=ghp_abcdef123456") }
        XCTAssertFalse(failed)
        XCTAssertFalse(tasks.lastError?.contains("ghp_abcdef123456") ?? true)
        XCTAssertTrue(tasks.lastError?.contains("推送失败") == true)
        let succeeded = await tasks.perform("成功") {}
        XCTAssertTrue(succeeded)
    }

    func testPresentationPills() throws {
        let repository = UUID(), group = UUID()
        func target(_ ref: String) -> PublishTarget {
            PublishTarget(repositoryID: repository, name: "B 电脑", url: "/tmp/b.git", sourceRef: ref, targetRef: ref,
                          rules: IdentityRules(author: .preserve, committer: .preserve, importAuthor: .preserve, importCommitter: .preserve), groupID: group)
        }
        func status(_ branches: [(String, BranchHandoffState)], remote: [String] = [], local: [String] = [], error: String? = nil, bound: Bool = true) -> RepositoryHandoffStatus {
            RepositoryHandoffStatus(repositoryID: repository, groupID: bound ? group : nil, currentBranch: "refs/heads/main", issues: [],
                                    branches: branches.map { BranchHandoffStatus(target($0.0), $0.1) }, newRemoteBranches: remote, newLocalBranches: local, connectionError: error)
        }
        func texts(_ value: RepositoryHandoffStatus?) -> [String] { Presentation.peer(value, peerName: "B 电脑").map(\.text) }
        XCTAssertEqual(texts(nil), ["未设置交接"])
        XCTAssertEqual(texts(status([], bound: false)), ["未设置交接"])
        XCTAssertEqual(texts(status([], error: "超时")), ["连接失败"])
        XCTAssertEqual(texts(status([("refs/heads/main", .synced)])), ["已同步"])
        XCTAssertEqual(texts(status([("refs/heads/main", .remoteAhead(1)), ("refs/heads/dev", .remoteAhead(2))])), ["↓ 3 个新提交"])
        XCTAssertEqual(texts(status([("refs/heads/main", .diverged(remote: 1, local: 2))])), ["需合并 · B 电脑 1 / 本机 2"])
        XCTAssertEqual(texts(status([("refs/heads/main", .localAhead(3))])), ["↑ 3 个待交出"])
        XCTAssertEqual(texts(status([("refs/heads/main", .notPublished)])), ["未交给过 B 电脑"])
        XCTAssertEqual(texts(status([("refs/heads/main", .remoteRewritten), ("refs/heads/x", .localRewritten)])), ["远端历史已变化", "本机历史不连续"])
        XCTAssertEqual(texts(status([("refs/heads/develop", .remoteDeleted), ("refs/heads/old", .localDeleted)])), ["B 电脑 上已删除 develop", "本机已删除 old"])
        XCTAssertEqual(texts(status([("refs/heads/main", .error("x"))])), ["检查失败"])
        XCTAssertEqual(texts(status([("refs/heads/main", .synced)], remote: ["refs/heads/feature", "refs/heads/fix"], local: ["refs/heads/topic"])),
                       ["新分支 feature、fix", "本机新分支 topic"])
        XCTAssertEqual(Presentation.peer(status([("refs/heads/main", .remoteAhead(1))]), peerName: "B").first?.tone, .incoming)
        XCTAssertEqual(Presentation.peer(status([("refs/heads/main", .localAhead(1))]), peerName: "B").first?.tone, .outgoing)
        XCTAssertEqual(Presentation.peer(status([("refs/heads/main", .synced)]), peerName: "B").first?.tone, .success)

        XCTAssertEqual(Presentation.local(status([])).text, "main")
        var dirty = status([])
        dirty.issues = [PreflightIssue(path: "/r", reason: "未提交", file: "a.txt"), PreflightIssue(path: "/r", reason: "未提交", file: "b.txt")]
        XCTAssertEqual(Presentation.local(dirty).text, "2 个未提交")
        dirty.issues = [PreflightIssue(path: "/r", reason: "进行中：rebase", file: nil)]
        XCTAssertEqual(Presentation.local(dirty).text, "进行中：rebase")
        XCTAssertEqual(Presentation.local(dirty).tone, .warning)

        XCTAssertEqual([SyncOutcome.fastForward, .mergeReady, .conflicts, .createBranch, .alreadyIntegrated, .noChanges].map { Presentation.outcome($0).text },
                       ["快进", "合并 · 无冲突", "冲突", "新分支", "已包含", "无新内容"])
        XCTAssertEqual([PublishMode.incremental, .initial, .migration].map { Presentation.mode($0).text }, ["追加", "首次推送", "覆盖历史"])
        XCTAssertEqual(Presentation.mode(.migration).tone, .danger)
        XCTAssertEqual([PlanningFailureKind.remoteAhead, .localHistoryChanged, .remoteHistoryChanged, .baselineMissing, .authentication, .other].map { Presentation.failure($0).text },
                       ["需先取回", "历史不连续", "远端历史已变化", "缺少同步基线", "认证失败", "无法推送"])
        XCTAssertEqual(Presentation.failure(nil).text, "无法推送")
        let someone = Identity(name: "林", email: "lin@a.test")
        XCTAssertEqual([nil, .localDefault, .reverseMapping, .preserve, .identity(someone), .explicit(author: .preserve, committer: .preserve)].map { Presentation.restore($0) },
                       ["跟随默认", "本机默认", "按映射反向", "保留原样", "指定：林", "单独设置"])
        var unified = target("refs/heads/main")
        unified.rules.author = .unify(Identity(name: "B 名", email: "b@b.test"))
        XCTAssertEqual(Presentation.author(local: someone, target: unified), "林 → B 名")
        unified.rules.author = .mapping([])
        XCTAssertEqual(Presentation.author(local: someone, target: unified), "林 → 映射")
        XCTAssertEqual(Presentation.author(local: nil, target: nil), "—")
    }

    func testReceiveFailureExplainsCauseAndNextStep() {
        let rewritten = Presentation.receiveFailure("B 上的 main 历史被改写（force push / rebase），不能自动合入", peerName: "B 电脑")
        XCTAssertEqual(rewritten.cause, "B 电脑 上这个分支的历史被改写过（force push / rebase）")
        XCTAssertTrue(rewritten.advice.contains("覆盖 B 电脑 上的历史"))
        let ambiguous = Presentation.receiveFailure("跨分支基准存在反向映射歧义：6ca3b611910d3f1c9254bcab7dd304ea74db2ef0", peerName: "B")
        XCTAssertEqual(ambiguous.cause, "这个分支和本机其他分支对同一个提交的同步记录对不上")
        XCTAssertFalse(ambiguous.cause.contains("6ca3b61"), "原因里不放 OID，OID 留在技术细节")
        XCTAssertEqual(Presentation.receiveFailure("ssh: connect to host b.test port 22: Connection refused", peerName: "B").cause, "连接 B 的远端失败")
        XCTAssertEqual(Presentation.receiveFailure("远端在预演过程中变化，请重新分析", peerName: "B").cause, "检查期间仓库或远端有变化")
        let unknown = Presentation.receiveFailure("奇怪的错误", peerName: "B")
        XCTAssertEqual(unknown.cause, "检查这个分支时出错")
        XCTAssertFalse(unknown.advice.isEmpty)
    }

    func testTemplateDisplayRoundTrip() {
        XCTAssertEqual(Presentation.displayTemplate("git@b.test:x/{repoName}.git"), "git@b.test:x/{仓库名}.git")
        XCTAssertEqual(Presentation.storedTemplate("git@b.test:x/{仓库名}.git"), "git@b.test:x/{repoName}.git")
        XCTAssertEqual(Presentation.storedTemplate(Presentation.displayTemplate("/B/{repoName}/{repoName}.git")), "/B/{repoName}/{repoName}.git")
        XCTAssertEqual(Presentation.branch("refs/heads/feature/x"), "feature/x")
        XCTAssertEqual(Presentation.branch("main"), "main")
    }

    func testExportIdentityLinesAndRestoreSummaryIncludeCoAuthorsAndMultipleAuthors() {
        let localA = Identity(name: "Alice", email: "alice@a.test")
        let localB = Identity(name: "Bob", email: "bob@a.test")
        let remote = Identity(name: "Peer", email: "peer@b.test")
        let co = Identity(name: "CoDev", email: "co@a.test")

        let summary = RewriteSummary(
            head: "abc",
            total: 3,
            created: 3,
            reused: 0,
            identityChanges: 3,
            signaturesRemoved: 0,
            identityExamples: ["legacy-example"],
            identityPreview: [
                IdentityChangePreview(role: .author, from: localA, to: remote, commitCount: 2),
                IdentityChangePreview(role: .committer, from: localA, to: remote, commitCount: 2),
                IdentityChangePreview(role: .author, from: localB, to: remote, commitCount: 1),
                IdentityChangePreview(role: .coAuthor, from: co, to: nil, commitCount: 1),
            ]
        )
        let exportLines = Presentation.exportIdentityLines(summary)
        XCTAssertEqual(exportLines.count, 3)
        XCTAssertEqual(exportLines[0].text, "作者 / 提交者：Alice → Peer · 2 个提交")
        XCTAssertEqual(exportLines[1].text, "作者：Bob → Peer · 1 个提交")
        XCTAssertEqual(exportLines[2].text, "移除协作者：CoDev · 1 个提交")
        XCTAssertEqual(exportLines[2].tone, .warning)

        let legacyOnly = RewriteSummary(head: "abc", total: 1, created: 1, reused: 0, identityChanges: 1, signaturesRemoved: 0, identityExamples: ["raw line"])
        XCTAssertEqual(Presentation.exportIdentityLines(legacyOnly).map(\.text), ["raw line"])

        var incoming = summary
        incoming.identityPreview?[1] = IdentityChangePreview(role: .committer, from: remote, to: localB, commitCount: 3)
        let restore = Presentation.restoreSummary(incoming)
        XCTAssertEqual(restore.short, "Alice → Peer 等 2 组")
        XCTAssertEqual(restore.full.split(separator: "\n").map(String.init), [
            "作者：\(localA.display) → \(remote.display)（2 个提交）",
            "作者：\(localB.display) → \(remote.display)（1 个提交）",
            "提交者：\(remote.display) → \(localB.display)（3 个提交）",
        ])
        XCTAssertEqual(restore.coAuthors.map(\.text), ["移除协作者：CoDev · 1 个提交"])
        XCTAssertEqual(restore.coAuthors.first?.tone, .warning)
    }

    func testGitDiffPreservesSignPrefixedContentAndLineNumbers() async throws {
        let f = try await GitFixture.make()
        _ = try await f.commit(at: f.source, file: "a.txt", content: "-- old\ncontext\nold")
        let before = try await f.commit(at: f.source, file: "b.txt", content: "before\n")
        _ = try await f.commit(at: f.source, file: "a.txt", content: "++ new\ncontext\nnew\n")
        let after = try await f.commit(at: f.source, file: "b.txt", content: "after\n")
        let diff = try await f.git(f.source).text(["diff", "--no-ext-diff", "--no-textconv", before, after, "--"])
        let lines = Presentation.diffLines(diff)
        let removed = try XCTUnwrap(lines.first { $0.text == "--- old" })
        let added = try XCTUnwrap(lines.first { $0.text == "+++ new" })
        XCTAssertEqual(removed.kind, .deletion); XCTAssertEqual(removed.oldLine, 1)
        XCTAssertEqual(added.kind, .addition); XCTAssertEqual(added.newLine, 1)
        XCTAssertEqual(lines.first { $0.text == "+new" }?.newLine, 3)
        let noNewline = try XCTUnwrap(lines.first { $0.text.hasPrefix("\\ No newline") })
        XCTAssertNil(noNewline.oldLine); XCTAssertNil(noNewline.newLine)
        XCTAssertEqual(lines.first { $0.text == "+++ b/b.txt" }?.kind, .fileHeader)
        XCTAssertEqual(lines.first { $0.text == "+after" }?.newLine, 1)
    }

    @MainActor func testAuthPresentationSSHCandidateAndDiffLines() async throws {
        XCTAssertEqual(Presentation.transportPill(for: "git@github.com:org/repo.git"), Pill("SSH", .incoming))
        XCTAssertEqual(Presentation.transportPill(for: "https://github.com/org/repo.git"), Pill("HTTPS", .success))
        XCTAssertEqual(Presentation.transportPill(for: "http://git.lan/team/repo.git"), Pill("HTTP", .warning))
        XCTAssertEqual(Presentation.transportPill(for: "/tmp/bare.git"), Pill("本机 bare", .neutral))

        let fixedSSH = SSHProfile(mode: .fixed, keyPath: "/Users/me/.ssh/id_ed25519_work", publicFingerprint: "SHA256:abcdef1234567890wxyz")
        XCTAssertEqual(Presentation.authSummary(url: "git@github.com:org/repo.git", ssh: fixedSSH), "SSH · id_ed25519_work")
        let httpsUser = SSHProfile(mode: .automatic, httpsUsername: "cw-dev")
        XCTAssertEqual(Presentation.authSummary(url: "https://github.com/org/repo.git", ssh: httpsUser), "HTTPS · cw-dev")
        XCTAssertEqual(Presentation.authSummary(url: "http://git.lan/org/repo.git", ssh: SSHProfile()), "HTTP · 系统钥匙串")
        XCTAssertEqual(Presentation.authSummary(url: "/tmp/bare.git", ssh: fixedSSH), "本机 bare")

        let candidate = SSHCandidate(
            fingerprint: "SHA256:9kF3abc1234567890a8Q",
            description: "256 SHA256:9kF3abc1234567890a8Q cw@studio-b.io (ED25519)",
            publicPath: "/Users/me/.ssh/id_ed25519_b.pub",
            keyPath: "/Users/me/.ssh/id_ed25519_b",
            source: "~/.ssh · ssh-agent",
            permissions: "600"
        )
        XCTAssertEqual(candidate.displayName, "id_ed25519_b")
        XCTAssertEqual(candidate.comment, "cw@studio-b.io")
        XCTAssertEqual(candidate.algorithm, "ED25519")
        XCTAssertTrue(candidate.matches(email: "cw@studio-b.io"))
        XCTAssertFalse(candidate.matches(email: "other@example.com"))

        let diffText = """
        diff --git a/app.swift b/app.swift
        @@ -10,2 +10,3 @@
         let a = 1
        -let b = 2
        +let b = 3
        +let c = 4
        """
        let lines = Presentation.diffLines(diffText)
        XCTAssertEqual(lines.map(\.kind), [.fileHeader, .hunk, .context, .deletion, .addition, .addition])
        XCTAssertEqual(lines[2].oldLine, 10); XCTAssertEqual(lines[2].newLine, 10)
        XCTAssertEqual(lines[3].oldLine, 11); XCTAssertNil(lines[3].newLine)
        XCTAssertNil(lines[4].oldLine); XCTAssertEqual(lines[4].newLine, 11)
        XCTAssertEqual(lines[5].newLine, 12)

        // Verify HTTPS explicit username configures per-URL username & useHttpPath in PreparedAuthentication
        let f = try await GitFixture.make()
        let target = PublishTarget(
            repositoryID: f.repository.id,
            name: "HTTPS B",
            url: "https://git.example.test/team/repo.git",
            sourceRef: "refs/heads/main",
            targetRef: "refs/heads/main",
            rules: IdentityRules(author: .preserve, committer: .preserve, importAuthor: .preserve, importCommitter: .preserve),
            ssh: httpsUser
        )
        let prepared = try await f.engine.ssh.prepare(target: target, source: f.repository, runner: f.engine.runner)
        XCTAssertTrue(prepared.config.contains("credential.helper=osxkeychain"))
        XCTAssertTrue(prepared.config.contains("credential.useHttpPath=true"))
        XCTAssertTrue(prepared.config.contains("credential.https://git.example.test/team/repo.git.username=cw-dev"))
    }

    @MainActor func testCreatePeerFromLegacyGroupPrefillsAuthorAndBinds() async throws {
        let f = try await GitFixture.make()
        let target = try await f.target()
        _ = try await f.engine.savePeer(PeerProfile(name: "目标 A", initial: HandoffSettings(author: f.bAuthor)))
        let library = LibraryStore(engine: f.engine)
        try await library.reload()
        let group = try XCTUnwrap(library.unboundGroups.first)
        let peer = try await library.createPeer(from: group)
        XCTAssertEqual(peer.name, "目标 A 2")
        XCTAssertEqual(peer.initial.author, f.publicAuthor)
        XCTAssertEqual(peer.initial.urlTemplate, "")
        XCTAssertNotNil(library.peers.first { $0.id == peer.id }?.binding(for: f.repository.id))
        XCTAssertTrue(library.unboundGroups.isEmpty)
        let stored = try await f.engine.store.target(target.id)
        XCTAssertEqual(stored.epochID, target.epochID)
    }
}
