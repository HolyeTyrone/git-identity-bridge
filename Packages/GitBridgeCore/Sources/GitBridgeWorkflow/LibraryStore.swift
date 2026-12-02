import Foundation
import Observation
import GitBridgeCore

/// Cached configuration read through the Core public API, plus thin write wrappers that reload afterwards.
@MainActor @Observable
public final class LibraryStore {
    public let engine: BridgeEngine
    public private(set) var projects: [ProjectRecord] = []
    public private(set) var repositories: [RepositoryRecord] = []
    /// repositoryID → projectID
    public private(set) var memberships: [UUID: UUID] = [:]
    public private(set) var peers: [PeerProfile] = []
    public private(set) var targets: [PublishTarget] = []
    public private(set) var checkpoints: [UUID: SyncCheckpoint] = [:]
    public private(set) var statuses: [HandoffStatus] = []
    public private(set) var unboundGroups: [LegacyTargetGroup] = []
    public private(set) var inspections: [UUID: RepositoryInspection] = [:]
    /// Statuses checked before this moment are stale.
    public private(set) var configurationChanged = Date.distantPast

    public init(engine: BridgeEngine) { self.engine = engine }

    public func reload() async throws {
        let store = engine.store
        func byName<T>(_ values: [T], _ name: (T) -> String) -> [T] {
            values.sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
        }
        repositories = byName(try await store.repositories(), \.name)
        projects = byName(try await store.projects(), \.name)
        memberships = try await store.projectMemberships()
        peers = byName(try await engine.peers(), \.name)
        targets = try await store.targets()
        var checkpoints: [UUID: SyncCheckpoint] = [:]
        for target in targets {
            if let checkpoint = try await store.checkpoint(target.id) { checkpoints[target.id] = checkpoint }
        }
        self.checkpoints = checkpoints
        statuses = try await engine.savedHandoffStatuses()
        unboundGroups = try await engine.unboundTargetGroups()
        let ids = Set(repositories.map(\.id))
        inspections = inspections.filter { ids.contains($0.key) }
    }

    public func ungrouped() -> [RepositoryRecord] { repositories.filter { memberships[$0.id] == nil } }

    public func repositories(in scope: HandoffScope) -> [RepositoryRecord] {
        switch scope {
        case .project(let id): repositories.filter { memberships[$0.id] == id }
        case .repository(let id): repositories.filter { $0.id == id }
        }
    }

    public func scope(of repositoryID: UUID) -> HandoffScope {
        memberships[repositoryID].map(HandoffScope.project) ?? .repository(repositoryID)
    }

    public func status(_ scope: HandoffScope, peerID: UUID) -> HandoffStatus? {
        statuses.first { $0.scope == scope && $0.peerID == peerID }
    }

    public func record(_ status: HandoffStatus) {
        statuses.removeAll { $0.scope == status.scope && $0.peerID == status.peerID }
        statuses.append(status)
    }

    /// The repository's targets handed to a peer (its binding's group).
    public func targets(repositoryID: UUID, peer: PeerProfile) -> [PublishTarget] {
        guard let binding = peer.binding(for: repositoryID) else { return [] }
        return targets.filter { $0.repositoryID == repositoryID && $0.presentationID == binding.groupID }
            .sorted { $0.sourceRef.localizedStandardCompare($1.sourceRef) == .orderedAscending }
    }

    public func inspect(_ id: UUID, full: Bool = false, progress: ProgressSink? = nil) async throws {
        inspections[id] = try await engine.inspect(id, historyLimit: full ? nil : 1000, progress: progress)
    }

    // MARK: Writes (configuration only; each reloads)

    private func changed() async throws {
        configurationChanged = Date()
        try await reload()
    }

    public func addRepositories(_ urls: [URL], to projectID: UUID?) async throws -> [RepositoryRecord] {
        var added: [RepositoryRecord] = [], failure: Error?
        for url in urls {
            do {
                let bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
                added.append(try await engine.addRepository(path: url.path, bookmark: bookmark))
            } catch {
                failure = failure ?? error
            }
        }
        if let projectID, !added.isEmpty { try await engine.assignRepositories(Set(added.map(\.id)), to: projectID) }
        try await changed()
        if let failure { throw failure }
        return added
    }

    public func saveProject(_ project: ProjectRecord, repositoryIDs: Set<UUID>) async throws -> ProjectRecord {
        let saved = try await engine.saveProject(project, repositoryIDs: repositoryIDs)
        try await changed()
        return saved
    }

    public func move(_ ids: Set<UUID>, to projectID: UUID?) async throws {
        try await engine.assignRepositories(ids, to: projectID)
        try await changed()
    }

    public func removeProject(_ id: UUID) async throws {
        try await engine.removeProject(id)
        try await changed()
    }

    public func removeRepository(_ id: UUID) async throws {
        try await engine.removeRepository(id)
        inspections[id] = nil
        try await changed()
    }

    public func relocate(_ id: UUID, to url: URL) async throws {
        let bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        _ = try await engine.relocateRepository(id: id, to: url.path, bookmark: bookmark)
        try await changed()
    }

    public func saveRepository(_ repository: RepositoryRecord) async throws {
        try await engine.saveRepository(repository)
        try await changed()
    }

    /// Saves the peer; with scopes, those scopes' defaults become the peer's values and their following repositories are re-landed.
    @discardableResult
    public func savePeer(_ peer: PeerProfile, applyTo scopes: Set<HandoffScope> = []) async throws -> HandoffSaveResult? {
        _ = try await engine.savePeer(peer)
        let result = scopes.isEmpty ? nil : try await engine.applyPeerDefaults(peerID: peer.id, to: scopes)
        try await changed()
        return result
    }

    public func deletePeer(_ id: UUID) async throws {
        try await engine.deletePeer(id)
        try await changed()
    }

    public func saveHandoff(scope: HandoffScope, peerID: UUID, defaults: HandoffDefaults, repositories: [HandoffRepositoryDraft]) async throws -> HandoffSaveResult {
        let result = try await engine.saveHandoff(scope: scope, peerID: peerID, defaults: defaults, repositories: repositories)
        try await changed()
        return result
    }

    public func bind(groupID: UUID, to peerID: UUID) async throws {
        try await engine.bindTargetGroup(groupID: groupID, to: peerID)
        try await changed()
    }

    /// "Use this group to create a computer": author from the group's unified export identity.
    public func createPeer(from group: LegacyTargetGroup) async throws -> PeerProfile {
        let members = targets.filter { $0.presentationID == group.groupID }
        let primary = members.first(where: \.enabled) ?? members.first
        var author: Identity?, committer: Identity?
        if case .unify(let identity)? = primary?.rules.author { author = identity }
        if case .unify(let identity)? = primary?.rules.committer { committer = identity }
        guard let author = author ?? repositories.first(where: { $0.id == group.repositoryID })?.localAuthor else {
            throw BridgeError.invalid("「\(group.name)」没有统一的导出身份，请手动添加电脑")
        }
        var name = group.name, index = 2
        while peers.contains(where: { $0.name == name }) { name = "\(group.name) \(index)"; index += 1 }
        let settings = HandoffSettings(author: author, committer: committer == author ? nil : committer, ssh: primary?.ssh ?? SSHProfile())
        let peer = try await engine.savePeer(PeerProfile(name: name, initial: settings))
        try await engine.bindTargetGroup(groupID: group.groupID, to: peer.id)
        try await changed()
        return peers.first { $0.id == peer.id } ?? peer
    }
}
