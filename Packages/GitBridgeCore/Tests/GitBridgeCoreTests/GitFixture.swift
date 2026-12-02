import Foundation
@testable import GitBridgeCore

final class GitFixture: @unchecked Sendable {
    let root: URL
    let source: URL
    let remoteA: URL
    let remoteB: URL
    let state: URL
    let engine: BridgeEngine
    var repository: RepositoryRecord!
    var tick = 0
    let localAuthor = Identity(name: "本机 Author", email: "author@local.test")
    let localCommitter = Identity(name: "本机 Committer", email: "committer@local.test")
    let publicAuthor = Identity(name: "Public Author A", email: "author@a.test")
    let publicCommitter = Identity(name: "Public Committer A", email: "committer@a.test")

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("GitBridge 回归 空格;$-\(UUID().uuidString)")
        source = root.appendingPathComponent("源 工作区")
        remoteA = root.appendingPathComponent("发布 A.git")
        remoteB = root.appendingPathComponent("发布 B.git")
        state = root.appendingPathComponent("应用状态")
        try FileSystem.directory(root)
        engine = try BridgeEngine(root: state)
    }
    static func make() async throws -> GitFixture {
        let fixture = try GitFixture()
        let rootGit = GitClient(path: fixture.root.path, managed: true)
        _ = try await rootGit.checked(["init", "-b", "main", fixture.source.path])
        for remote in [fixture.remoteA, fixture.remoteB] { _ = try await rootGit.checked(["init", "--bare", "-b", "main", remote.path]) }
        let git = fixture.git(fixture.source)
        for (key, value) in [("user.name", fixture.localCommitter.name), ("user.email", fixture.localCommitter.email), ("author.name", fixture.localAuthor.name), ("author.email", fixture.localAuthor.email), ("committer.name", fixture.localCommitter.name), ("committer.email", fixture.localCommitter.email), ("core.autocrlf", "false")] {
            _ = try await git.checked(["config", key, value])
        }
        _ = try await fixture.commit(at: fixture.source, file: "共同 文件.txt", content: "base\n", message: "原始提交")
        fixture.repository = try await fixture.engine.addRepository(path: fixture.source.path)
        try await fixture.engine.startup()
        return fixture
    }
    deinit { try? FileManager.default.removeItem(at: root) }
    func git(_ directory: URL, author: Identity? = nil, committer: Identity? = nil) -> GitClient {
        let author = author ?? localAuthor, committer = committer ?? localCommitter
        return GitClient(path: directory.path, managed: true, environment: ["GIT_AUTHOR_NAME": author.name, "GIT_AUTHOR_EMAIL": author.email,
                                                                          "GIT_COMMITTER_NAME": committer.name, "GIT_COMMITTER_EMAIL": committer.email,
                                                                          "GIT_AUTHOR_DATE": "\(1700000000 + tick) +0800", "GIT_COMMITTER_DATE": "\(1700000000 + tick + 10) -0530"])
    }
    @discardableResult func commit(at directory: URL, file: String, content: String, message: String = "新增开发", author: Identity? = nil, committer: Identity? = nil) async throws -> String {
        tick += 1
        try FileSystem.write(Data(content.utf8), to: directory.appendingPathComponent(file))
        let git = git(directory, author: author, committer: committer)
        _ = try await git.checked(["add", "--", file]); _ = try await git.checked(["commit", "--no-gpg-sign", "-m", message])
        return try await git.oid("HEAD")!
    }
    func target(remote: URL? = nil, name: String = "目标 A", author: Identity? = nil, committer: Identity? = nil, branch: String = "main") async throws -> PublishTarget {
        let rules = IdentityRules(author: .unify(author ?? publicAuthor), committer: .unify(committer ?? publicCommitter), importAuthor: .unify(localAuthor), importCommitter: .unify(localCommitter))
        return try await engine.saveTarget(PublishTarget(repositoryID: repository.id, name: name, url: (remote ?? remoteA).path, sourceRef: "refs/heads/\(branch)", targetRef: "refs/heads/\(branch)", rules: rules))
    }
    func publish(_ target: PublishTarget? = nil) async throws -> PublishBatch {
        let batch = try await engine.preparePublish(repositoryIDs: [repository.id], targetIDs: target.map { Set([$0.id]) })
        let tasks = try await engine.executePublish(batch)
        guard tasks.allSatisfy({ $0.state == .succeeded }), batch.failures.isEmpty else { throw BridgeError.invalid("fixture 发布失败：\(tasks.map(\.detail)) \(batch.failures.map(\.reason))") }
        return batch
    }
    func collaborator(remote: URL? = nil) async throws -> URL {
        let destination = root.appendingPathComponent("另一电脑 \(UUID().uuidString)")
        _ = try await git(root).checked(["clone", "--no-local", "--", (remote ?? remoteA).path, destination.path])
        _ = try await git(destination).checked(["config", "user.name", "Collaborator"])
        _ = try await git(destination).checked(["config", "user.email", "collab@remote.test"])
        return destination
    }
    func pushCollaborator(_ directory: URL, remote: URL? = nil, branch: String = "main") async throws {
        _ = try await git(directory).checked(["push", "--", (remote ?? remoteA).path, "HEAD:refs/heads/\(branch)"])
    }
    /// HEAD (symbolic + OID), index and working files; refs are excluded so other branches may move.
    func worktreeFingerprint(_ directory: URL) async throws -> String {
        let git = git(directory)
        var data = Data(try await git.run(["symbolic-ref", "-q", "HEAD"]).text.utf8)
        data.append(contentsOf: (try await git.oid("HEAD") ?? "").utf8)
        data.append(try Data(contentsOf: directory.appendingPathComponent(".git/index")))
        for url in FileSystem.files(in: directory).sorted(by: { $0.path < $1.path }) where !url.path.contains("/.git/") {
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                data.append(contentsOf: url.path.utf8); data.append(try Data(contentsOf: url))
            }
        }
        return Codec.digest(data)
    }
    func sourceFingerprint() async throws -> String {
        let git = git(source)
        var data = try await git.checked(["for-each-ref", "--format=%(refname) %(objectname)"]).stdout
        data.append(try await git.checked(["config", "--local", "--null", "--list"]).stdout)
        data.append(try Data(contentsOf: source.appendingPathComponent(".git/index")))
        for url in FileSystem.files(in: source).sorted(by: { $0.path < $1.path }) where !url.path.contains("/.git/") {
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                data.append(contentsOf: url.path.utf8); data.append(try Data(contentsOf: url))
            }
        }
        return Codec.digest(data)
    }
}

