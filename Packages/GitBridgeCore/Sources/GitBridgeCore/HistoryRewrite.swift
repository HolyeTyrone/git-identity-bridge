import Foundation

public struct HistoryRewriteEngine: Sendable {
    public var store: BridgeStore
    public init(store: BridgeStore) { self.store = store }

    public func export(head: String, epoch: MappingEpoch, git: GitClient, taskID: UUID? = nil, progress: ProgressSink? = nil) async throws -> RewriteSummary {
        let existing = try await store.mappings(epochID: epoch.id)
        var canonical = Dictionary(uniqueKeysWithValues: existing.map { ($0.canonical, $0) })
        var reverse = Dictionary(uniqueKeysWithValues: existing.map { ($0.published, $0.canonical) })
        let ids = try await GitObjects.commits(head, in: git)
        var summary = RewriteSummary(head: "", total: ids.count, created: 0, reused: 0, identityChanges: 0, signaturesRemoved: 0, identityExamples: [])
        var identityPreview = IdentityPreviewAccumulator()
        for start in stride(from: 0, to: ids.count, by: 128) {
            try Task.checkCancellation()
            var pending: [CommitMapping] = []
            let objects = try await GitObjects.batch(Array(ids[start..<min(start + 128, ids.count)]), in: git)
            let reused = try Dictionary(uniqueKeysWithValues: await GitObjects.batch(objects.compactMap { canonical[$0.oid]?.published }, in: git).map { object in
                guard object.type == "commit" else { throw BridgeError.mapping("已保存 map 指向非 commit 对象") }
                return (object.oid, try CommitObject(data: object.data))
            })
            for object in objects {
                guard object.type == "commit" else { throw BridgeError.invalid("拓扑遍历返回非 commit 对象") }
                let commit = try CommitObject(data: object.data)
                let parents = try commit.parents.map { parent -> String in
                    guard let known = canonical[parent] else { throw BridgeError.mapping("canonical parent 没有映射：\(parent)") }; return known.published
                }
                if let known = canonical[object.oid] {
                    let published = reused[known.published]!
                    guard known.tree == commit.tree, known.canonicalParents == commit.parents, known.publishedParents == parents,
                          published.tree == commit.tree, published.parents == parents else { throw BridgeError.mapping("已保存 map 与真实对象的 parent/tree 不一致") }
                    identityPreview.record(.author, from: commit.author.identity, to: published.author.identity)
                    identityPreview.record(.committer, from: commit.committer.identity, to: published.committer.identity)
                    identityPreview.recordCoAuthors(from: commit, to: published)
                    summary.reused += 1; continue
                }
                let rewritten = try commit.rewrite(author: epoch.rules.author, committer: epoch.rules.committer, parents: parents, coAuthors: epoch.rules.coAuthors)
                let rewrittenObject = try CommitObject(data: rewritten.data)
                identityPreview.record(.author, from: commit.author.identity, to: rewrittenObject.author.identity)
                identityPreview.record(.committer, from: commit.committer.identity, to: rewrittenObject.committer.identity)
                identityPreview.recordCoAuthors(from: commit, to: rewrittenObject)
                let published = try await GitObjects.writeCommit(rewritten.data, in: git)
                if let other = reverse[published], other != object.oid { throw BridgeError.mapping("统一身份产生多对一 commit OID：\(other) / \(object.oid)") }
                let map = CommitMapping(epochID: epoch.id, canonical: object.oid, published: published, tree: commit.tree,
                                        canonicalParents: commit.parents, publishedParents: parents, direction: "export", provenance: "source-object")
                canonical[object.oid] = map; reverse[published] = object.oid; pending.append(map)
                summary.created += 1; summary.signaturesRemoved += rewritten.signaturesRemoved
                if rewritten.changedIdentity {
                    summary.identityChanges += 1
                    if summary.identityExamples.count < 8 {
                        summary.identityExamples.append("\(object.oid.prefix(10)) Author \(commit.author.identity.display) → \(epoch.rules.author.apply(commit.author.identity).display)；Committer \(commit.committer.identity.display) → \(epoch.rules.committer.apply(commit.committer.identity).display)")
                    }
                }
            }
            try await store.saveMappings(pending)
            progress?(ProgressEvent(taskID: taskID, stage: "历史改写", message: "\(min(start + 128, ids.count))/\(ids.count) commits · 新建 \(summary.created) / 复用 \(summary.reused)", fraction: ids.isEmpty ? nil : Double(min(start + 128, ids.count)) / Double(ids.count)))
        }
        guard let mapped = canonical[head] else { throw BridgeError.mapping("导出 tip 未生成映射") }
        summary.head = mapped.published
        summary.identityPreview = identityPreview.transitions
        _ = try await git.checked(["update-ref", "refs/heads/published", summary.head])
        _ = try await git.checked(["fsck", "--connectivity-only", "--no-dangling", summary.head])
        return summary
    }

    /// `siblings`: exact maps other branches of the repository confirmed (same URL and export identity), keyed by
    /// published OID. A remote commit found there reuses that original local commit instead of becoming a restored twin.
    public func restore(remoteHead: String, checkpoint: SyncCheckpoint, epoch: MappingEpoch, git: GitClient, siblings: [String: CommitMapping] = [:],
                        taskID: UUID? = nil, progress: ProgressSink? = nil) async throws -> RewriteSummary {
        let existing = try await store.mappings(epochID: epoch.id)
        var reverse = Dictionary(uniqueKeysWithValues: existing.map { ($0.published, $0) })
        var canonical = Dictionary(uniqueKeysWithValues: existing.map { ($0.canonical, $0.published) })
        guard let anchor = reverse[checkpoint.remoteHead], anchor.canonical == checkpoint.canonicalAnchor else { throw BridgeError.mapping("checkpoint 的精确反向 anchor 丢失") }
        let ids = try await GitObjects.commits(remoteHead, excluding: checkpoint.remoteHead, in: git)
        var summary = RewriteSummary(head: "", total: ids.count, created: 0, reused: 0, identityChanges: 0, signaturesRemoved: 0, identityExamples: [])
        var identityPreview = IdentityPreviewAccumulator()
        for start in stride(from: 0, to: ids.count, by: 128) {
            try Task.checkCancellation()
            var pending: [CommitMapping] = []
            let objects = try await GitObjects.batch(Array(ids[start..<min(start + 128, ids.count)]), in: git)
            let wanted = Array(Set(objects.compactMap { reverse[$0.oid]?.canonical ?? siblings[$0.oid]?.canonical }))
            let reused = try Dictionary(await GitObjects.batch(wanted, in: git).map { object in
                guard object.type == "commit" else { throw BridgeError.mapping("导入 map 指向非 commit 对象") }
                return (object.oid, try CommitObject(data: object.data))
            }, uniquingKeysWith: { first, _ in first })
            for object in objects {
                let commit = try CommitObject(data: object.data)
                if (summary.commitPreviews?.count ?? 0) < 30 {
                    if summary.commitPreviews == nil { summary.commitPreviews = [] }
                    summary.commitPreviews?.append(CommitPreview(oid: object.oid, commit: commit))
                }
                let parents = try commit.parents.map { oid -> String in
                    guard let known = reverse[oid] else { throw BridgeError.mapping("远端新增包含未知 parent（无法接回原历史）：\(oid)") }; return known.canonical
                }
                if let known = reverse[object.oid] {
                    let original = reused[known.canonical]!
                    guard known.tree == commit.tree, known.publishedParents == commit.parents, known.canonicalParents == parents,
                          original.tree == commit.tree, original.parents == parents else { throw BridgeError.mapping("导入 map 与真实对象的 parent/tree 不一致") }
                    identityPreview.record(.author, from: commit.author.identity, to: original.author.identity)
                    identityPreview.record(.committer, from: commit.committer.identity, to: original.committer.identity)
                    identityPreview.recordCoAuthors(from: commit, to: original)
                    summary.reused += 1; continue
                }
                if let sibling = siblings[object.oid], let original = reused[sibling.canonical], canonical[sibling.canonical] == nil,
                   sibling.tree == commit.tree, sibling.publishedParents == commit.parents, sibling.canonicalParents == parents,
                   original.tree == commit.tree, original.parents == parents {
                    identityPreview.record(.author, from: commit.author.identity, to: original.author.identity)
                    identityPreview.record(.committer, from: commit.committer.identity, to: original.committer.identity)
                    identityPreview.recordCoAuthors(from: commit, to: original)
                    let map = CommitMapping(epochID: epoch.id, canonical: sibling.canonical, published: object.oid, tree: commit.tree,
                                            canonicalParents: parents, publishedParents: commit.parents, direction: sibling.direction, provenance: "sibling-confirmed")
                    reverse[object.oid] = map; canonical[sibling.canonical] = object.oid; pending.append(map)
                    summary.reused += 1; continue
                }
                guard !commit.parents.isEmpty else { throw BridgeError.mapping("远端新增根节点没有可验证的原历史 anchor") }
                let rewritten = try commit.rewrite(author: epoch.rules.importAuthor, committer: epoch.rules.importCommitter, parents: parents, coAuthors: epoch.rules.importCoAuthors)
                let rewrittenObject = try CommitObject(data: rewritten.data)
                identityPreview.record(.author, from: commit.author.identity, to: rewrittenObject.author.identity)
                identityPreview.record(.committer, from: commit.committer.identity, to: rewrittenObject.committer.identity)
                identityPreview.recordCoAuthors(from: commit, to: rewrittenObject)
                let restored = try await GitObjects.writeCommit(rewritten.data, in: git)
                if let other = canonical[restored], other != object.oid { throw BridgeError.mapping("导入身份映射发生多对一，无法唯一恢复") }
                let map = CommitMapping(epochID: epoch.id, canonical: restored, published: object.oid, tree: commit.tree,
                                        canonicalParents: parents, publishedParents: commit.parents, direction: "import", provenance: "observed-remote-object")
                reverse[object.oid] = map; canonical[restored] = object.oid; pending.append(map)
                summary.created += 1; summary.signaturesRemoved += rewritten.signaturesRemoved
                if rewritten.changedIdentity { summary.identityChanges += 1 }
                if summary.identityExamples.count < 8 {
                    let deviation = epoch.rules.author.apply(commit.author.identity) != commit.author.identity || epoch.rules.committer.apply(commit.committer.identity) != commit.committer.identity || commit.coAuthors.identities.contains { epoch.rules.coAuthors.apply($0) != $0 }
                    summary.identityExamples.append("\(object.oid.prefix(10)) → \(restored.prefix(10))：\(commit.author.identity.display) → \(epoch.rules.importAuthor.apply(commit.author.identity).display)\(deviation ? "（协作者身份偏离导出规则；保留观察到的远端 OID）" : "")")
                }
            }
            try await store.saveMappings(pending)
            progress?(ProgressEvent(taskID: taskID, stage: "恢复远端身份", message: "\(min(start + 128, ids.count))/\(ids.count) 个新增节点", fraction: ids.isEmpty ? nil : Double(min(start + 128, ids.count)) / Double(ids.count)))
        }
        guard let tip = reverse[remoteHead], try await git.oid(tip.canonical) == tip.canonical else { throw BridgeError.mapping("恢复后的 canonical tip 缺失") }
        summary.head = tip.canonical
        summary.identityPreview = identityPreview.transitions
        summary.commitPreviews = summary.commitPreviews ?? []
        _ = try await git.checked(["update-ref", "refs/bridge/imported/\(epoch.id.uuidString)", tip.canonical])
        _ = try await git.checked(["fsck", "--connectivity-only", "--no-dangling", tip.canonical])
        return summary
    }

    func inheritConfirmedMappings(from checkpoint: SyncCheckpoint, into epoch: MappingEpoch, localHead: String, git: GitClient) async throws {
        guard checkpoint.epochID != epoch.id else { return }
        let baseline = try await store.epoch(checkpoint.epochID)
        guard baseline.targetID == epoch.targetID, baseline.repositoryID == epoch.repositoryID, checkpoint.targetID == epoch.targetID,
              try TargetURL.normalized(baseline.url) == TargetURL.normalized(epoch.url),
              baseline.sourceRef == epoch.sourceRef, baseline.targetRef == epoch.targetRef,
              baseline.rules.hasSameExportIdentity(as: epoch.rules) else {
            throw BridgeError.mapping("只有同一目标、分支和导出规则的已确认历史可以继承映射")
        }
        let previous = try await store.mappings(epochID: baseline.id)
        let reverse = Dictionary(uniqueKeysWithValues: previous.map { ($0.published, $0) })
        guard let anchor = reverse[checkpoint.remoteHead], anchor.canonical == checkpoint.canonicalAnchor, anchor.tree == checkpoint.tree else {
            throw BridgeError.mapping("继承导入版本时缺少 checkpoint 的精确 anchor")
        }
        // Only the confirmed remote ancestry is copied. Speculative import maps
        // from older previews must not fix the identity of unapplied commits.
        let ids = try await GitObjects.commits(checkpoint.remoteHead, in: git)
        let localIDs = Set(try await GitObjects.commits(localHead, in: git))
        let confirmed = try ids.map { oid -> CommitMapping in
            guard let map = reverse[oid], map.epochID == baseline.id, localIDs.contains(map.canonical) else {
                throw BridgeError.mapping("已确认远端历史缺少本机祖先或精确映射，停止继承")
            }
            return map
        }
        var inherited: [CommitMapping] = []
        for start in stride(from: 0, to: confirmed.count, by: 128) {
            try Task.checkCancellation()
            let chunk = Array(confirmed[start..<min(start + 128, confirmed.count)])
            let canonicalObjects = try await GitObjects.batch(chunk.map(\.canonical), in: git)
            let publishedObjects = try await GitObjects.batch(chunk.map(\.published), in: git)
            for index in chunk.indices {
                var map = chunk[index]
                let canonical = try CommitObject(data: canonicalObjects[index].data)
                let published = try CommitObject(data: publishedObjects[index].data)
                let expectedParents = try published.parents.map { parent -> String in
                    guard let known = reverse[parent] else { throw BridgeError.mapping("已确认历史存在未知 parent，停止继承") }
                    return known.canonical
                }
                guard canonicalObjects[index].type == "commit", publishedObjects[index].type == "commit",
                      canonical.tree == map.tree, published.tree == map.tree,
                      canonical.parents == map.canonicalParents, published.parents == map.publishedParents,
                      canonical.parents == expectedParents else {
                    throw BridgeError.mapping("已确认映射的真实 tree 或 parent 不一致，停止继承")
                }
                map.epochID = epoch.id
                inherited.append(map)
            }
        }
        try await store.saveMappings(inherited)
    }

    /// Verifies only confirmed ancestry shared with the incoming branch. An explicitly chosen
    /// donor is first; it can resolve disagreements with its maps, but not with other donors' maps.
    func collectCrossBranchConfirmedMappings(from sources: [(checkpoint: SyncCheckpoint, baseline: MappingEpoch, git: GitClient, sharedHeads: [String])], repositoryID: UUID, url: String, rules: IdentityRules, localBranchHeads: [String], sourceGit: GitClient,
                                             preferFirst: Bool) async throws -> (mappings: [CommitMapping], kept: [Int], ambiguous: Set<Int>) {
        guard !sources.isEmpty, !localBranchHeads.isEmpty else {
            throw BridgeError.mapping("缺少可用于恢复远端新分支的本机已同步基线")
        }
        for head in localBranchHeads { try ObjectID.validate(head) }
        let localIDs = Set(try await sourceGit.text(["rev-list", "--topo-order"] + Array(Set(localBranchHeads)).sorted() + ["--"]).split(separator: "\n").map(String.init))
        var collectedByPublished: [String: (map: CommitMapping, donor: Int)] = [:]
        var collectedByCanonical: [String: (map: CommitMapping, donor: Int)] = [:]

        var kept: [Int] = [], ambiguous: Set<Int> = []
        for (index, entry) in sources.enumerated() {
            let checkpoint = entry.checkpoint, baseline = entry.baseline
            guard baseline.repositoryID == repositoryID,
                  try TargetURL.normalized(baseline.url) == TargetURL.normalized(url),
                  baseline.rules.hasSameExportIdentity(as: rules) else {
                throw BridgeError.mapping("跨分支继承要求同一仓库、同一目标 URL 与一致的导出身份规则")
            }
            let previous = try await store.mappings(epochID: baseline.id)
            let reverse = Dictionary(uniqueKeysWithValues: previous.map { ($0.published, $0) })
            guard let anchor = reverse[checkpoint.remoteHead], anchor.canonical == checkpoint.canonicalAnchor, anchor.tree == checkpoint.tree else {
                throw BridgeError.mapping("基准分支缺少精确 checkpoint anchor")
            }
            let ids = try await entry.git.text(["rev-list", "--topo-order"] + entry.sharedHeads + ["--"]).split(separator: "\n").map(String.init)
            let confirmed = try ids.map { oid -> CommitMapping in
                guard let map = reverse[oid], map.epochID == baseline.id, localIDs.contains(map.canonical) else {
                    throw BridgeError.mapping("已确认基准分支缺少本机祖先或精确映射，停止恢复远端新分支")
                }
                return map
            }
            for start in stride(from: 0, to: confirmed.count, by: 128) {
                try Task.checkCancellation()
                let chunk = Array(confirmed[start..<min(start + 128, confirmed.count)])
                let canonicalObjects = try await GitObjects.batch(chunk.map(\.canonical), in: sourceGit)
                let publishedObjects = try await GitObjects.batch(chunk.map(\.published), in: entry.git)
                for index in chunk.indices {
                    let map = chunk[index]
                    let canonical = try CommitObject(data: canonicalObjects[index].data)
                    let published = try CommitObject(data: publishedObjects[index].data)
                    let expectedParents = try published.parents.map { parent -> String in
                        guard let known = reverse[parent] else { throw BridgeError.mapping("基准历史存在未知 parent，停止继承") }
                        return known.canonical
                    }
                    guard canonicalObjects[index].type == "commit", publishedObjects[index].type == "commit",
                          canonical.tree == map.tree, published.tree == map.tree,
                          canonical.parents == map.canonicalParents, published.parents == map.publishedParents,
                          canonical.parents == expectedParents else {
                        throw BridgeError.mapping("基准映射的真实 tree 或 parent 不一致，停止继承")
                    }
                }
            }
            var conflicts: Set<Int> = []
            for map in confirmed {
                if let existing = collectedByPublished[map.published], existing.map.canonical != map.canonical { conflicts.insert(existing.donor) }
                if let existing = collectedByCanonical[map.canonical], existing.map.published != map.published { conflicts.insert(existing.donor) }
            }
            if preferFirst && conflicts.contains(0) { continue }
            if !conflicts.isEmpty {
                ambiguous.formUnion(conflicts)
                ambiguous.insert(index)
                continue
            }
            for map in confirmed where collectedByPublished[map.published] == nil {
                collectedByPublished[map.published] = (map, index)
                collectedByCanonical[map.canonical] = (map, index)
            }
            kept.append(index)
        }
        return (collectedByPublished.values.map(\.map).sorted { $0.published < $1.published }, kept, ambiguous)
    }

    public func restoreFromConfirmedAncestry(remoteHead: String, excludingRemoteHeads: [String], epoch: MappingEpoch, git: GitClient, taskID: UUID? = nil, progress: ProgressSink? = nil) async throws -> RewriteSummary {
        let existing = try await store.mappings(epochID: epoch.id)
        var reverse = Dictionary(uniqueKeysWithValues: existing.map { ($0.published, $0) })
        var canonical = Dictionary(uniqueKeysWithValues: existing.map { ($0.canonical, $0.published) })
        for head in excludingRemoteHeads {
            guard reverse[head] != nil else { throw BridgeError.mapping("基准分支的远端 anchor 未写入目标映射版本") }
        }
        let ids = try await GitObjects.commits(remoteHead, excludingMany: excludingRemoteHeads, in: git)
        var summary = RewriteSummary(head: "", total: ids.count, created: 0, reused: 0, identityChanges: 0, signaturesRemoved: 0, identityExamples: [])
        var identityPreview = IdentityPreviewAccumulator()
        for start in stride(from: 0, to: ids.count, by: 128) {
            try Task.checkCancellation()
            var pending: [CommitMapping] = []
            let objects = try await GitObjects.batch(Array(ids[start..<min(start + 128, ids.count)]), in: git)
            let reused = try Dictionary(uniqueKeysWithValues: await GitObjects.batch(objects.compactMap { reverse[$0.oid]?.canonical }, in: git).map { object in
                guard object.type == "commit" else { throw BridgeError.mapping("导入 map 指向非 commit 对象") }
                return (object.oid, try CommitObject(data: object.data))
            })
            for object in objects {
                let commit = try CommitObject(data: object.data)
                if (summary.commitPreviews?.count ?? 0) < 30 {
                    if summary.commitPreviews == nil { summary.commitPreviews = [] }
                    summary.commitPreviews?.append(CommitPreview(oid: object.oid, commit: commit))
                }
                let parents = try commit.parents.map { oid -> String in
                    guard let known = reverse[oid] else { throw BridgeError.mapping("远端新分支包含未知 parent（不是已同步本机分支的衍生提交）：\(oid)") }
                    return known.canonical
                }
                if let known = reverse[object.oid] {
                    let original = reused[known.canonical]!
                    guard known.tree == commit.tree, known.publishedParents == commit.parents, known.canonicalParents == parents,
                          original.tree == commit.tree, original.parents == parents else { throw BridgeError.mapping("导入 map 与真实对象的 parent/tree 不一致") }
                    identityPreview.record(.author, from: commit.author.identity, to: original.author.identity)
                    identityPreview.record(.committer, from: commit.committer.identity, to: original.committer.identity)
                    identityPreview.recordCoAuthors(from: commit, to: original)
                    summary.reused += 1; continue
                }
                guard !commit.parents.isEmpty else { throw BridgeError.mapping("远端分支存在独立根提交，没有可验证的本机历史基线") }
                let rewritten = try commit.rewrite(author: epoch.rules.importAuthor, committer: epoch.rules.importCommitter, parents: parents, coAuthors: epoch.rules.importCoAuthors)
                let rewrittenObject = try CommitObject(data: rewritten.data)
                identityPreview.record(.author, from: commit.author.identity, to: rewrittenObject.author.identity)
                identityPreview.record(.committer, from: commit.committer.identity, to: rewrittenObject.committer.identity)
                identityPreview.recordCoAuthors(from: commit, to: rewrittenObject)
                let restored = try await GitObjects.writeCommit(rewritten.data, in: git)
                if let other = canonical[restored], other != object.oid { throw BridgeError.mapping("导入身份映射发生多对一，无法唯一恢复") }
                let map = CommitMapping(epochID: epoch.id, canonical: restored, published: object.oid, tree: commit.tree,
                                        canonicalParents: parents, publishedParents: commit.parents, direction: "import", provenance: "observed-remote-branch")
                reverse[object.oid] = map; canonical[restored] = object.oid; pending.append(map)
                summary.created += 1; summary.signaturesRemoved += rewritten.signaturesRemoved
                if rewritten.changedIdentity { summary.identityChanges += 1 }
                if summary.identityExamples.count < 8 {
                    summary.identityExamples.append("\(object.oid.prefix(10)) → \(restored.prefix(10))：\(commit.author.identity.display) → \(epoch.rules.importAuthor.apply(commit.author.identity).display)")
                }
            }
            try await store.saveMappings(pending)
            progress?(ProgressEvent(taskID: taskID, stage: "恢复远端分支身份", message: "\(min(start + 128, ids.count))/\(ids.count) 个新增节点", fraction: ids.isEmpty ? nil : Double(min(start + 128, ids.count)) / Double(ids.count)))
        }
        guard let tip = reverse[remoteHead], try await git.oid(tip.canonical) == tip.canonical else { throw BridgeError.mapping("恢复后的新分支 canonical tip 缺失") }
        summary.head = tip.canonical
        summary.identityPreview = identityPreview.transitions
        summary.commitPreviews = summary.commitPreviews ?? []
        _ = try await git.checked(["update-ref", "refs/bridge/imported/\(epoch.id.uuidString)", tip.canonical])
        _ = try await git.checked(["fsck", "--connectivity-only", "--no-dangling", tip.canonical])
        return summary
    }
}
