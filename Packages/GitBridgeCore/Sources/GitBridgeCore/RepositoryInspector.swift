import Foundation

public enum PorcelainV2 {
    public static func issues(_ bytes: Data, path: String) throws -> [PreflightIssue] {
        let records = bytes.split(separator: 0, omittingEmptySubsequences: true)
        var result: [PreflightIssue] = [], index = 0
        while index < records.count {
            let record = records[index]; index += 1
            guard let kind = record.first else { continue }
            if kind == 35 || kind == 33 { continue }
            if kind == 63 {
                result.append(PreflightIssue(path: path, reason: "未忽略的 untracked 文件", file: String(decoding: record.dropFirst(2), as: UTF8.self)))
                continue
            }
            let fieldCount: Int
            switch kind { case 49: fieldCount = 8; case 50: fieldCount = 9; case 117: fieldCount = 10; default: throw BridgeError.invalid("未知 porcelain v2 记录类型") }
            let fields = record.split(separator: 32, maxSplits: fieldCount, omittingEmptySubsequences: false)
            guard fields.count == fieldCount + 1 else { throw BridgeError.invalid("porcelain v2 记录被截断") }
            let file = String(decoding: fields[fieldCount], as: UTF8.self)
            if kind == 50 { guard index < records.count else { throw BridgeError.invalid("rename 缺少原始文件名") }; index += 1 }
            let xy = Array(fields[1]), sub = String(decoding: fields[2], as: UTF8.self)
            if kind == 117 { result.append(PreflightIssue(path: path, reason: "未解决的 Git 冲突", file: file)); continue }
            if xy.first != 46 { result.append(PreflightIssue(path: path, reason: "staged 改动", file: file)) }
            if xy.count > 1 && xy[1] != 46 { result.append(PreflightIssue(path: path, reason: "unstaged 改动", file: file)) }
            if sub.hasPrefix("S") && sub.dropFirst().contains(where: { $0 != "." }) { result.append(PreflightIssue(path: path, reason: "dirty submodule", file: file)) }
        }
        return result
    }
}

public actor RepositoryInspector {
    public nonisolated let runner: GitRunner
    private var verifiedHistory: [String: (head: String, findings: [String])] = [:]
    public init(runner: GitRunner = GitRunner()) { self.runner = runner }
    private func canonical(_ path: String) -> String { FileSystem.canonicalURL(URL(fileURLWithPath: path)).path }

    public func locate(_ path: String, bookmark: Data? = nil) async throws -> RepositoryRecord {
        let real = canonical(path)
        let git = GitClient(path: real, runner: runner)
        let location = try await git.text(["rev-parse", "--show-toplevel", "--path-format=absolute", "--git-dir", "--git-common-dir", "--is-bare-repository"]).split(separator: "\n").map(String.init)
        guard location.count == 4 else { throw BridgeError.invalid("Git 目录查询结果不完整") }
        guard location[3] == "false" else { throw BridgeError.unsupported("V1 需要普通 Git 工作区，bare 目录仅可作为发布目标") }
        let branch = try await git.run(["symbolic-ref", "-q", "HEAD"]).text
        return RepositoryRecord(path: canonical(location[0]), gitDirectory: canonical(location[1]), commonDirectory: canonical(location[2]), sourceRef: branch.isEmpty ? "refs/heads/main" : branch, bookmark: bookmark)
    }
    public func inspect(_ repository: RepositoryRecord, historyLimit: Int? = nil, includeHistory: Bool = true, includeDetails: Bool = true, progress: ProgressSink? = nil) async throws -> RepositoryInspection {
        progress?(ProgressEvent(stage: "工作区检查", message: "\(repository.name)：读取状态、HEAD、index 与配置"))
        let current = try await locate(repository.path)
        guard current.path == repository.path, current.commonDirectory == repository.commonDirectory, current.gitDirectory == repository.gitDirectory else {
            throw BridgeError.stale("目录位置或 git common directory 已变化，请重新添加")
        }
        let rawGit = GitClient(path: repository.path, runner: runner)
        let config = try await rawGit.checked(["config", "--null", "--list", "--show-origin"]).stdout
        var safeConfigs: [String] = []
        let filterNames = try await rawGit.run(["config", "--name-only", "--get-regexp", "^filter\\..*\\.(clean|smudge|process)$"]).text
        for key in filterNames.split(separator: "\n") {
            let pieces = key.split(separator: ".")
            guard pieces.count >= 3 else { continue }
            let name = pieces.dropFirst().dropLast().joined(separator: ".")
            guard name.allSatisfy({ $0.isLetter || $0.isNumber || "_-.".contains($0) }) else { throw BridgeError.unsupported("无法安全隔离 filter 配置名称") }
            safeConfigs += ["filter.\(name).clean=", "filter.\(name).smudge=", "filter.\(name).process=", "filter.\(name).required=false"]
        }
        let git = GitClient(path: repository.path, runner: runner, extraConfig: safeConfigs)
        let status = try await git.checked(["status", "--porcelain=v2", "-z", "--untracked-files=all", "--ignore-submodules=none"]).stdout
        var issues = try PorcelainV2.issues(status, path: repository.path)
        let markers = ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_LOG", "rebase-apply", "rebase-merge", "sequencer", "index.lock", "HEAD.lock", "config.lock", "packed-refs.lock", "shallow.lock"]
        let gitPaths = try await git.text(["rev-parse", "--path-format=absolute"] + (markers + ["index", "info/grafts", "info/attributes"]).flatMap { ["--git-path", $0] }).split(separator: "\n").map(String.init)
        guard gitPaths.count == markers.count + 3 else { throw BridgeError.invalid("Git 工作区路径查询结果不完整") }
        for (marker, markerPath) in zip(markers, gitPaths) {
            if FileManager.default.fileExists(atPath: markerPath) { issues.append(PreflightIssue(path: repository.path, reason: "进行中的 Git 操作或锁：\(marker)")) }
        }
        let refsPath = URL(fileURLWithPath: repository.commonDirectory).appendingPathComponent("refs")
        for url in FileSystem.files(in: refsPath) where url.pathExtension == "lock" {
            issues.append(PreflightIssue(path: repository.path, reason: "ref 锁：\(url.lastPathComponent)"))
        }
        let head = try await git.oid("HEAD")
        let selected = try await git.oid(repository.sourceRef)
        let branchResult = try await git.run(["symbolic-ref", "-q", "HEAD"])
        let branch = branchResult.exitCode == 0 ? branchResult.text : nil
        let indexData = (try? Data(contentsOf: URL(fileURLWithPath: gitPaths[markers.count]))) ?? Data()
        let identityEnvironment = ProcessInfo.processInfo.environment.filter { ["GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL", "EMAIL"].contains($0.key) }
        let identityGit = GitClient(path: repository.path, runner: runner, environment: identityEnvironment)
        let authorResult = try await identityGit.run(["var", "GIT_AUTHOR_IDENT"])
        let committerResult = try await identityGit.run(["var", "GIT_COMMITTER_IDENT"])
        let author = authorResult.exitCode == 0 ? try? CommitIdentityField(Data(authorResult.text.utf8)).identity : nil
        let committer = committerResult.exitCode == 0 ? try? CommitIdentityField(Data(committerResult.text.utf8)).identity : nil
        let origins = includeDetails ? try await rawGit.run(["config", "--show-origin", "--show-scope", "--get-regexp", "^(user|author|committer)\\.(name|email)$"]).text.split(separator: "\n").map(String.init) : []
        let snapshot = SourceSnapshot(repositoryID: repository.id, path: repository.path, commonDirectory: repository.commonDirectory,
                                      branch: branch, head: head, selectedRef: repository.sourceRef, selectedOID: selected,
                                      indexDigest: Codec.digest(indexData), configDigest: Codec.digest(config + Data((author?.display ?? "").utf8) + Data((committer?.display ?? "").utf8)))
        var remotes: [RemoteInfo] = []
        let names = includeDetails ? try await rawGit.text(["remote"]).split(separator: "\n").map(String.init) : []
        for name in names {
            func configured(_ key: String) async throws -> [String] {
                let data = try await rawGit.run(["config", "--null", "--get-all", key]).stdout
                return data.split(separator: 0).map { Redactor.clean(String(decoding: $0, as: UTF8.self)) }
            }
            let fetch = try await configured("remote.\(name).url"), push = try await configured("remote.\(name).pushurl")
            let effectiveFetch = try await rawGit.run(["remote", "get-url", "--all", name]).text.split(separator: "\n").map { Redactor.clean(String($0)) }
            let effectivePush = try await rawGit.run(["remote", "get-url", "--push", "--all", name]).text.split(separator: "\n").map { Redactor.clean(String($0)) }
            remotes.append(RemoteInfo(name: name, fetchConfigured: fetch, pushConfigured: push, fetchEffective: effectiveFetch, pushEffective: effectivePush))
        }
        var capabilities: [String] = []
        if try await git.text(["rev-parse", "--is-shallow-repository"]) == "true" { capabilities.append("shallow：需先补齐历史") }
        let partial = try await rawGit.run(["config", "--get", "extensions.partialClone"]).text
        let promisor = try await rawGit.run(["config", "--get-regexp", "^remote\\..*\\.promisor$"]).text
        if !partial.isEmpty || !promisor.isEmpty { capabilities.append("partial clone：需补齐对象") }
        if !(try await git.text(["for-each-ref", "--format=%(refname)", "refs/replace/"])).isEmpty { capabilities.append("Git replace refs：不能套用虚拟历史") }
        if FileManager.default.fileExists(atPath: gitPaths[markers.count + 1]) { capabilities.append("Git grafts：需解除虚拟历史") }
        if try await rawGit.run(["config", "--bool", "--get", "core.sparseCheckout"]).text == "true" { capabilities.append("sparse checkout：V1 需完整工作区") }
        if !filterNames.isEmpty { capabilities.append("外部 Git filter（包括 LFS）：尚未验证 checkout/迁移等价性") }
        if !(try await rawGit.run(["config", "--get-regexp", "^merge\\..*\\.driver$"]).text).isEmpty { capabilities.append("自定义 merge driver：需先验证配置等价性") }
        if !(try await rawGit.run(["config", "--get", "uploadpack.packObjectsHook"]).text).isEmpty { capabilities.append("自定义 upload-pack hook：V1 不执行未验证的项目脚本") }
        if (try? Data(contentsOf: URL(fileURLWithPath: gitPaths[markers.count + 2])).isEmpty) == false { capabilities.append("源 info/attributes：需验证隔离 checkout 配置等价") }
        if !(try await rawGit.run(["config", "--get", "core.attributesFile"]).text).isEmpty { capabilities.append("外部 core.attributesFile：需验证隔离 checkout 配置等价") }
        let configHome = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config")
        if (try? Data(contentsOf: configHome.appendingPathComponent("git/attributes")).isEmpty) == false { capabilities.append("全局 Git attributes：需验证隔离 checkout 配置等价") }
        if let selected, !capabilities.isEmpty {
            let treeEntries = try await git.checked(["ls-tree", "-r", "-z", selected]).stdout.split(separator: 0)
            if treeEntries.contains(where: { $0.starts(with: Data("160000 ".utf8)) }) {
                capabilities.append("gitlink/submodule：V1 不迁移子仓库对象")
            }
            let attributeIDs = treeEntries.compactMap { entry -> String? in
                guard let tab = entry.firstIndex(of: 9) else { return nil }
                let path = String(decoding: entry[entry.index(after: tab)...], as: UTF8.self)
                guard path == ".gitattributes" || path.hasSuffix("/.gitattributes") || path == ".lfsconfig" else { return nil }
                return String(decoding: entry[..<tab], as: UTF8.self).split(separator: " ").last.map(String.init)
            }
            for object in try await GitObjects.batch(attributeIDs, in: git) {
                let text = String(decoding: object.data, as: UTF8.self)
                if text.contains("filter=") { capabilities.append("历史属性包含外部 filter / LFS") }
                if text.range(of: #"\bmerge=(?!text\b|binary\b|union\b)[^\s]+"#, options: .regularExpression) != nil {
                    capabilities.append("历史属性包含自定义 merge driver")
                }
            }
        }
        if let selected, capabilities.isEmpty {
            if let verified = verifiedHistory[repository.commonDirectory], verified.head == selected {
                capabilities += verified.findings
                progress?(ProgressEvent(stage: "历史能力检查", message: "\(repository.name)：复用已验证历史"))
            } else {
                let findings = try await HistoryCapabilities.scan(head: selected, git: git, progress: progress)
                try Task.checkCancellation()
                verifiedHistory[repository.commonDirectory] = (selected, findings)
                capabilities += findings
            }
        }
        let branchNames = includeDetails ? try await git.text(["for-each-ref", "--format=%(refname)", "refs/heads/"]).split(separator: "\n").map(String.init) : []
        var history: [HistoryIdentity] = [], count = 0
        if let selected, includeHistory, capabilities.allSatisfy({ !$0.contains("partial") && !$0.contains("shallow") }) {
            var ids = try await GitObjects.commits(selected, in: git); count = ids.count
            if let historyLimit { ids = Array(ids.suffix(historyLimit)) }
            var aggregate: [String: HistoryIdentity] = [:]
            for start in stride(from: 0, to: ids.count, by: 128) {
                try Task.checkCancellation()
                for object in try await GitObjects.batch(Array(ids[start..<min(start + 128, ids.count)]), in: git) {
                    guard object.type == "commit" else { throw BridgeError.invalid("历史包含非 commit 对象") }
                    let commit = try CommitObject(data: object.data)
                    for (role, identity, timestamp) in Self.historyFields(commit) {
                        let key = role + "\0" + identity.name + "\0" + identity.email
                        if var old = aggregate[key] { old.count += 1; old.firstTimestamp = min(old.firstTimestamp, timestamp); old.lastTimestamp = max(old.lastTimestamp, timestamp); aggregate[key] = old }
                        else { aggregate[key] = HistoryIdentity(identity: identity, role: role, count: 1, firstTimestamp: timestamp, lastTimestamp: timestamp, sampleOID: object.oid) }
                    }
                }
                progress?(ProgressEvent(stage: "历史身份统计", message: "\(repository.name)：\(min(start + 128, ids.count))/\(ids.count) commits", fraction: Double(min(start + 128, ids.count)) / Double(ids.count)))
            }
            history = aggregate.values.sorted { $0.count > $1.count }
        } else if let selected, includeDetails { count = Int(try await git.text(["rev-list", "--count", selected])) ?? 0 }
        return RepositoryInspection(repository: repository, snapshot: snapshot, issues: issues, capabilities: Array(Set(capabilities)).sorted(), remotes: remotes,
                                    author: author, committer: committer, identitySources: origins + identityEnvironment.keys.sorted().map { "environment：\($0)" }, branches: branchNames, history: history, commitCount: count)
    }
    private static func historyFields(_ commit: CommitObject) -> [(String, Identity, Int64)] {
        [("Author", commit.author.identity, commit.author.timestamp), ("Committer", commit.committer.identity, commit.committer.timestamp)] +
        Set(commit.coAuthors.identities).map { ("Co-Author", $0, commit.author.timestamp) }
    }

    public func scanBranchHistory(_ repository: RepositoryRecord, refs: [String]) async throws -> BranchHistoryScan {
        let current = try await locate(repository.path)
        guard current.path == repository.path, current.commonDirectory == repository.commonDirectory else { throw BridgeError.stale("源目录位置已变化，请重新定位") }
        let git = GitClient(path: repository.path, runner: runner)
        guard try await git.text(["rev-parse", "--is-shallow-repository"]) == "false",
              try await git.run(["config", "--get", "extensions.partialClone"]).text.isEmpty,
              try await git.run(["config", "--get-regexp", "^remote\\..*\\.promisor$"]).text.isEmpty else {
            throw BridgeError.unsupported("分支历史不完整：请先补齐 shallow/partial clone")
        }
        var heads: [String: String] = [:]
        for ref in refs {
            guard let head = try await git.oid(ref) else { throw BridgeError.stale("分支已不存在或尚无提交：\(ref)") }
            heads[ref] = head
        }
        let ids = try await git.text(["rev-list", "--topo-order", "--reverse"] + Array(Set(heads.values)).sorted() + ["--"]).split(separator: "\n").map(String.init)
        var aggregate: [String: HistoryIdentity] = [:]
        for start in stride(from: 0, to: ids.count, by: 128) {
            try Task.checkCancellation()
            let objects = try await GitObjects.batch(Array(ids[start..<min(start + 128, ids.count)]), in: git)
            for object in objects {
                guard object.type == "commit" else { throw BridgeError.invalid("分支历史包含非 commit 对象") }
                let commit = try CommitObject(data: object.data)
                for (role, identity, timestamp) in Self.historyFields(commit) {
                    let key = role + "\0" + identity.name + "\0" + identity.email
                    if var old = aggregate[key] {
                        old.count += 1; old.firstTimestamp = min(old.firstTimestamp, timestamp); old.lastTimestamp = max(old.lastTimestamp, timestamp); aggregate[key] = old
                    } else { aggregate[key] = HistoryIdentity(identity: identity, role: role, count: 1, firstTimestamp: timestamp, lastTimestamp: timestamp, sampleOID: object.oid) }
                }
            }
        }
        // Don't show an exact-looking identity list if a branch moved during the scan.
        for (ref, head) in heads {
            guard try await git.oid(ref) == head else { throw BridgeError.stale("扫描期间分支发生变化，请重新扫描") }
        }
        let history = aggregate.values.sorted { $0.count == $1.count ? $0.id < $1.id : $0.count > $1.count }
        return BranchHistoryScan(refs: refs, heads: heads, history: history, commitCount: ids.count)
    }
    public func preflight(_ repositories: [RepositoryRecord], progress: ProgressSink? = nil) async throws -> [SourceSnapshot] {
        var snapshots: [SourceSnapshot] = [], allIssues: [PreflightIssue] = []
        for repository in repositories {
            try Task.checkCancellation()
            do {
                let inspection = try await inspect(repository, includeHistory: false, includeDetails: false, progress: progress)
                snapshots.append(inspection.snapshot); allIssues += inspection.issues
                allIssues += inspection.capabilities.map { PreflightIssue(path: repository.path, reason: $0) }
                if inspection.snapshot.selectedOID == nil { allIssues.append(PreflightIssue(path: repository.path, reason: "选中分支无 commit；请产生首个提交或选择已有分支")) }
            } catch {
                try Task.checkCancellation()
                allIssues.append(PreflightIssue(path: repository.path, reason: error.localizedDescription))
            }
        }
        guard allIssues.isEmpty else { throw BridgeError.blocked(allIssues) }
        return snapshots
    }
    public func revalidate(_ snapshots: [SourceSnapshot], repositories: [RepositoryRecord], progress: ProgressSink? = nil) async throws {
        progress?(ProgressEvent(stage: "源工作区复核", message: "重新检查整批工作区，核对 branch / HEAD / index / config"))
        let now = try await preflight(repositories, progress: progress)
        guard now == snapshots else { throw BridgeError.stale("源 branch / HEAD / index / config 在计划后发生变化，请重新分析") }
    }
}
