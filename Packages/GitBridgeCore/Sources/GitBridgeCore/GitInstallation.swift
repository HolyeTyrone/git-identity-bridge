import Foundation

public struct GitInstallation: Sendable {
    public var executable: String
    public var version: String
    public var verifiedFeatures: [String]
    public var checked: Date

    public static func detect(_ runner: GitRunner) async throws -> GitInstallation {
        guard FileManager.default.isExecutableFile(atPath: runner.executable) else {
            throw BridgeError.unsupported("Git 不可执行：\(runner.executable)。请安装 Command Line Tools 或在设置中选择 Git")
        }
        let version = try await runner.run(["--version"], timeout: 15).checked().text
        let regex = try NSRegularExpression(pattern: #"^git version (\d+)\.(\d+)"#)
        guard let match = regex.firstMatch(in: version, range: NSRange(version.startIndex..., in: version)),
              let majorRange = Range(match.range(at: 1), in: version), let minorRange = Range(match.range(at: 2), in: version),
              let major = Int(version[majorRange]), let minor = Int(version[minorRange]), major > 2 || (major == 2 && minor >= 39) else {
            throw BridgeError.unsupported("需要 Git 2.39+；检测结果：\(version)")
        }
        // Probe actual command capabilities in a fresh local fixture. No source
        // repository, user configuration, credential or network is involved.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("GitBridge-Capability-\(UUID().uuidString)")
        try FileSystem.directory(directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let source = directory.appendingPathComponent("source"), remote = directory.appendingPathComponent("remote.git")
            let root = GitClient(path: directory.path, runner: runner, managed: true)
            _ = try await root.checked(["init", "-b", "main", source.path])
            _ = try await root.checked(["init", "--bare", "-b", "main", remote.path])
            let git = GitClient(path: source.path, runner: runner, managed: true)
            let format = try await git.text(["rev-parse", "--show-object-format"])
            guard format == "sha1" else { throw BridgeError.invalid("默认 object format 异常") }
            _ = try await git.checked(["rev-parse", "--path-format=absolute", "--git-common-dir"])
            let tree = try await git.text(["write-tree"])
            let blob = Data([0, 255, 10, 13, 128, 65])
            let blobOID = try await git.text(["hash-object", "-w", "--stdin"], input: blob)
            let rootCommit = Data("tree \(tree)\nauthor Probe <probe@local.test> 1700000000 +0800\ncommitter Probe <probe@local.test> 1700000000 +0800\n\nGit capability probe\n".utf8)
            let initial = try await GitObjects.writeCommit(rootCommit, in: git)
            let objects = try await GitObjects.batch([initial, blobOID], in: git)
            guard objects.count == 2, objects[0].data == rootCommit, objects[1].data == blob else { throw BridgeError.invalid("二进制对象 round-trip 失败") }
            _ = try await git.checked(["update-ref", "refs/heads/main", initial])
            guard try await git.oid("HEAD") == initial else { throw BridgeError.invalid("ref/OID 核验失败") }
            let status = try await git.checked(["status", "--porcelain=v2", "-z", "--untracked-files=all", "--ignore-submodules=none"]).stdout
            guard try PorcelainV2.issues(status, path: source.path).isEmpty else { throw BridgeError.invalid("porcelain v2 能力异常") }
            _ = try await git.checked(["fsck", "--full", "--no-dangling"])
            let bare = GitClient(path: remote.path, runner: runner, managed: true)
            _ = try await bare.checked(["fetch", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules", "--", source.path, "refs/heads/main:refs/bridge/probe"])
            let stagePath = directory.appendingPathComponent("staging")
            _ = try await root.checked(["clone", "--no-local", "--no-hardlinks", "--no-checkout", "--", source.path, stagePath.path])
            let stage = GitClient(path: stagePath.path, runner: runner, managed: true)
            _ = try await stage.checked(["checkout", "main"])
            let childCommit = Data("tree \(tree)\nparent \(initial)\nauthor Probe <probe@local.test> 1700000001 +0800\ncommitter Probe <probe@local.test> 1700000001 +0800\n\nFF capability probe\n".utf8)
            let child = try await GitObjects.writeCommit(childCommit, in: stage)
            _ = try await stage.checked(["merge", "--ff-only", "--no-edit", "--no-stat", "--", child])
            guard try await stage.oid("HEAD") == child, try await stage.isAncestor(initial, child) else { throw BridgeError.invalid("ff-only / ancestry 能力异常") }
            for option in ["--no-force", "--force-with-lease=refs/heads/main:"] {
                _ = try await stage.checked(["push", "--dry-run", "--porcelain", "--progress", "--no-verify", option, "--", remote.path, "\(child):refs/heads/main"])
            }
            return GitInstallation(executable: runner.executable, version: version, verifiedFeatures: ["porcelain v2 / NUL", "binary cat-file / hash-object", "ref / ancestry / fsck", "isolated fetch / clone", "ff-only merge", "push porcelain / explicit lease (dry-run)"], checked: Date())
        } catch {
            if Task.isCancelled { throw BridgeError.cancelled }
            throw BridgeError.unsupported("Git 命令能力检测失败：\(error.localizedDescription)。请在设置中选择兼容 Git")
        }
    }
}
