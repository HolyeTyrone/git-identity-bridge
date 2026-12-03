import Foundation

public enum BranchHandoffState: Codable, Hashable, Sendable {
    case synced, remoteAhead(Int), localAhead(Int), diverged(remote: Int, local: Int)
    case notPublished, remoteRewritten, localRewritten, remoteDeleted, localDeleted, error(String)
}

public struct BranchHandoffStatus: Codable, Hashable, Sendable {
    public var targetID: UUID
    public var sourceRef: String
    public var targetRef: String
    public var state: BranchHandoffState
    /// The remote OID the check saw; a batch receive analyses exactly this snapshot.
    public var remoteHead: String? = nil
    init(_ target: PublishTarget, _ state: BranchHandoffState) {
        targetID = target.id; sourceRef = target.sourceRef; targetRef = target.targetRef; self.state = state
    }
}

public struct RepositoryHandoffStatus: Codable, Hashable, Sendable, Identifiable {
    public var repositoryID: UUID
    /// nil = not handed off to this peer.
    public var groupID: UUID?
    public var currentBranch: String?
    /// Working-tree problems; they block receive and send but not this read-only check.
    public var issues: [PreflightIssue]
    public var branches: [BranchHandoffStatus]
    /// Peer branches without a baseline here (not ignored, not stopped).
    public var newRemoteBranches: [String]
    /// `.all` mode only: local branches without a target whose name is not on the peer.
    public var newLocalBranches: [String]
    public var connectionError: String?
    public var id: UUID { repositoryID }
    public var hasIncoming: Bool {
        !newRemoteBranches.isEmpty || branches.contains {
            switch $0.state { case .remoteAhead, .diverged: true; default: false }
        }
    }
    public var hasOutgoing: Bool {
        !newLocalBranches.isEmpty || branches.contains {
            switch $0.state { case .localAhead, .notPublished, .diverged: true; default: false }
        }
    }
}

public struct HandoffStatus: Codable, Hashable, Sendable {
    public var scope: HandoffScope
    public var peerID: UUID
    public var checkedAt: Date
    public var repositories: [RepositoryHandoffStatus]
    public var incomingCount: Int { repositories.filter(\.hasIncoming).count }
    public var outgoingCount: Int { repositories.filter(\.hasOutgoing).count }
    static func planID(scope: HandoffScope, peerID: UUID) -> UUID { Codec.derivedUUID("handoff-status:\(scope.key):\(peerID.uuidString)") }
}

extension BridgeEngine {
    static let handoffStatusKind = "handoff-status"

    /// Read-only check of every repository in the scope. Source repositories are never written;
    /// peer objects are fetched only into the app's isolated publish repositories.
    public func handoffStatus(scope: HandoffScope, peerID: UUID, progress: ProgressSink? = nil) async throws -> HandoffStatus {
        let peer = try await peer(peerID)
        let repositories = try await repositories(in: scope)
        var result: [RepositoryHandoffStatus] = []
        for (index, repository) in repositories.enumerated() {
            try Task.checkCancellation()
            result.append(await repositoryStatus(repository, peer: peer))
            progress?(ProgressEvent(stage: "交接检查", message: repository.name, fraction: Double(index + 1) / Double(repositories.count)))
        }
        let status = HandoffStatus(scope: scope, peerID: peerID, checkedAt: Date(), repositories: result)
        try await store.savePlan(status, id: HandoffStatus.planID(scope: scope, peerID: peerID), kind: Self.handoffStatusKind)
        return status
    }

    public func savedHandoffStatus(scope: HandoffScope, peerID: UUID) async throws -> HandoffStatus? {
        try await store.plans(HandoffStatus.self, kind: Self.handoffStatusKind).first { $0.scope == scope && $0.peerID == peerID }
    }

    public func savedHandoffStatuses() async throws -> [HandoffStatus] {
        try await store.plans(HandoffStatus.self, kind: Self.handoffStatusKind)
    }

    func repositoryStatus(_ repository: RepositoryRecord, peer: PeerProfile) async -> RepositoryHandoffStatus {
        let binding = peer.binding(for: repository.id)
        do {
            return try await withLocks([repository.commonDirectory]) { try await self.repositoryStatusLocked(repository, binding: binding) }
        } catch {
            return RepositoryHandoffStatus(repositoryID: repository.id, groupID: binding?.groupID, currentBranch: nil,
                                           issues: [PreflightIssue(path: repository.path, reason: Redactor.clean(error.localizedDescription))],
                                           branches: [], newRemoteBranches: [], newLocalBranches: [], connectionError: nil)
        }
    }

    /// The repository record used for whole-repository checks: its `sourceRef` is the checked-out
    /// branch, else (detached HEAD) a handed-off or any existing local branch, never a stale one.
    func checkRecord(_ repository: RepositoryRecord, currentBranch: String?, heads: [String: String], preferred: [String]) -> RepositoryRecord {
        var record = repository
        record.sourceRef = currentBranch ?? preferred.first(where: { heads[$0] != nil }) ?? heads.keys.sorted().first ?? repository.sourceRef
        return record
    }

    private func repositoryStatusLocked(_ repository: RepositoryRecord, binding: HandoffBinding?) async throws -> RepositoryHandoffStatus {
        let source = GitClient(path: repository.path, runner: runner)
        let heads = try await localBranchHeads(source)
        let head = try await source.run(["symbolic-ref", "-q", "HEAD"])
        let currentBranch = head.exitCode == 0 && !head.text.isEmpty ? head.text : nil
        let members = try await store.targets(repositoryID: repository.id).filter { $0.presentationID == binding?.groupID }
        let enabled = members.filter(\.enabled).sorted { $0.sourceRef < $1.sourceRef }
        var status = RepositoryHandoffStatus(repositoryID: repository.id, groupID: binding?.groupID, currentBranch: currentBranch, issues: [],
                                             branches: [], newRemoteBranches: [], newLocalBranches: [], connectionError: nil)
        let record = checkRecord(repository, currentBranch: currentBranch, heads: heads, preferred: enabled.map(\.sourceRef))
        let inspection = try await inspector.inspect(record, includeHistory: false, includeDetails: false)
        status.issues = inspection.issues + inspection.capabilities.map { PreflightIssue(path: repository.path, reason: $0) }
        guard let binding, let primary = enabled.first else { return status }

        let remote: [String: String], auth: PreparedAuthentication
        do {
            auth = try await ssh.prepare(target: primary, source: repository, runner: runner)
            let diagnostics = root.appendingPathComponent("diagnostics/\(binding.groupID.uuidString)-heads.git")
            try await ensureBare(diagnostics, format: "sha1")
            remote = try await remoteHeads(url: primary.url, git: managedGit(diagnostics, authentication: auth))
        } catch {
            let message = Redactor.clean(error.localizedDescription)
            status.connectionError = message
            status.branches = enabled.map { BranchHandoffStatus($0, .error(message)) }
            return status
        }
        var baselined: Set<String> = []
        for member in members {
            if try await store.checkpoint(member.id) != nil { baselined.insert(member.targetRef) }
        }
        for target in enabled {
            guard let checkpoint = try await store.checkpoint(target.id) else {
                // Same branch on both sides without a baseline: offered as incoming, never as a first push.
                if remote[target.targetRef] == nil { status.branches.append(BranchHandoffStatus(target, .notPublished)) }
                continue
            }
            let state = await branchState(target, checkpoint: checkpoint, local: heads[target.sourceRef], remote: remote[target.targetRef], source: source, auth: auth)
            var branch = BranchHandoffStatus(target, state)
            branch.remoteHead = remote[target.targetRef]
            status.branches.append(branch)
        }
        status.newRemoteBranches = remote.keys.filter { !baselined.contains($0) && !binding.ignoredRemoteBranches.contains($0) }.sorted()
        if binding.branchMode == .all {
            status.newLocalBranches = heads.keys.filter { ref in !members.contains { $0.sourceRef == ref } && remote[ref] == nil }.sorted()
        }
        return status
    }

    private func branchState(_ target: PublishTarget, checkpoint: SyncCheckpoint, local: String?, remote: String?, source: GitClient, auth: PreparedAuthentication) async -> BranchHandoffState {
        guard let local else { return .localDeleted }
        do {
            for anchor in Set([checkpoint.canonicalAnchor, checkpoint.localHeadAtSync]) {
                guard (try? await source.isAncestor(anchor, local)) == true else { return .localRewritten }
            }
            // From the anchor, so a merge made while receiving still counts as waiting to be sent.
            let localCount = Int(try await source.text(["rev-list", "--count", "\(checkpoint.canonicalAnchor)..\(local)"])) ?? 0
            guard let remote else { return .remoteDeleted }
            var remoteCount = 0
            if remote != checkpoint.remoteHead {
                let publish = managedGit(publishURL(target, epochID: checkpoint.epochID), authentication: auth)
                let ref = "refs/bridge/status/\(UUID().uuidString)"
                _ = try await publish.checked(["fetch", "--no-tags", "--no-write-fetch-head", "--", target.url, "+\(target.targetRef):\(ref)"], timeout: 180)
                var descendant = false
                do {
                    if let fetched = try await publish.oid(ref), try await publish.isAncestor(checkpoint.remoteHead, fetched) {
                        descendant = true
                        remoteCount = Int(try await publish.text(["rev-list", "--count", "\(checkpoint.remoteHead)..\(fetched)"])) ?? 0
                    }
                } catch {
                    _ = try? await publish.run(["update-ref", "-d", ref]); throw error
                }
                _ = try? await publish.run(["update-ref", "-d", ref])
                guard descendant else { return .remoteRewritten }
            }
            switch (remoteCount, localCount) {
            case (0, 0): return .synced
            case (_, 0): return .remoteAhead(remoteCount)
            case (0, _): return .localAhead(localCount)
            default: return .diverged(remote: remoteCount, local: localCount)
            }
        } catch {
            return .error(Redactor.clean(error.localizedDescription))
        }
    }
}
