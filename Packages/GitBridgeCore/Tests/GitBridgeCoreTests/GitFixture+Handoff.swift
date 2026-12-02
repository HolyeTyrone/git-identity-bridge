import Foundation
@testable import GitBridgeCore

extension GitFixture {
    var bAuthor: Identity { Identity(name: "B Dev", email: "dev@b.test") }

    /// A further source repository with the fixture's local identities and one commit.
    func addSource(_ name: String) async throws -> RepositoryRecord {
        let directory = root.appendingPathComponent(name)
        _ = try await git(root).checked(["init", "-b", "main", directory.path])
        let git = git(directory)
        for (key, value) in [("user.name", localCommitter.name), ("user.email", localCommitter.email), ("author.name", localAuthor.name), ("author.email", localAuthor.email),
                             ("committer.name", localCommitter.name), ("committer.email", localCommitter.email), ("core.autocrlf", "false")] {
            _ = try await git.checked(["config", key, value])
        }
        _ = try await commit(at: directory, file: "\(name).txt", content: "\(name)\n", message: "初始提交")
        return try await engine.addRepository(path: directory.path)
    }

    func bTemplate() -> String { root.path + "/B/{repoName}.git" }

    /// The peer's bare repository for `repository`, created on first use.
    @discardableResult func bRemote(_ repository: RepositoryRecord) async throws -> URL {
        let url = root.appendingPathComponent("B/\(repository.name).git")
        if !FileManager.default.fileExists(atPath: url.appendingPathComponent("HEAD").path) {
            try FileSystem.directory(url.deletingLastPathComponent())
            _ = try await git(root).checked(["init", "--bare", "-b", "main", url.path])
        }
        return url
    }

    func makePeer(name: String = "B 电脑") async throws -> PeerProfile {
        try await engine.savePeer(PeerProfile(name: name, initial: HandoffSettings(author: bAuthor, restore: .localDefault, urlTemplate: bTemplate())))
    }

    /// A project with the fixture repository plus `extra` repositories, handed off to a new peer.
    /// `branches` applies to the fixture repository; extra repositories hand off `main`.
    func handedOffProject(extra: [String] = [], branches: [String] = ["refs/heads/main"], publish: Bool = true) async throws
        -> (project: ProjectRecord, peer: PeerProfile, repositories: [RepositoryRecord]) {
        var repositories: [RepositoryRecord] = [repository]
        for name in extra { repositories.append(try await addSource(name)) }
        for repo in repositories { try await bRemote(repo) }
        let project = try await engine.saveProject(ProjectRecord(name: "交接 项目"), repositoryIDs: Set(repositories.map(\.id)))
        let peer = try await makePeer()
        let defaults = try await engine.handoffDefaults(scope: .project(project.id), peerID: peer.id)
        let drafts = repositories.map { HandoffRepositoryDraft(repositoryID: $0.id, selectedBranches: $0.id == repository.id ? branches : ["refs/heads/main"]) }
        _ = try await engine.saveHandoff(scope: .project(project.id), peerID: peer.id, defaults: defaults, repositories: drafts)
        if publish {
            let batch = try await engine.preparePublish(repositoryIDs: repositories.map(\.id))
            let tasks = try await engine.executePublish(batch)
            guard batch.failures.isEmpty, tasks.allSatisfy({ $0.state == .succeeded }) else {
                throw BridgeError.invalid("交接发布失败：\(batch.failures.map(\.reason)) \(tasks.map(\.detail))")
            }
        }
        return (project, try await engine.peer(peer.id), repositories)
    }

    /// Commits on the peer: clone B, switch to (or create) `branch`, commit as `bAuthor`, push.
    @discardableResult func collaboratorCommit(_ repository: RepositoryRecord, branch: String = "main", file: String, content: String) async throws -> String {
        let remote = try await bRemote(repository)
        let directory = root.appendingPathComponent("B 克隆 \(UUID().uuidString)")
        _ = try await git(root).checked(["clone", "--no-local", "--", remote.path, directory.path])
        let git = git(directory, author: bAuthor, committer: bAuthor)
        let exists = try await git.run(["rev-parse", "--verify", "--quiet", "refs/remotes/origin/\(branch)"]).exitCode == 0
        _ = try await git.checked(exists ? ["switch", branch] : ["switch", "-c", branch])
        _ = try await commit(at: directory, file: file, content: content, message: "B: \(file)", author: bAuthor, committer: bAuthor)
        _ = try await git.checked(["push", "--", remote.path, "HEAD:refs/heads/\(branch)"])
        return try await git.oid("HEAD")!
    }

    /// Refs, local config, index and working files of any repository.
    func fingerprint(_ directory: URL) async throws -> String {
        let git = git(directory)
        var data = try await git.checked(["for-each-ref", "--format=%(refname) %(objectname)"]).stdout
        data.append(try await git.checked(["config", "--local", "--null", "--list"]).stdout)
        data.append(try Data(contentsOf: directory.appendingPathComponent(".git/index")))
        for url in FileSystem.files(in: directory).sorted(by: { $0.path < $1.path }) where !url.path.contains("/.git/") {
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                data.append(contentsOf: url.path.utf8); data.append(try Data(contentsOf: url))
            }
        }
        return Codec.digest(data)
    }
}
