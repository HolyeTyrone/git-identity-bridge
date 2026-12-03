import Foundation

extension BridgeEngine {
    /// Exact maps other branches of this repository already confirmed for commits that now arrive on `target`'s remote
    /// branch (B merged a handed-over branch into it, or started it from one). Reusing them keeps the original local
    /// commit; restoring identity again would create a twin with another author and, later, conflicting maps.
    /// Only maps on a sibling's confirmed remote history, with the same URL and export identity, whose local commit
    /// is still on that sibling's local branch.
    func confirmedSiblingMappings(target: PublishTarget, epoch: MappingEpoch, checkpoint: SyncCheckpoint, remote: String,
                                  repository: RepositoryRecord, source: GitClient) async throws -> [String: CommitMapping] {
        let incoming = try await GitObjects.commits(remote, excluding: checkpoint.remoteHead, in: source)
        guard !incoming.isEmpty else { return [:] }
        let known = Set(try await store.mappings(epochID: epoch.id, published: incoming).map(\.published))
        let unknown = incoming.filter { !known.contains($0) }
        guard !unknown.isEmpty else { return [:] }
        let url = try TargetURL.normalized(target.url)
        var localHeads: [String: String]?
        var found: [String: CommitMapping] = [:], conflicting: Set<String> = []
        for sibling in try await store.targets(repositoryID: target.repositoryID) where sibling.id != target.id {
            try Task.checkCancellation()
            guard (try? TargetURL.normalized(sibling.url)) == url, let siblingCheckpoint = try await store.checkpoint(sibling.id) else { continue }
            let baseline = try await store.epoch(siblingCheckpoint.epochID)
            guard baseline.targetID == sibling.id, baseline.repositoryID == target.repositoryID,
                  baseline.rules.hasSameExportIdentity(as: epoch.rules) else { continue }
            let maps = try await store.mappings(epochID: baseline.id, published: unknown)
            guard !maps.isEmpty else { continue }
            let publishPath = publishURL(sibling, epochID: baseline.id)
            guard FileManager.default.fileExists(atPath: publishPath.appendingPathComponent("HEAD").path) else { continue }
            // Confirmed history only: maps written by an analysis that was never applied are not reused.
            let confirmed = Set(try await GitObjects.commits(siblingCheckpoint.remoteHead, in: managedGit(publishPath)))
            if localHeads == nil { localHeads = try await localBranchHeads(GitClient(path: repository.path, runner: runner)) }
            guard localHeads?[sibling.sourceRef] != nil else { continue }
            let scratch = "refs/bridge/sibling/\(sibling.id.uuidString)"
            _ = try await source.checked(["fetch", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules", "--", repository.path,
                                          "+\(sibling.sourceRef):\(scratch)"])
            guard let siblingHead = try await source.oid(scratch) else { continue }
            let local = Set(try await GitObjects.commits(siblingHead, in: source))
            _ = try? await source.run(["update-ref", "-d", scratch])
            for map in maps where confirmed.contains(map.published) && local.contains(map.canonical) {
                if let existing = found[map.published], existing.canonical != map.canonical { conflicting.insert(map.published) }
                else { found[map.published] = map }
            }
        }
        for oid in conflicting { found[oid] = nil }
        return found
    }

    /// One round trip instead of `ls-remote` + `fetch`: fetches the target branch into `ref` and returns its OID,
    /// or nil when the branch no longer exists on the remote.
    func fetchRemoteHead(_ target: PublishTarget, git: GitClient, ref: String) async throws -> String? {
        try await validateLocalRemote(target.url)
        let result = try await git.run(["fetch", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules", "--", target.url,
                                        "+\(target.targetRef):\(ref)"], timeout: 180)
        if result.exitCode != 0 {
            if String(decoding: result.stderr, as: UTF8.self).contains("couldn't find remote ref") { return nil }
            _ = try result.checked()
        }
        guard let head = try await git.oid(ref) else { throw BridgeError.stale("远端分支读取后不存在，请重新检查") }
        return head
    }

    /// Local bare remotes must be bare repositories outside the app's own state directory.
    func validateLocalRemote(_ url: String) async throws {
        guard case .local(let path) = try TargetURL.parse(url) else { return }
        guard !path.hasPrefix(root.path + "/"), path != root.path else { throw BridgeError.invalid("不能把应用对象库作为发布目标") }
        let remote = GitClient(path: path, runner: runner, managed: true)
        guard try await remote.text(["rev-parse", "--is-bare-repository"]) == "true" else { throw BridgeError.invalid(Self.localRemoteNotBare) }
    }

    /// Donor order for a new remote branch: donors whose remote head the new branch contains come first, then the
    /// nearest fork, the newest sync and the branch name, so the branch B started it from wins any disagreement.
    func donorPriority(_ heads: [(remoteHead: String, updated: Date, ref: String)], newHead: String, git: GitClient) async throws -> [Int] {
        var keys: [(index: Int, contained: Bool, distance: Int)] = []
        for (index, head) in heads.enumerated() {
            let contained = try await git.isAncestor(head.remoteHead, newHead)
            let distance = Int(try await git.text(["rev-list", "--count", "\(head.remoteHead)..\(newHead)"])) ?? Int.max
            keys.append((index, contained, distance))
        }
        return keys.sorted { a, b in
            if a.contained != b.contained { return a.contained }
            if a.distance != b.distance { return a.distance < b.distance }
            if heads[a.index].updated != heads[b.index].updated { return heads[a.index].updated > heads[b.index].updated }
            return heads[a.index].ref < heads[b.index].ref
        }.map(\.index)
    }
}
