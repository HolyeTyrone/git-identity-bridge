import Foundation

public struct RemoteEditPlan: Codable, Sendable, Identifiable {
    public var id: UUID
    public var repositoryID: UUID
    public var remoteName: String
    public var snapshots: [SourceSnapshot]
    public var oldFetchURLs: [String]
    public var oldPushURLs: [String]
    public var newFetchURLs: [String]
    public var newPushURLs: [String]
    public var untouchedConfigDigest: String
}

extension BridgeEngine {
    public func prepareRemoteEdit(repositoryID: UUID, remoteName: String, fetchURLs: [String], pushURLs: [String], selectedRepositoryIDs: [UUID]? = nil) async throws -> RemoteEditPlan {
        guard !remoteName.isEmpty, !remoteName.hasPrefix("-"), remoteName.allSatisfy({ $0.isLetter || $0.isNumber || "._-".contains($0) }), !fetchURLs.isEmpty else { throw BridgeError.invalid("remote 名无效；至少需要一个 fetch URL") }
        for url in fetchURLs + pushURLs { _ = try TargetURL.parse(url) }
        var ids = selectedRepositoryIDs ?? [repositoryID]; if !ids.contains(repositoryID) { ids.append(repositoryID) }
        let repositories = try await ids.asyncMap { try await self.store.repository($0) }
        return try await withLocks(repositories.map(\.commonDirectory)) {
            let snapshots = try await self.inspector.preflight(repositories)
            let repository = try await self.store.repository(repositoryID)
            let git = GitClient(path: repository.path, runner: self.runner)
            let oldFetch = try await self.configURLs(git, key: "remote.\(remoteName).url")
            let oldPush = try await self.configURLs(git, key: "remote.\(remoteName).pushurl")
            guard !oldFetch.isEmpty else { throw BridgeError.invalid("该 remote 没有 local URL；V1 的独立入口只编辑现有 local remote") }
            for url in oldFetch + oldPush { _ = try TargetURL.parse(url) }
            let digest = try await self.configWithoutRemoteURLs(git, name: remoteName)
            let plan = RemoteEditPlan(id: UUID(), repositoryID: repositoryID, remoteName: remoteName, snapshots: snapshots, oldFetchURLs: oldFetch, oldPushURLs: oldPush, newFetchURLs: fetchURLs, newPushURLs: pushURLs, untouchedConfigDigest: digest)
            try await self.store.savePlan(plan, id: plan.id, kind: "remote-edit")
            try await self.store.saveTask(BridgeTask(id: plan.id, repositoryID: repositoryID, targetID: nil, kind: "remote-edit", detail: "独立源 remote 计划；未修改源配置"))
            return plan
        }
    }
    func configURLs(_ git: GitClient, key: String) async throws -> [String] {
        let result = try await git.run(["config", "--local", "--null", "--get-all", key])
        if result.exitCode == 1 { return [] }; _ = try result.checked()
        return result.stdout.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    }
    func configWithoutRemoteURLs(_ git: GitClient, name: String) async throws -> String {
        let config = try await git.checked(["config", "--local", "--null", "--list"]).stdout
        let ignored = Set(["remote.\(name).url", "remote.\(name).pushurl"])
        var data = Data()
        for entry in config.split(separator: 0) {
            let key = entry.split(separator: 10, maxSplits: 1).first.map { String(decoding: $0, as: UTF8.self) } ?? ""
            if !ignored.contains(key) { data.append(contentsOf: entry); data.append(0) }
        }
        return Codec.digest(data)
    }
    public func applyRemoteEdit(planID: UUID) async throws -> BridgeTask {
        let plan: RemoteEditPlan = try await store.plan(RemoteEditPlan.self, id: planID)
        let repositories = try await records(for: plan.snapshots)
        return try await withLocks(repositories.map(\.commonDirectory)) {
            try await self.inspector.revalidate(plan.snapshots, repositories: repositories)
            let repository = try await self.store.repository(plan.repositoryID)
            let git = GitClient(path: repository.path, runner: self.runner)
            let before = try await self.inspector.inspect(repository, includeHistory: false)
            guard try await self.configURLs(git, key: "remote.\(plan.remoteName).url") == plan.oldFetchURLs,
                  try await self.configURLs(git, key: "remote.\(plan.remoteName).pushurl") == plan.oldPushURLs else { throw BridgeError.stale("remote URL 在计划后变化") }
            _ = try await self.updateTask(plan.id, state: .running, detail: "更新计划列出的 local URL 项")
            do {
                for (key, urls) in [("remote.\(plan.remoteName).url", plan.newFetchURLs), ("remote.\(plan.remoteName).pushurl", plan.newPushURLs)] {
                    let unset = try await git.run(["config", "--local", "--unset-all", key])
                    if unset.exitCode != 5 { _ = try unset.checked() }
                    for url in urls { _ = try await git.checked(["config", "--local", "--add", key, url]) }
                }
                let after = try await self.inspector.inspect(repository, includeHistory: false)
                guard before.snapshot.head == after.snapshot.head, before.snapshot.indexDigest == after.snapshot.indexDigest,
                      before.issues == after.issues, try await self.configWithoutRemoteURLs(git, name: plan.remoteName) == plan.untouchedConfigDigest,
                      try await self.configURLs(git, key: "remote.\(plan.remoteName).url") == plan.newFetchURLs,
                      try await self.configURLs(git, key: "remote.\(plan.remoteName).pushurl") == plan.newPushURLs else { throw BridgeError.stale("配置更新后发现外部变化，请核对计划 old/new URL 列表") }
                return try await self.updateTask(plan.id, state: .succeeded, detail: "只更新所选 remote 的多个 fetch/pushurl；未执行 push")
            } catch {
                return try await self.updateTask(plan.id, state: .needsRecovery, detail: "URL 更新可能部分完成；计划保留 old/new 数组，请核对实际配置后修复：\(error.localizedDescription)")
            }
        }
    }
    public func relocateRepository(id: UUID, to path: String, bookmark: Data? = nil) async throws -> RepositoryRecord {
        let old = try await store.repository(id)
        let located = try await inspector.locate(path, bookmark: bookmark)
        return try await withLocks([old.commonDirectory, located.commonDirectory, "configuration"]) {
            let git = GitClient(path: located.path, runner: self.runner)
            let targets = try await self.store.targets(repositoryID: id)
            for target in targets {
                if let checkpoint = try await self.store.checkpoint(target.id) {
                    guard let head = try await git.oid(target.sourceRef), try await git.isAncestor(checkpoint.localHeadAtSync, head) else { throw BridgeError.mapping("新位置不能证明包含此仓库保存的 canonical 基线，拒绝迁移管理记录") }
                }
            }
            var record = old; record.path = located.path; record.gitDirectory = located.gitDirectory; record.commonDirectory = located.commonDirectory; record.bookmark = bookmark
            try await self.store.saveRepository(record); return record
        }
    }
}
