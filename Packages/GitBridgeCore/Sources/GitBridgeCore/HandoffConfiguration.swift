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
}
