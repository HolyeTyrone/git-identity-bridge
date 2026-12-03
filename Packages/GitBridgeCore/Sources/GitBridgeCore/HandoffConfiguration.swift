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
            let statuses = try await self.store.plans(HandoffStatus.self, kind: Self.handoffStatusKind).filter { $0.peerID == id }
            try await self.store.deletePlans(ids: [id] + defaults.map { HandoffDefaults.planID(scope: $0.scope, peerID: id) }
                                             + statuses.map { HandoffStatus.planID(scope: $0.scope, peerID: id) })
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

    /// Re-applies `defaults` to a bound repository, keeping its overrides and enabled branches.
    /// New branches are not added here. Caller holds the locks; writes nothing.
    func relandLocked(repository: RepositoryRecord, peer: PeerProfile, defaults: HandoffSettings) async throws -> [PublishTarget] {
        guard let binding = peer.binding(for: repository.id) else { return [] }
        let members = try await store.targets(repositoryID: repository.id).filter { $0.presentationID == binding.groupID }
        let draft = try await handoffDraft(repositoryID: repository.id, peerID: peer.id)
        let enabled = Set(members.filter(\.enabled).map(\.sourceRef))
        return try HandoffLanding.make(repository: repository, peer: peer, defaults: defaults, draft: draft, enabledSourceRefs: enabled, existing: members).targets
    }

    /// Targets whose effective restore mode is `.localDefault`, re-landed for the repository's
    /// (new) local identity. Caller holds the locks.
    func relandLocalDefaultRestore(_ repository: RepositoryRecord) async throws -> [PublishTarget] {
        let scope = try await handoffScope(of: repository.id)
        var result: [PublishTarget] = []
        for peer in try await peers() {
            guard let binding = peer.binding(for: repository.id) else { continue }
            let defaults = try await handoffDefaults(scope: scope, peerID: peer.id).settings
            guard (binding.restore ?? defaults.restore) == .localDefault else { continue }
            result += try await relandLocked(repository: repository, peer: peer, defaults: defaults)
        }
        return result
    }

    /// "Also update following repositories" after a peer's initial values change: the scopes'
    /// defaults become the peer's values and their following repositories are re-landed.
    public func applyPeerDefaults(peerID: UUID, to scopes: Set<HandoffScope>) async throws -> HandoffSaveResult {
        guard !scopes.isEmpty else { return HandoffSaveResult(targets: [], migrationRepositoryIDs: []) }
        var involved: [RepositoryRecord] = []
        for scope in scopes { involved += try await repositories(in: scope) }
        return try await withLocks(involved.map(\.commonDirectory) + ["configuration"]) {
            let peer = try await self.peer(peerID)
            var targets: [PublishTarget] = [], plans: [StoredPlan] = [], affected: [UUID] = []
            for scope in scopes {
                let defaults = HandoffDefaults(scope: scope, peerID: peerID, settings: peer.initial)
                plans.append(try StoredPlan(defaults, id: HandoffDefaults.planID(scope: scope, peerID: peerID), kind: Self.handoffDefaultsKind))
                for repository in try await self.repositories(in: scope) where peer.binding(for: repository.id) != nil {
                    targets += try await self.relandLocked(repository: repository, peer: peer, defaults: peer.initial)
                    affected.append(repository.id)
                }
            }
            try await self.requireUniqueHandoffDestinations(targets)
            let resolved = targets.isEmpty ? [] : try await self.resolveTargets(targets)
            let migrations = try await self.migrationRepositories(resolved)
            try await self.store.saveConfiguration(targets: resolved, plans: plans)
            return HandoffSaveResult(targets: resolved, migrationRepositoryIDs: affected.filter { migrations.contains($0) })
        }
    }

    public func handoffScopes(peerID: UUID) async throws -> [HandoffScopeUsage] {
        let peer = try await peer(peerID)
        let stored = try await store.plans(HandoffDefaults.self, kind: Self.handoffDefaultsKind).filter { $0.peerID == peerID }
        var scopes = stored.map(\.scope)
        for binding in peer.bindings {
            let scope = try await handoffScope(of: binding.repositoryID)
            if !scopes.contains(scope) { scopes.append(scope) }
        }
        var result: [HandoffScopeUsage] = []
        for scope in scopes {
            // A stored `.repository` scope whose repository joined a project no longer applies.
            let bound = ((try? await repositories(in: scope)) ?? []).filter { peer.binding(for: $0.id) != nil }
            result.append(HandoffScopeUsage(scope: scope, repositoryIDs: bound.map(\.id),
                                            followingRepositoryIDs: bound.filter { peer.binding(for: $0.id)?.followsAnyDefault == true }.map(\.id),
                                            hasStoredDefaults: stored.contains { $0.scope == scope }))
        }
        return result
    }

    /// Repositories changing scope keep their targets. A value that differs from the new scope's
    /// default stops following it (keeping the value); a following restore mode keeps the old one.
    func handoffScopeMoves(_ moves: [UUID: HandoffScope], memberships: [UUID: UUID]) async throws -> [StoredPlan] {
        guard !moves.isEmpty else { return [] }
        let targets = try await store.targets()
        var plans: [StoredPlan] = []
        for var peer in try await peers() {
            var changed = false
            for index in peer.bindings.indices {
                let binding = peer.bindings[index]
                guard let newScope = moves[binding.repositoryID] else { continue }
                let oldScope = memberships[binding.repositoryID].map(HandoffScope.project) ?? .repository(binding.repositoryID)
                guard oldScope != newScope, let repository = try? await store.repository(binding.repositoryID) else { continue }
                let members = targets.filter { $0.presentationID == binding.groupID }
                guard let primary = members.first(where: \.enabled) ?? members.first else { continue }
                let old = try await handoffDefaults(scope: oldScope, peerID: peer.id).settings
                let new = try await handoffDefaults(scope: newScope, peerID: peer.id).settings
                var adjusted = binding
                if adjusted.urlFollowsDefault, new.expandURL(repositoryName: repository.name) != primary.url { adjusted.urlFollowsDefault = false }
                if adjusted.identityFollowsDefault, primary.rules.author != .unify(new.author) || primary.rules.committer != .unify(new.committer ?? new.author) {
                    adjusted.identityFollowsDefault = false
                }
                if adjusted.sshFollowsDefault, !Self.sameSSH(primary.ssh, new.ssh) { adjusted.sshFollowsDefault = false }
                if adjusted.restore == nil, old.restore != new.restore { adjusted.restore = old.restore }
                if adjusted != binding { peer.bindings[index] = adjusted; changed = true }
            }
            if changed { plans.append(try StoredPlan(peer, id: peer.id, kind: Self.peerKind)) }
        }
        return plans
    }

    static func sameSSH(_ a: SSHProfile, _ b: SSHProfile) -> Bool {
        a.mode == b.mode && a.useSystemSSH == b.useSystemSSH && a.cleanHTTPSUsername == b.cleanHTTPSUsername && (a.mode == .automatic || a.keyPath == b.keyPath)
    }

    /// Groups of visible repositories with at least one enabled target and no peer binding.
    public func unboundTargetGroups() async throws -> [LegacyTargetGroup] {
        let bound = Set(try await peers().flatMap { $0.bindings.map(\.groupID) })
        let names = Dictionary(uniqueKeysWithValues: try await store.repositories().map { ($0.id, $0.name) })
        let targets = try await store.targets().filter { names[$0.repositoryID] != nil && !bound.contains($0.presentationID) }
        var groups: [LegacyTargetGroup] = []
        for (groupID, members) in Dictionary(grouping: targets, by: \.presentationID) {
            guard let primary = members.first(where: \.enabled) else { continue }
            var lastSynced: Date?
            for member in members {
                if let checkpoint = try await store.checkpoint(member.id) { lastSynced = max(lastSynced ?? checkpoint.updated, checkpoint.updated) }
            }
            groups.append(LegacyTargetGroup(groupID: groupID, repositoryID: primary.repositoryID, name: primary.name, url: primary.url, branchCount: members.count,
                                            enabledBranches: members.filter(\.enabled).map(\.sourceRef).sorted(), lastSynced: lastSynced))
        }
        return groups.sorted { (names[$0.repositoryID] ?? "", $0.name, $0.groupID.uuidString) < (names[$1.repositoryID] ?? "", $1.name, $1.groupID.uuidString) }
    }

    /// Legacy classification: records which peer a group belongs to. Writes only the binding;
    /// targets, epochs, maps and checkpoints stay as they are.
    public func bindTargetGroup(groupID: UUID, to peerID: UUID) async throws {
        try await withLocks(["configuration"]) {
            var peer = try await self.peer(peerID)
            let members = try await self.store.targets().filter { $0.presentationID == groupID }
            guard let primary = members.first(where: \.enabled) ?? members.first else { throw BridgeError.invalid("发布目标组不存在") }
            let all = try await self.peers()
            guard all.allSatisfy({ !$0.bindings.contains { $0.groupID == groupID } }) else { throw BridgeError.invalid("这个发布目标已归类到一台电脑") }
            guard peer.binding(for: primary.repositoryID) == nil else { throw BridgeError.invalid("这个仓库已有交给「\(peer.name)」的发布目标") }
            peer.bindings.append(HandoffBinding(groupID: groupID, repositoryID: primary.repositoryID, urlFollowsDefault: false, identityFollowsDefault: false,
                                                sshFollowsDefault: false, restore: .explicit(author: primary.rules.importAuthor, committer: primary.rules.importCommitter),
                                                branchMode: .selected))
            try peer.validate()
            try await self.store.savePlan(peer, id: peer.id, kind: Self.peerKind)
        }
    }
}
