import Foundation

extension BridgeEngine {
    static let peerKind = "peer-profile"
    static let handoffDefaultsKind = "handoff-defaults"

    public func peers() async throws -> [PeerProfile] {
        try await store.plans(PeerProfile.self, kind: Self.peerKind).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func peer(_ id: UUID) async throws -> PeerProfile {
        guard let peer = try await peers().first(where: { $0.id == id }) else { throw BridgeError.invalid("电脑档案不存在") }
        return peer
    }

    /// Saves name, initial values and identity presets. Bindings stay as stored: they are owned
    /// by handoff operations, and a stale copy held by the UI must not overwrite them.
    public func savePeer(_ peer: PeerProfile) async throws -> PeerProfile {
        let proposed = peer
        return try await withLocks(["configuration"]) {
            var candidate = proposed
            candidate.name = proposed.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let existing = try await self.peers()
            guard !existing.contains(where: { $0.id != candidate.id && $0.name.caseInsensitiveCompare(candidate.name) == .orderedSame }) else {
                throw BridgeError.invalid("已有名为「\(candidate.name)」的电脑")
            }
            candidate.bindings = existing.first(where: { $0.id == candidate.id })?.bindings ?? []
            try candidate.validate()
            try await self.store.savePlan(candidate, id: candidate.id, kind: Self.peerKind)
            return candidate
        }
    }

    public func deletePeer(_ id: UUID) async throws {
        try await withLocks(["configuration"]) {
            let peer = try await self.peer(id)
            guard peer.bindings.isEmpty else { throw BridgeError.invalid("「\(peer.name)」仍有交接中的仓库，请先停止交接") }
            let defaults = try await self.store.plans(HandoffDefaults.self, kind: Self.handoffDefaultsKind).filter { $0.peerID == id }
            try await self.store.deletePlans(ids: [id] + defaults.map { HandoffDefaults.planID(scope: $0.scope, peerID: id) })
        }
    }

    /// The scope's saved defaults, or a copy of the peer's initial values (not persisted).
    public func handoffDefaults(scope: HandoffScope, peerID: UUID) async throws -> HandoffDefaults {
        if let stored = try await storedHandoffDefaults(scope: scope, peerID: peerID) { return stored }
        return HandoffDefaults(scope: scope, peerID: peerID, settings: try await peer(peerID).initial)
    }

    func storedHandoffDefaults(scope: HandoffScope, peerID: UUID) async throws -> HandoffDefaults? {
        try await store.plans(HandoffDefaults.self, kind: Self.handoffDefaultsKind).first { $0.scope == scope && $0.peerID == peerID }
    }

    public func repositories(in scope: HandoffScope) async throws -> [RepositoryRecord] {
        let memberships = try await store.projectMemberships()
        let visible = try await store.repositories()
        let result: [RepositoryRecord]
        switch scope {
        case .project(let projectID):
            result = visible.filter { memberships[$0.id] == projectID }
        case .repository(let id):
            guard let repository = visible.first(where: { $0.id == id }) else { throw BridgeError.invalid("仓库管理记录不存在") }
            guard memberships[id] == nil else { throw BridgeError.invalid("\(repository.name) 属于项目，请在项目里设置交接") }
            result = [repository]
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func handoffScope(of repositoryID: UUID) async throws -> HandoffScope {
        try await store.projectMemberships()[repositoryID].map(HandoffScope.project) ?? .repository(repositoryID)
    }

    /// Saves a scope's defaults and every repository's settings as publish-target groups, in one
    /// transaction under the configuration and repository locks.
    public func saveHandoff(scope: HandoffScope, peerID: UUID, defaults: HandoffDefaults, repositories drafts: [HandoffRepositoryDraft]) async throws -> HandoffSaveResult {
        guard defaults.scope == scope, defaults.peerID == peerID else { throw BridgeError.invalid("交接默认值与交接范围不一致") }
        try defaults.settings.validate()
        let scopeRepositories = try await repositories(in: scope)
        guard drafts.count == scopeRepositories.count, Set(drafts.map(\.repositoryID)) == Set(scopeRepositories.map(\.id)) else {
            throw BridgeError.invalid("交接设置需要包含范围内的全部仓库，请刷新后重试")
        }
        let peer = try await peer(peerID)
        let allTargets = try await store.targets()
        var proposed: [PublishTarget] = [], bindings: [HandoffBinding] = []
        for draft in drafts {
            guard let repository = scopeRepositories.first(where: { $0.id == draft.repositoryID }) else { continue }
            let members = peer.binding(for: repository.id).map { binding in allTargets.filter { $0.presentationID == binding.groupID } } ?? []
            let enabled = draft.participates ? try await handoffSourceRefs(draft, repository: repository, members: members) : []
            let landing = try HandoffLanding.make(repository: repository, peer: peer, defaults: defaults.settings, draft: draft, enabledSourceRefs: enabled, existing: members)
            proposed += landing.targets
            if let binding = landing.binding { bindings.append(binding) }
        }
        if !proposed.isEmpty { try await validateTargetDrafts(proposed) }
        let landed = proposed, landedBindings = bindings
        return try await withLocks(scopeRepositories.map(\.commonDirectory) + ["configuration"]) {
            var current = try await self.peer(peerID)
            let others = try await self.peers().filter { $0.id != peerID }
            for binding in landedBindings where others.contains(where: { $0.bindings.contains { $0.groupID == binding.groupID } }) {
                throw BridgeError.invalid("这个发布目标已交给另一台电脑")
            }
            try await self.requireUniqueHandoffDestinations(landed)
            let resolved = landed.isEmpty ? [] : try await self.resolveTargets(landed)
            let migrations = try await self.migrationRepositories(resolved)
            current.bindings.removeAll { binding in scopeRepositories.contains { $0.id == binding.repositoryID } }
            current.bindings += landedBindings
            current.bindings.sort { $0.repositoryID.uuidString < $1.repositoryID.uuidString }
            try current.validate()
            try await self.store.saveConfiguration(targets: resolved, plans: [
                try StoredPlan(current, id: current.id, kind: Self.peerKind),
                try StoredPlan(defaults, id: HandoffDefaults.planID(scope: scope, peerID: peerID), kind: Self.handoffDefaultsKind)
            ])
            return HandoffSaveResult(targets: resolved, migrationRepositoryIDs: scopeRepositories.map(\.id).filter { migrations.contains($0) })
        }
    }

    /// Branches a draft hands off: every local branch (`.all`), or the selection, each of which
    /// must exist locally unless the group already has a target for it.
    func handoffSourceRefs(_ draft: HandoffRepositoryDraft, repository: RepositoryRecord, members: [PublishTarget]) async throws -> Set<String> {
        let local = Set(try await localBranchHeads(GitClient(path: repository.path, runner: runner)).keys)
        switch draft.branchMode {
        case .all: return local
        case .selected:
            for ref in draft.selectedBranches where !local.contains(ref) && !members.contains(where: { $0.sourceRef == ref }) {
                throw BridgeError.invalid("\(repository.name) 没有分支 \(ref.dropFirst("refs/heads/".count))")
            }
            return Set(draft.selectedBranches)
        }
    }

    /// Enabled destinations (normalized URL + branch) are unique across all repositories.
    func requireUniqueHandoffDestinations(_ proposed: [PublishTarget]) async throws {
        let ids = Set(proposed.map(\.id))
        let names = Dictionary(uniqueKeysWithValues: try await store.repositories(includeHidden: true).map { ($0.id, $0.name) })
        func label(_ target: PublishTarget) -> String { "\(names[target.repositoryID] ?? "") · \(target.sourceBranch)" }
        var seen: [String: String] = [:]
        for target in try await store.targets() where target.enabled && !ids.contains(target.id) {
            seen[try TargetURL.normalized(target.url) + "#" + target.targetRef] = label(target)
        }
        for target in proposed where target.enabled {
            let key = try TargetURL.normalized(target.url) + "#" + target.targetRef
            if let other = seen[key] { throw BridgeError.invalid("\(label(target)) 与 \(other) 使用了同一个 B 地址和分支") }
            seen[key] = label(target)
        }
    }

    /// Repositories with a confirmed baseline whose export identity, address or branch changes.
    func migrationRepositories(_ resolved: [PublishTarget]) async throws -> Set<UUID> {
        let stored = try await store.targets()
        var result: Set<UUID> = []
        for target in resolved {
            guard let old = stored.first(where: { $0.id == target.id }), try await store.checkpoint(target.id) != nil else { continue }
            let oldURL = try TargetURL.normalized(old.url), newURL = try TargetURL.normalized(target.url)
            if !old.rules.hasSameExportIdentity(as: target.rules) || oldURL != newURL || old.targetRef != target.targetRef {
                result.insert(target.repositoryID)
            }
        }
        return result
    }

    /// The repository's current settings for a peer as a draft (overrides only where it does
    /// not follow the defaults). Without a binding: participate with the checked-out branch.
    public func handoffDraft(repositoryID: UUID, peerID: UUID) async throws -> HandoffRepositoryDraft {
        let peer = try await peer(peerID)
        guard let binding = peer.binding(for: repositoryID) else {
            let repository = try await store.repository(repositoryID)
            let head = try await GitClient(path: repository.path, runner: runner).run(["symbolic-ref", "-q", "HEAD"])
            return HandoffRepositoryDraft(repositoryID: repositoryID, selectedBranches: head.exitCode == 0 && !head.text.isEmpty ? [head.text] : [])
        }
        let members = try await store.targets(repositoryID: repositoryID).filter { $0.presentationID == binding.groupID }
        let enabled = members.filter(\.enabled)
        guard let primary = enabled.first ?? members.first else {
            return HandoffRepositoryDraft(repositoryID: repositoryID, participates: false, branchMode: binding.branchMode, ignoredRemoteBranches: binding.ignoredRemoteBranches)
        }
        return HandoffRepositoryDraft(
            repositoryID: repositoryID, participates: !enabled.isEmpty, branchMode: binding.branchMode,
            selectedBranches: enabled.map(\.sourceRef).sorted(),
            remoteBranchNames: Dictionary(enabled.filter { $0.targetRef != $0.sourceRef }.map { ($0.sourceRef, $0.targetRef) }, uniquingKeysWith: { first, _ in first }),
            url: binding.urlFollowsDefault ? nil : primary.url,
            exportRules: binding.identityFollowsDefault ? nil : HandoffExportRules(primary.rules),
            restore: binding.restore, importCoAuthors: primary.rules.importCoAuthors,
            ssh: binding.sshFollowsDefault ? nil : primary.ssh, ignoredRemoteBranches: binding.ignoredRemoteBranches)
    }
}
