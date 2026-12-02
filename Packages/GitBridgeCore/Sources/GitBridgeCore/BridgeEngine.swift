import Foundation

public actor BridgeEngine {
    public nonisolated let root: URL
    public nonisolated let store: BridgeStore
    public nonisolated let runner: GitRunner
    public nonisolated let inspector: RepositoryInspector
    public nonisolated let ssh: SSHProfileService
    let gate: RepositoryGate
    private let directoryLease: DirectoryLease
    private var isClosed = false
    public private(set) var gitInstallation: GitInstallation?

    public init(root: URL, gitExecutable: String = "/usr/bin/git", sshHelper: String? = nil, askpassHelper: String? = nil) throws {
        self.root = FileSystem.canonicalURL(root)
        try FileSystem.directory(self.root)
        directoryLease = try DirectoryLease(root: self.root)
        gate = DirectoryLease.gate(root: self.root)
        store = try BridgeStore(path: self.root.appendingPathComponent("state.sqlite").path)
        runner = GitRunner(executable: gitExecutable); inspector = RepositoryInspector(runner: runner)
        ssh = SSHProfileService(root: self.root, sshHelper: sshHelper, askpassHelper: askpassHelper)
    }
    public func startup() async throws {
        guard !isClosed else { throw BridgeError.invalid("此 engine 已关闭") }
        gitInstallation = try await GitInstallation.detect(runner)
        try await store.integrityCheck(); try await store.recoverInterruptedTasks()
        try await reconcileStorageCleanup()
        await runAutomaticStorageCleanup()
    }
    public func shutdown() async throws {
        let repositories = try await store.repositories(includeHidden: true)
        try await withLocks(repositories.map(\.commonDirectory) + ["configuration"]) {
            await self.closeLease()
        }
    }
    private func closeLease() { isClosed = true; directoryLease.release() }
    public func addRepository(path: String, bookmark: Data? = nil) async throws -> RepositoryRecord {
        var repository = try await inspector.locate(path, bookmark: bookmark)
        guard !repository.path.hasPrefix(root.path + "/"), repository.path != root.path,
              !root.path.hasPrefix(repository.path + "/") else { throw BridgeError.invalid("源工作区与应用隔离目录不能相互包含") }
        if let existing = try await store.repositories(includeHidden: true).first(where: { $0.path == repository.path && $0.commonDirectory == repository.commonDirectory }) {
            repository = existing
            if let bookmark { repository.bookmark = bookmark }
        }
        let resolved = repository
        return try await withLocks([resolved.commonDirectory, "configuration"]) {
            let inspection = try await self.inspector.inspect(resolved, includeHistory: false)
            var saved = resolved; saved.localAuthor = saved.localAuthor ?? inspection.author; saved.localCommitter = saved.localCommitter ?? inspection.committer
            try await self.store.saveRepository(saved); return saved
        }
    }
    public func saveRepository(_ repository: RepositoryRecord) async throws {
        try await validateRef(repository.sourceRef)
        try repository.localAuthor?.validate(); try repository.localCommitter?.validate()
        // A local identity change re-lands handoffs that restore to it (import rules only).
        try await withLocks([repository.commonDirectory, "configuration"]) {
            let targets = try await self.relandLocalDefaultRestore(repository)
            let resolved = targets.isEmpty ? [] : try await self.resolveTargets(targets)
            try await self.store.saveConfiguration(repository: repository, targets: resolved, plans: [])
        }
    }
    public func removeRepository(_ id: UUID) async throws {
        let repository = try await store.repository(id)
        try await withLocks([repository.commonDirectory, "configuration"]) { try await self.store.hideRepository(id) }
    }
    public func inspect(_ id: UUID, historyLimit: Int? = nil, progress: ProgressSink? = nil) async throws -> RepositoryInspection {
        let repository = try await store.repository(id)
        return try await withLocks([repository.commonDirectory]) { try await self.inspector.inspect(repository, historyLimit: historyLimit, progress: progress) }
    }
    public func saveTarget(_ proposed: PublishTarget) async throws -> PublishTarget {
        (try await saveTargets([proposed]))[0]
    }
    public func saveTargets(_ proposed: [PublishTarget]) async throws -> [PublishTarget] {
        guard !proposed.isEmpty else { throw BridgeError.invalid("发布配置为空或包含重复记录") }
        try await validateTargetDrafts(proposed)
        let repositories = try await Array(Set(proposed.map(\.repositoryID))).asyncMap { try await self.store.repository($0) }
        return try await withLocks(repositories.map(\.commonDirectory) + ["configuration"]) {
            let updated = try await self.resolveTargets(proposed)
            try await self.store.saveTargets(updated); return updated
        }
    }
    /// Checks that need no lock: unique ids, URL, rules, name and refs.
    func validateTargetDrafts(_ proposed: [PublishTarget]) async throws {
        guard Set(proposed.map(\.id)).count == proposed.count else { throw BridgeError.invalid("发布配置为空或包含重复记录") }
        for target in proposed {
            _ = try TargetURL.parse(target.url); try target.rules.validate()
            guard !target.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw BridgeError.invalid("请填写发布目标名称") }
            try await validateRef(target.sourceRef); try await validateRef(target.targetRef)
        }
    }
    /// Caller holds the configuration and repository locks: fills key fingerprints, bumps epochs
    /// for URL/ref/rule changes and checks group consistency. Writes nothing.
    func resolveTargets(_ proposed: [PublishTarget]) async throws -> [PublishTarget] {
        let existing = try await store.targets()
        var updated: [PublishTarget] = []
        for var target in proposed {
            if case .ssh = try TargetURL.parse(target.url), target.ssh.mode == .fixed {
                guard let path = target.ssh.keyPath else { throw BridgeError.invalid("固定 profile 需要选择 key 或 agent 公钥") }
                let candidate = try await ssh.publicCandidate(path: path)
                target.ssh.publicFingerprint = candidate.fingerprint
            }
            if let old = existing.first(where: { $0.id == target.id }) {
                guard old.repositoryID == target.repositoryID else { throw BridgeError.invalid("已有 target 不能迁移到另一仓库；请新建独立 target") }
                if old.rules != target.rules || old.url != target.url || old.sourceRef != target.sourceRef || old.targetRef != target.targetRef {
                    target.epochID = UUID(); target.rules.version = max(old.rules.version + 1, target.rules.version)
                } else { target.epochID = old.epochID }
            }
            if target.ssh.mode == .automatic { target.ssh.keyPath = nil; target.ssh.publicFingerprint = nil }
            updated.append(target)
        }
        let merged = existing.filter { old in !updated.contains { $0.id == old.id } } + updated
        var groupBranches: Set<String> = [], destinations: Set<String> = []
        var groupRepositories: [UUID: UUID] = [:]
        for target in merged {
            if let groupID = target.groupID {
                if let repositoryID = groupRepositories[groupID], repositoryID != target.repositoryID { throw BridgeError.invalid("一个发布目标不能跨多个源工作区") }
                groupRepositories[groupID] = target.repositoryID
                guard groupBranches.insert(groupID.uuidString + "#" + target.sourceRef).inserted else { throw BridgeError.invalid("一个发布目标不能重复选择同一源分支") }
            }
            if target.enabled, let groupID = target.groupID {
                let destination = groupID.uuidString + "#" + (try TargetURL.normalized(target.url)) + "#" + target.targetRef
                guard destinations.insert(destination).inserted else { throw BridgeError.invalid("一个发布目标的两个分支指向同一远端分支，请调整目标分支名") }
            }
        }
        return updated
    }
    public func scanBranchHistory(repositoryID: UUID, refs: [String]) async throws -> BranchHistoryScan {
        let repository = try await store.repository(repositoryID)
        let selected = Array(Set(refs)).sorted()
        guard !selected.isEmpty else { return BranchHistoryScan(refs: [], heads: [:], history: [], commitCount: 0) }
        for ref in selected { try await validateRef(ref) }
        return try await withLocks([repository.commonDirectory]) { try await self.inspector.scanBranchHistory(repository, refs: selected) }
    }
    public func preflight(repositoryIDs: [UUID], progress: ProgressSink? = nil) async throws -> [SourceSnapshot] {
        let repositories = try await repositoryIDs.asyncMap { try await self.store.repository($0) }
        return try await withLocks(repositories.map(\.commonDirectory)) { try await self.inspector.preflight(repositories, progress: progress) }
    }
    func validateRef(_ ref: String) async throws {
        guard ref.hasPrefix("refs/heads/"), !ref.contains("\0") else { throw BridgeError.invalid("V1 按显式 refs/heads/ 分支同步") }
        _ = try await runner.run(["check-ref-format", ref]).checked()
    }
    /// Branch names and OIDs of the source repository, read without copying any objects.
    func localBranchHeads(_ git: GitClient) async throws -> [String: String] {
        var heads: [String: String] = [:]
        for line in try await git.text(["for-each-ref", "--format=%(refname) %(objectname)", "refs/heads/"]).split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let oid = String(parts[1]); try ObjectID.validate(oid)
            heads[String(parts[0])] = oid
        }
        return heads
    }
    /// A branch that does not exist yet must be creatable by plain `git branch`: a valid branch
    /// name (not only a valid refname) and no directory/file conflict with existing branches.
    func validateNewLocalBranch(_ ref: String, existing: Set<String>) async throws {
        try await validateRef(ref)
        let name = String(ref.dropFirst("refs/heads/".count))
        guard !existing.contains(ref) else { throw BridgeError.stale("源工作区已存在分支 \(name)，停止覆盖创建；请重新分析") }
        let formatted = try await runner.run(["check-ref-format", "--branch", name])
        guard formatted.exitCode == 0, formatted.text == name else {
            throw BridgeError.invalid("“\(name)” 不能作为本机分支名创建，请选择其他本机分支名")
        }
        if let conflict = existing.sorted().first(where: { $0.hasPrefix(ref + "/") || ref.hasPrefix($0 + "/") }) {
            throw BridgeError.invalid("本机分支 \(conflict.dropFirst("refs/heads/".count)) 与新分支 \(name) 路径冲突（Git 不能同时存在 a 与 a/b），请选择其他本机分支名")
        }
    }
    /// Best-effort removal of an analysis-scoped ref namespace; survives task cancellation.
    func removeAnalysisRefs(_ namespace: String, in git: GitClient, log: TaskLog) async {
        let failure: String? = await Task.detached {
            do {
                let refs = try await git.text(["for-each-ref", "--format=%(refname)", namespace]).split(separator: "\n").map(String.init)
                guard !refs.isEmpty else { return nil }
                let commands = ["start"] + refs.map { "delete \($0)" } + ["prepare", "commit"]
                _ = try await git.checked(["update-ref", "--stdin"], input: Data((commands.joined(separator: "\n") + "\n").utf8))
                return nil
            } catch { return error.localizedDescription }
        }.value
        if let failure { log.emit(ProgressEvent(stage: "清理临时 ref", message: "未能删除 \(namespace)：\(failure)")) }
    }
    func withLocks<T: Sendable>(_ keys: [String], body: @Sendable () async throws -> T) async throws -> T {
        guard !isClosed else { throw BridgeError.invalid("此 engine 已关闭") }
        let ordered = Array(Set(keys)).sorted()
        var acquired: [String] = []
        do {
            for key in ordered { try await gate.acquire(key); acquired.append(key) }
            guard !isClosed else { throw BridgeError.invalid("此 engine 已关闭") }
            let result = try await body()
            for key in acquired.reversed() { await gate.release(key) }; return result
        } catch {
            for key in acquired.reversed() { await gate.release(key) }; throw error
        }
    }
    func records(for snapshots: [SourceSnapshot]) async throws -> [RepositoryRecord] {
        try await snapshots.asyncMap { snapshot in
            var repository = try await self.store.repository(snapshot.repositoryID); repository.sourceRef = snapshot.selectedRef; return repository
        }
    }
    func sourceURL(_ id: UUID) -> URL { root.appendingPathComponent("repositories/\(id.uuidString)/source.git") }
    func publishURL(_ target: PublishTarget, epochID: UUID? = nil) -> URL {
        root.appendingPathComponent("repositories/\(target.repositoryID.uuidString)/targets/\(target.id.uuidString)/\((epochID ?? target.epochID).uuidString)/publish.git")
    }
    func stagingURL(_ id: UUID) -> URL { root.appendingPathComponent("staging/\(id.uuidString)/merge") }
    func managedGit(_ path: URL, authentication: PreparedAuthentication? = nil, extraConfig: [String] = []) -> GitClient {
        GitClient(path: path.path, runner: runner, managed: true, environment: authentication?.environment ?? [:], extraConfig: (authentication?.config ?? []) + extraConfig)
    }
    func ensureBare(_ path: URL, format: String) async throws {
        guard format == "sha1" || format == "sha256" else { throw BridgeError.unsupported("不支持此 Git object format") }
        if FileManager.default.fileExists(atPath: path.appendingPathComponent("HEAD").path) {
            guard try await managedGit(path).text(["rev-parse", "--show-object-format"]) == format else { throw BridgeError.mapping("隔离仓库 object format 与源不一致") }; return
        }
        try FileSystem.directory(path)
        _ = try await managedGit(path).checked(["init", "--bare", "--object-format=\(format)", "."])
    }
    func snapshotSource(_ repository: RepositoryRecord, expected: SourceSnapshot) async throws -> GitClient {
        let source = sourceURL(repository.id)
        let original = GitClient(path: repository.path, runner: runner)
        let format = try await original.text(["rev-parse", "--show-object-format"])
        try await ensureBare(source, format: format)
        let git = managedGit(source)
        _ = try await git.checked(["fetch", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules", "--", repository.path, "+\(expected.selectedRef):refs/heads/canonical"])
        guard try await git.oid("refs/heads/canonical") == expected.selectedOID else { throw BridgeError.stale("复制源对象期间分支发生变化，计划已失效") }
        return git
    }

    func validateCanonicalContinuity(_ checkpoint: SyncCheckpoint, localHead: String, source: GitClient) async throws {
        let anchors = checkpoint.localHeadAtSync == checkpoint.canonicalAnchor
            ? [checkpoint.localHeadAtSync] : [checkpoint.localHeadAtSync, checkpoint.canonicalAnchor]
        for anchor in anchors {
            guard try await source.oid(anchor) == anchor else {
                throw BridgeError.mapping("同步基线的本机提交对象不可用。请从完整同步备份恢复对象库，在独立目录核对源分支；不要删除现有 map/checkpoint。")
            }
            guard try await source.isAncestor(anchor, localHead) else {
                throw BridgeError.stale("源分支已不再包含上次同步后的本机历史（reset/rebase 或更换克隆）。如果这是你主动修改的历史，可在发布预览中选择“用当前本机历史覆盖远端…”，核对范围后明确确认。需要恢复旧历史时，请在“任务与恢复”查看最近应用记录，用恢复 bundle 在新目录核对。现有 map/checkpoint 保留。")
            }
        }
    }
    func remoteHead(_ target: PublishTarget, git: GitClient) async throws -> String? {
        if case .local(let path) = try TargetURL.parse(target.url) {
            guard !path.hasPrefix(root.path + "/"), path != root.path else { throw BridgeError.invalid("不能把应用对象库作为发布目标") }
            let remote = GitClient(path: path, runner: runner, managed: true)
            guard try await remote.text(["rev-parse", "--is-bare-repository"]) == "true" else { throw BridgeError.invalid("本地发布目标必须是独立 bare remote，源工作区不能作为发布服务") }
        }
        let output = try await git.checked(["ls-remote", "--refs", "--", target.url, target.targetRef], timeout: 60).text
        var head: String?
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1)
            if parts.count == 2 && parts[1] == target.targetRef {
                guard head == nil else { throw BridgeError.invalid("远端 ref 查询重复") }
                let oid = String(parts[0]); try ObjectID.validate(oid); head = oid
            }
        }
        return head
    }
    func remoteHeads(url: String, git: GitClient) async throws -> [String: String] {
        if case .local(let path) = try TargetURL.parse(url) {
            guard !path.hasPrefix(root.path + "/"), path != root.path else { throw BridgeError.invalid("不能把应用对象库作为发布目标") }
            let remote = GitClient(path: path, runner: runner, managed: true)
            guard try await remote.text(["rev-parse", "--is-bare-repository"]) == "true" else { throw BridgeError.invalid("本地发布目标必须是独立 bare remote，源工作区不能作为发布服务") }
        }
        let output = try await git.checked(["ls-remote", "--heads", "--", url], timeout: 60).text
        var heads: [String: String] = [:]
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let oid = String(parts[0]), ref = String(parts[1])
            guard ref.hasPrefix("refs/heads/") else { continue }
            try ObjectID.validate(oid)
            heads[ref] = oid
        }
        return heads
    }
    func fetchRemote(_ target: PublishTarget, expected: String, git: GitClient, ref: String) async throws {
        _ = try await git.checked(["fetch", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules", "--", target.url, "+\(target.targetRef):\(ref)"], timeout: 180)
        guard try await git.oid(ref) == expected else { throw BridgeError.stale("远端在查询后发生变化，请重新生成计划") }
    }
    func updateTask(_ id: UUID, state: TaskState, detail: String) async throws -> BridgeTask {
        var task = try await store.task(id); task.state = state; task.detail = Redactor.clean(detail); task.updated = Date()
        try await store.saveTask(task); return task
    }
    public func diagnostic(targetID: UUID, progress: ProgressSink? = nil) async throws -> SSHDiagnostic {
        let target = try await store.target(targetID), repository = try await store.repository(target.repositoryID)
        return try await withLocks([repository.commonDirectory]) {
            let auth = try await self.ssh.prepare(target: target, source: repository, runner: self.runner)
            let path = self.root.appendingPathComponent("diagnostics/\(target.id.uuidString).git")
            try await self.ensureBare(path, format: "sha1")
            let git = await self.managedGit(path, authentication: auth)
            let decoder = ProgressDecoder(sink: progress)
            let result = try await git.run(["ls-remote", "--refs", "--", target.url, target.targetRef], timeout: 60, onOutput: { decoder.consume(stream: $0, data: $1) })
            decoder.finish()
            let diagnostic = SSHDiagnostic(id: target.id, targetID: target.id, configured: auth.display, boundFingerprint: target.ssh.publicFingerprint,
                                           acceptedFingerprints: self.ssh.acceptedFingerprints(String(decoding: result.stderr, as: UTF8.self)), readAccess: result.exitCode == 0,
                                           detail: result.exitCode == 0 ? "Git 读取权限已验证；写入权限以实际 push 结果为准" : Redactor.clean(String(decoding: result.stderr, as: UTF8.self)), checked: Date())
            try await self.store.savePlan(diagnostic, id: target.id, kind: "ssh-diagnostic"); return diagnostic
        }
    }
}

extension Array where Element: Sendable {
    func asyncMap<T: Sendable>(_ transform: @Sendable (Element) async throws -> T) async rethrows -> [T] {
        var output: [T] = []; for element in self { output.append(try await transform(element)) }; return output
    }
}
