import Foundation
import GitBridgeCore

@main
struct Acceptance {
    static func main() async throws {
        guard let mode = CommandLine.arguments.dropFirst().first, ["--demo", "--verify"].contains(mode) else {
            print("GitBridgeAcceptance --verify（完整本地双向 smoke）| --demo（生成新建的桌面演示仓库）")
            return
        }
        let fixture = try await makeFixture()
        if mode == "--demo" {
            try await fixture.engine.shutdown()
            print(String(decoding: try Codec.encode(fixture.description), as: UTF8.self))
            return
        }
        do {
            let results = try await verify(fixture)
            try await fixture.engine.shutdown()
            try FileManager.default.removeItem(at: fixture.root)
            print(String(decoding: try Codec.encode(["status": "passed", "checks": results.joined(separator: "、"), "transport": "仅新建临时工作区与本地 bare remote"]), as: UTF8.self))
        } catch {
            FileHandle.standardError.write(Data("验收失败，保留排查目录：\(fixture.root.path)\n".utf8)); throw error
        }
    }
    struct Fixture: Sendable {
        var root: URL
        var source: URL
        var remoteA: URL
        var remoteB: URL
        var engine: BridgeEngine
        var repository: RepositoryRecord
        var targets: [PublishTarget]
        var description: [String: String] {
            ["root": root.path, "source": source.path, "remoteA": remoteA.path, "remoteB": remoteB.path, "state": engine.root.path,
             "repositoryID": repository.id.uuidString, "targetA": targets[0].id.uuidString, "targetB": targets[1].id.uuidString]
        }
    }
    static let localAuthor = Identity(name: "本机 Author", email: "author@local.test")
    static let localCommitter = Identity(name: "本机 Committer", email: "committer@local.test")
    static func makeFixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("GitIdentityBridge-Demo-\(UUID().uuidString)")
        try FileSystem.directory(root)
        let source = root.appendingPathComponent("业务 Demo"), a = root.appendingPathComponent("发布 A.git"), b = root.appendingPathComponent("发布 B.git")
        let git = GitClient(path: root.path, managed: true)
        _ = try await git.checked(["init", "-b", "main", source.path])
        for remote in [a, b] { _ = try await git.checked(["init", "--bare", "-b", "main", remote.path]) }
        let sourceGit = GitClient(path: source.path, managed: true)
        for (key, value) in [("user.name", localCommitter.name), ("user.email", localCommitter.email), ("author.name", localAuthor.name), ("author.email", localAuthor.email), ("committer.name", localCommitter.name), ("committer.email", localCommitter.email)] {
            _ = try await sourceGit.checked(["config", key, value])
        }
        try FileSystem.write(Data(".DS_Store\n.build/\n".utf8), to: source.appendingPathComponent(".gitignore"))
        _ = try await sourceGit.checked(["add", ".gitignore"])
        _ = try await commit(directory: source, file: "共同文件.txt", content: "base\n", message: "本机原始基线", author: localAuthor)
        _ = try await commit(directory: source, file: "README.md", content: "# Git Identity Bridge Demo\n\n这是自动新建的临时仓库，可安全测试发布、拉回与合并。\n", message: "历史协作者", author: Identity(name: "历史协作者", email: "historical@local.test"))
        _ = try await sourceGit.checked(["remote", "add", "upstream", a.path]); _ = try await sourceGit.checked(["config", "--add", "remote.upstream.pushurl", b.path])
        let engine = try BridgeEngine(root: root.appendingPathComponent("state")); try await engine.startup()
        let repository = try await engine.addRepository(path: source.path)
        var targets: [PublishTarget] = []
        for (label, remote) in [("A", a), ("B", b)] {
            let rules = IdentityRules(author: .unify(Identity(name: "发布 Author \(label)", email: "author@\(label.lowercased()).test")), committer: .unify(Identity(name: "发布 Committer \(label)", email: "committer@\(label.lowercased()).test")), importAuthor: .unify(localAuthor), importCommitter: .unify(localCommitter))
            targets.append(try await engine.saveTarget(PublishTarget(repositoryID: repository.id, name: "本地目标 \(label)", url: remote.path, rules: rules)))
        }
        return Fixture(root: root, source: source, remoteA: a, remoteB: b, engine: engine, repository: repository, targets: targets)
    }
    @discardableResult static func commit(directory: URL, file: String, content: String, message: String, author: Identity) async throws -> String {
        try FileSystem.write(Data(content.utf8), to: directory.appendingPathComponent(file))
        let git = GitClient(path: directory.path, managed: true, environment: ["GIT_AUTHOR_NAME": author.name, "GIT_AUTHOR_EMAIL": author.email, "GIT_COMMITTER_NAME": localCommitter.name, "GIT_COMMITTER_EMAIL": localCommitter.email])
        _ = try await git.checked(["add", "--", file]); _ = try await git.checked(["commit", "--no-gpg-sign", "-m", message]); return try await git.oid("HEAD")!
    }
    static func require(_ condition: Bool, _ message: String) throws { if !condition { throw BridgeError.invalid(message) } }
    static func verify(_ f: Fixture) async throws -> [String] {
        var checks: [String] = []
        let source = GitClient(path: f.source.path, managed: true)
        let original = try await source.oid("HEAD")!
        let config = try await source.checked(["config", "--local", "--null", "--list"]).stdout
        let batch = try await f.engine.preparePublish(repositoryIDs: [f.repository.id])
        let pushed = try await f.engine.executePublish(batch)
        try require(pushed.count == 2 && pushed.allSatisfy { $0.state == .succeeded }, "双目标发布未核验成功")
        try require(batch.plans[0].rewrite.head != batch.plans[1].rewrite.head && batch.plans.allSatisfy { $0.rewrite.head != original }, "目标 identity 没有独立改写")
        checks.append("双目标独立身份与 checkpoint")
        let other = f.root.appendingPathComponent("另一电脑")
        _ = try await GitClient(path: f.root.path, managed: true).checked(["clone", "--no-local", "--", f.remoteA.path, other.path])
        _ = try await commit(directory: f.source, file: "本机功能.txt", content: "local\n", message: "本机独立开发", author: localAuthor)
        _ = try await commit(directory: other, file: "远端功能.txt", content: "remote\n", message: "远端独立开发", author: Identity(name: "Other Computer", email: "other@remote.test"))
        let collaborator = GitClient(path: other.path, managed: true)
        _ = try await collaborator.checked(["push", "--", f.remoteA.path, "HEAD:refs/heads/main"])
        let merge = try await f.engine.analyzeSync(targetID: f.targets[0].id)
        try require(merge.outcome == .mergeReady, "双方不同文件未生成无冲突三方候选")
        let applied = try await f.engine.applySync(planID: merge.id)
        try require(applied.task.state == .succeeded, applied.task.detail)
        checks.append("身份恢复接回原 anchor 与隔离三方 merge / ff-only 应用")
        let republish = try await f.engine.preparePublish(repositoryIDs: [f.repository.id])
        let outputs = try await f.engine.executePublish(republish)
        try require(outputs.allSatisfy { $0.state == .succeeded }, "恢复后再次发布失败")
        checks.append("再次发布复用 observed 远端节点")
        _ = try await collaborator.checked(["pull", "--ff-only", "--", f.remoteA.path, "main"])
        let remoteFF = try await commit(directory: other, file: "FF 新增.txt", content: "ff\n", message: "远端 fast-forward 内容", author: Identity(name: "Other", email: "other@remote.test"))
        _ = try await collaborator.checked(["push", "--", f.remoteA.path, "HEAD:refs/heads/main"])
        let ff = try await f.engine.analyzeSync(targetID: f.targets[0].id)
        try require(ff.outcome == .fastForward, "远端单独新增未判定 FF")
        let ffApplied = try await f.engine.applySync(planID: ff.id); try require(ffApplied.task.state == .succeeded, ffApplied.task.detail)
        let roundTrip = try await f.engine.preparePublish(repositoryIDs: [f.repository.id], targetIDs: [f.targets[0].id])
        try require(roundTrip.plans[0].rewrite.head == remoteFF, "import 后 export 没有复用既有远端 SHA")
        checks.append("单边 fast-forward 与准确 OID round-trip")
        _ = try await collaborator.checked(["switch", "-c", "feature/from-computer-b"])
        let bBranchCommit = try await commit(directory: other, file: "B电脑新分支.txt", content: "branch created on B\n", message: "B 新建分支开发", author: Identity(name: "Other B", email: "b@remote.test"))
        _ = try await collaborator.checked(["push", "--all", "--", f.remoteA.path])
        let discovery = try await f.engine.discoverRemoteBranches(targetID: f.targets[0].id)
        try require(discovery.untrackedItems.map(\.remoteBranch) == ["feature/from-computer-b"], "未发现另一台电脑推送的远端新分支")
        let newBranchPlan = try await f.engine.analyzeRemoteBranch(donorTargetID: f.targets[0].id, remoteRef: "refs/heads/feature/from-computer-b")
        try require(newBranchPlan.outcome == .createBranch && newBranchPlan.canApply, "远端新分支未生成可应用的创建本机分支计划")
        let mainHeadBeforeNewBranch = try await source.oid("HEAD")
        let newBranchApplied = try await f.engine.applySync(planID: newBranchPlan.id)
        try require(newBranchApplied.task.state == .succeeded, newBranchApplied.task.detail)
        let createdLocalOID = try await source.oid("refs/heads/feature/from-computer-b")
        let mainHeadAfterNewBranch = try await source.oid("HEAD")
        try require(createdLocalOID == newBranchPlan.restoredHead && mainHeadAfterNewBranch == mainHeadBeforeNewBranch, "受控创建新分支结果异常或影响了原检出分支")
        _ = try await source.checked(["switch", "feature/from-computer-b"])
        _ = try await commit(directory: f.source, file: "A继续开发新分支.txt", content: "followup on A\n", message: "A 在拉回的新分支继续开发", author: localAuthor)
        let pushNewBranchBack = try await f.engine.preparePublish(repositoryIDs: [f.repository.id], targetIDs: [newBranchPlan.target.id])
        try require(pushNewBranchBack.failures.isEmpty && pushNewBranchBack.plans.first?.mode == .incremental && pushNewBranchBack.plans.first?.rewrite.created == 1, "拉回新分支后再次推送未增量复用远端节点")
        let pushedNewBranch = try await f.engine.executePublish(pushNewBranchBack)
        try require(pushedNewBranch.first?.state == .succeeded, "新分支增量回推失败")
        let remoteNewBranchTip = try await GitClient(path: f.remoteA.path, managed: true).oid("refs/heads/feature/from-computer-b")!
        let remoteNewBranchObj = try await GitObjects.commit(remoteNewBranchTip, in: GitClient(path: f.remoteA.path, managed: true))
        try require(remoteNewBranchObj.parents == [bBranchCommit], "新分支增量回推未保留 B 电脑原远端提交作为 parent")
        _ = try await source.checked(["switch", "main"])
        // Verify orphan remote branch is safely blocked without touching source
        _ = try await collaborator.checked(["checkout", "--orphan", "unrelated-orphan"])
        _ = try await collaborator.checked(["rm", "-rf", "."])
        _ = try await commit(directory: other, file: "orphan.txt", content: "orphan\n", message: "orphan root", author: Identity(name: "Other B", email: "b@remote.test"))
        _ = try await collaborator.checked(["push", "--", f.remoteA.path, "HEAD:refs/heads/unrelated-orphan"])
        var orphanBlocked = false
        do {
            _ = try await f.engine.analyzeRemoteBranch(donorTargetID: f.targets[0].id, remoteRef: "refs/heads/unrelated-orphan")
        } catch { orphanBlocked = true }
        try require(orphanBlocked, "无关孤儿分支必须阻断自动恢复")
        _ = try await collaborator.checked(["switch", "main"])
        let compactPlan = try await f.engine.prepareStorageCompaction()
        let compactReceipt = try await f.engine.executeStorageCompaction(compactPlan)
        try require(compactReceipt.state == "succeeded", "包含拉回新分支后的对象库压缩核验未通过")
        checks.append("跨电脑远端新建分支发现、恢复创建、孤儿阻断、压缩核验与双向增量复用")
        _ = try await commit(directory: f.source, file: "共同文件.txt", content: "local conflict\n", message: "本机冲突", author: localAuthor)
        _ = try await commit(directory: other, file: "共同文件.txt", content: "remote conflict\n", message: "远端冲突", author: Identity(name: "Other", email: "other@remote.test"))
        _ = try await collaborator.checked(["push", "--", f.remoteA.path, "HEAD:refs/heads/main"])
        let beforeConflict = try await source.oid("HEAD")
        let conflict = try await f.engine.analyzeSync(targetID: f.targets[0].id)
        try require(conflict.outcome == .conflicts && conflict.conflicts == ["共同文件.txt"], "没有识别隔离冲突")
        let afterConflict = try await source.oid("HEAD")
        let clean = try await source.checked(["status", "--porcelain=v2", "-z"]).stdout
        try require(beforeConflict == afterConflict && clean.isEmpty, "冲突污染了源工作区")
        let afterConfig = try await source.checked(["config", "--local", "--null", "--list"]).stdout
        try require(config == afterConfig, "源 remote / identity 配置改变")
        checks.append("冲突只在 staging，源 HEAD / index / 配置保留")
        let backup = f.root.appendingPathComponent("backup")
        _ = try await f.engine.backup(to: backup); _ = try BridgeEngine.validateBackup(backup)
        checks.append("映射 / 对象 / checkpoint 一致性备份")
        return checks
    }
}
