import Foundation
import Darwin

public struct StoragePolicy: Codable, Equatable, Sendable {
    public var retainedApplicationBackups: Int
    public var automaticCleanup: Bool
    public var pinnedRecoveries: Set<UUID>

    public init(retainedApplicationBackups: Int = 3, automaticCleanup: Bool = false, pinnedRecoveries: Set<UUID> = []) {
        self.retainedApplicationBackups = retainedApplicationBackups
        self.automaticCleanup = automaticCleanup
        self.pinnedRecoveries = pinnedRecoveries
    }

    private enum CodingKeys: String, CodingKey { case retainedApplicationBackups, automaticCleanup, pinnedRecoveries }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        retainedApplicationBackups = try values.decode(Int.self, forKey: .retainedApplicationBackups)
        automaticCleanup = try values.decode(Bool.self, forKey: .automaticCleanup)
        pinnedRecoveries = Set(try values.decode([UUID].self, forKey: .pinnedRecoveries))
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(retainedApplicationBackups, forKey: .retainedApplicationBackups)
        try values.encode(automaticCleanup, forKey: .automaticCleanup)
        try values.encode(pinnedRecoveries.sorted { $0.uuidString < $1.uuidString }, forKey: .pinnedRecoveries)
    }

    public func validate() throws {
        guard (1...100).contains(retainedApplicationBackups) else { throw BridgeError.invalid("每个仓库分支需保留 1～100 份成功应用备份") }
    }
}

public struct StorageTargetUsage: Codable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var branch: String
    public var epochCount: Int
    public var bytes: Int64
}

public struct StorageRepositoryUsage: Codable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var sourceBytes: Int64
    public var targets: [StorageTargetUsage]
    public var recoveryBytes: Int64
    public var totalBytes: Int64 { sourceBytes + targets.reduce(0) { $0 + $1.bytes } + recoveryBytes }
}

public struct StorageRecoveryBackup: Codable, Identifiable, Sendable {
    public var id: UUID
    public var repositoryID: UUID
    public var repositoryName: String
    public var branch: String
    public var created: Date
    public var bytes: Int64
    public var bundlePresent: Bool
    public var pinned: Bool
    public var canCleanup: Bool
    public var reason: String
    public var cleanupInterrupted: Bool
}

public enum StorageCleanupKind: String, Codable, Sendable { case staging, applicationBackup }

public struct StorageCleanupItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var kind: StorageCleanupKind
    public var recordID: UUID
    public var repositoryID: UUID
    public var label: String
    public var created: Date
    public var relativePaths: [String]
    public var bytes: Int64
    public var fingerprint: String
}

public struct StorageOverview: Codable, Sendable {
    public var policy: StoragePolicy
    public var totalBytes: Int64
    public var objectBytes: Int64
    public var recoveryBytes: Int64
    public var stagingBytes: Int64
    public var logBytes: Int64
    public var repositories: [StorageRepositoryUsage]
    public var backups: [StorageRecoveryBackup]
    public var cleanupCandidates: [StorageCleanupItem]
    public var reclaimableBytes: Int64 { cleanupCandidates.reduce(0) { $0 + $1.bytes } }
}

public struct StorageCleanupPlan: Codable, Identifiable, Sendable {
    public var id: UUID
    public var created: Date
    public var policy: StoragePolicy
    public var basisFingerprint: String
    public var includeBackups: Bool
    public var items: [StorageCleanupItem]
    public var reclaimableBytes: Int64 { items.reduce(0) { $0 + $1.bytes } }
}

public struct StorageCleanupReceipt: Codable, Identifiable, Sendable {
    public var id: UUID
    public var planID: UUID
    public var created: Date
    public var state: String
    public var items: [StorageCleanupItem]
    public var completedItems: [String]
    public var freedBytes: Int64
    public var detail: String
}

struct StorageCleanupBasis: Codable, Sendable {
    var policy: StoragePolicy
    var backups: [StorageRecoveryBackup]
    var items: [StorageCleanupItem]
}

private final class StorageEnumerationError: @unchecked Sendable {
    private let lock = NSLock()
    private var failure: Error?
    func capture(_ error: Error) { lock.lock(); failure = error; lock.unlock() }
    func check() throws {
        lock.lock(); let error = failure; lock.unlock()
        if let error { throw BridgeError.invalid("无法完整扫描应用存储目录：\(error.localizedDescription)") }
    }
}

enum ManagedStorageFiles {
    static func url(_ relative: String, root: URL) throws -> URL {
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard !relative.hasPrefix("/"), !parts.isEmpty,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }) else {
            throw BridgeError.invalid("非法应用存储路径")
        }
        var result = root
        for part in parts {
            result.appendPathComponent(String(part))
            var value = stat()
            if lstat(result.path, &value) == 0, value.st_mode & S_IFMT == S_IFLNK {
                throw BridgeError.invalid("应用存储路径含符号链接，保留文件并停止清理")
            }
        }
        return result
    }

    static func size(_ url: URL) throws -> Int64 {
        var value = stat()
        guard lstat(url.path, &value) == 0 else {
            if errno == ENOENT { return 0 }
            throw BridgeError.invalid("无法统计应用存储文件：\(url.lastPathComponent)")
        }
        var result = Int64(value.st_blocks) * 512
        if value.st_mode & S_IFMT != S_IFDIR { return result }
        let scan = StorageEnumerationError()
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [], options: [], errorHandler: { _, error in scan.capture(error); return false }) else {
            throw BridgeError.invalid("无法扫描应用存储目录")
        }
        for case let file as URL in enumerator {
            var entry = stat()
            guard lstat(file.path, &entry) == 0 else { throw BridgeError.stale("空间扫描期间文件发生变化，请刷新") }
            result += Int64(entry.st_blocks) * 512
            if entry.st_mode & S_IFMT == S_IFLNK { enumerator.skipDescendants() }
        }
        try scan.check()
        return result
    }

    static func fingerprint(_ relatives: [String], root: URL) throws -> String {
        var manifest: [String] = []
        for relative in relatives.sorted() {
            let base = try url(relative, root: root)
            guard FileManager.default.fileExists(atPath: base.path) else { manifest.append(relative + " missing"); continue }
            var files = [base]
            if (try base.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true {
                let scan = StorageEnumerationError()
                guard let enumerator = FileManager.default.enumerator(at: base, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [], errorHandler: { _, error in scan.capture(error); return false }) else {
                    throw BridgeError.invalid("无法读取待清理目录")
                }
                for case let file as URL in enumerator {
                    files.append(file)
                    if (try file.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink == true { enumerator.skipDescendants() }
                }
                try scan.check()
            }
            for file in files.sorted(by: { $0.path < $1.path }) {
                var value = stat()
                guard lstat(file.path, &value) == 0 else { throw BridgeError.stale("待清理文件发生变化，请重新预览") }
                let name = String(file.path.dropFirst(root.path.count + 1))
                switch value.st_mode & S_IFMT {
                case S_IFREG: manifest.append(name + " file " + (try FileSystem.fileDigest(file)))
                case S_IFDIR: manifest.append(name + " directory")
                case S_IFLNK: manifest.append(name + " symlink " + (try FileManager.default.destinationOfSymbolicLink(atPath: file.path)))
                default: throw BridgeError.invalid("待清理目录含非普通文件，保留并停止")
                }
            }
        }
        return Codec.digest(Data(manifest.joined(separator: "\0").utf8))
    }
}

extension BridgeEngine {
    static let storagePolicyID = UUID(uuidString: "A39AF5B4-2F51-4CDA-B017-C765C750DB08")!

    public func storagePolicy() async throws -> StoragePolicy {
        try await store.plans(StoragePolicy.self, kind: "storage-policy").first ?? StoragePolicy()
    }

    public func saveStoragePolicy(retainedApplicationBackups: Int, automaticCleanup: Bool) async throws {
        try await withLocks(["configuration"]) {
            var policy = try await self.storagePolicy()
            policy.retainedApplicationBackups = retainedApplicationBackups; policy.automaticCleanup = automaticCleanup
            try policy.validate()
            try await self.store.savePlan(policy, id: Self.storagePolicyID, kind: "storage-policy")
        }
    }

    public func setRecoveryPinned(_ id: UUID, pinned: Bool) async throws {
        try await withStorageLocks {
            let recovery = try await self.store.plan(RecoveryRecord.self, id: id)
            let bundle = try self.recoveryBackupPaths(recovery).first!
            guard FileManager.default.fileExists(atPath: try ManagedStorageFiles.url(bundle, root: self.root).path) else {
                throw BridgeError.invalid("这份恢复 bundle 已释放或缺失，不能通过固定操作恢复文件")
            }
            var policy = try await self.storagePolicy()
            if pinned { policy.pinnedRecoveries.insert(id) } else { policy.pinnedRecoveries.remove(id) }
            try await self.store.savePlan(policy, id: Self.storagePolicyID, kind: "storage-policy")
        }
    }

    func withStorageLocks<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> T {
        let repositories = try await store.repositories(includeHidden: true)
        return try await withLocks(["configuration"] + repositories.map(\.commonDirectory), body: body)
    }

    nonisolated func recoveryBackupPaths(_ record: RecoveryRecord) throws -> [String] {
        let directory = "checkpoints/\(record.id.uuidString)/"
        guard record.bundle == directory + "before-source.bundle", record.indexBackup == directory + "before.index" else {
            throw BridgeError.invalid("恢复记录的文件路径与任务不一致，保留并停止清理")
        }
        return [record.bundle, record.indexBackup]
    }

    func storageCleanupBasisLocked(includeBackups: Bool) async throws -> StorageCleanupBasis {
        let policy = try await storagePolicy(); try policy.validate()
        let records = try await store.plans(RecoveryRecord.self, kind: "recovery")
        let repositories = try await store.repositories(includeHidden: true)
        let tasks = Dictionary(uniqueKeysWithValues: try await store.tasks().map { ($0.id, $0) })
        let syncPlans = try await store.plans(SyncPlan.self, kind: "sync")
        let plans = Dictionary(uniqueKeysWithValues: syncPlans.map { ($0.id, $0) })
        let successful = records.filter {
            ["applied", "applied-confirmed"].contains($0.state) && tasks[$0.id]?.state == .succeeded &&
            tasks[$0.syncPlanID]?.state == .succeeded && $0.backupRemovedAt == nil &&
            FileManager.default.fileExists(atPath: root.appendingPathComponent($0.bundle).path)
        }
        let groups = Dictionary(grouping: successful) { $0.repositoryID.uuidString + "#" + $0.sourceSnapshot.selectedRef }
        var retained: Set<UUID> = []
        for group in groups.values {
            retained.formUnion(group.sorted { $0.created == $1.created ? $0.id.uuidString > $1.id.uuidString : $0.created > $1.created }
                .prefix(policy.retainedApplicationBackups).map(\.id))
        }
        var backups: [StorageRecoveryBackup] = [], items: [StorageCleanupItem] = []
        for record in records.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            let paths = try recoveryBackupPaths(record)
            let urls = try paths.map { try ManagedStorageFiles.url($0, root: root) }
            let present = FileManager.default.fileExists(atPath: urls[0].path)
            let bytes = try urls.reduce(Int64(0)) { try $0 + ManagedStorageFiles.size($1) }
            let pinned = policy.pinnedRecoveries.contains(record.id)
            let verified = ["applied", "applied-confirmed"].contains(record.state) && tasks[record.id]?.state == .succeeded &&
                tasks[record.syncPlanID]?.state == .succeeded && plans[record.syncPlanID]?.candidateHead == record.candidateHead
            let interrupted = record.backupCleanupStartedAt != nil && record.backupRemovedAt == nil
            let eligible = verified && !pinned && !retained.contains(record.id) && record.backupRemovedAt == nil && bytes > 0
            let reason: String
            if record.backupRemovedAt != nil { reason = "已按保留策略释放；恢复记录保留" }
            else if interrupted { reason = "上次清理中断，重新预览后可继续处理" }
            else if !present { reason = "恢复 bundle 缺失，需检查完整备份" }
            else if pinned { reason = "手动固定，长期保留" }
            else if !verified { reason = "失败、待核验或未完成应用，保留恢复信息" }
            else if retained.contains(record.id) { reason = "此仓库分支最近 \(policy.retainedApplicationBackups) 份成功应用，保留" }
            else { reason = "超过保留数量，可释放应用前 bundle 与 index" }
            let name = repositories.first { $0.id == record.repositoryID }?.name ?? "仓库"
            let branch = record.sourceSnapshot.selectedRef.replacingOccurrences(of: "refs/heads/", with: "")
            backups.append(StorageRecoveryBackup(id: record.id, repositoryID: record.repositoryID, repositoryName: name, branch: branch,
                                                 created: record.created, bytes: bytes, bundlePresent: present, pinned: pinned,
                                                 canCleanup: eligible, reason: reason, cleanupInterrupted: interrupted))
            if eligible && includeBackups {
                items.append(StorageCleanupItem(id: "backup-" + record.id.uuidString, kind: .applicationBackup, recordID: record.id,
                                                repositoryID: record.repositoryID, label: name + " · " + branch + " · 应用前备份",
                                                created: record.created, relativePaths: paths, bytes: bytes, fingerprint: ""))
            }
        }
        for plan in syncPlans.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            guard plan.outcome != .conflicts, tasks[plan.id]?.state == .succeeded, let candidate = plan.candidateHead else { continue }
            let relative = "staging/\(plan.id.uuidString)"
            let directory = try ManagedStorageFiles.url(relative, root: root)
            guard FileManager.default.fileExists(atPath: directory.path) else { continue }
            let stage = managedGit(directory.appendingPathComponent("merge"))
            guard try await stage.oid("HEAD") == candidate,
                  try await stage.checked(["status", "--porcelain=v2", "-z", "--untracked-files=all"]).stdout.isEmpty,
                  try await managedGit(sourceURL(plan.target.repositoryID)).oid(candidate) == candidate else { continue }
            let gitDirectory = try await stage.text(["rev-parse", "--absolute-git-dir"])
            let operationNames = ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply", "sequencer", "index.lock"]
            guard !operationNames.contains(where: { FileManager.default.fileExists(atPath: URL(fileURLWithPath: gitDirectory).appendingPathComponent($0).path) }) else { continue }
            let name = repositories.first { $0.id == plan.target.repositoryID }?.name ?? "仓库"
            items.append(StorageCleanupItem(id: relative, kind: .staging, recordID: plan.id, repositoryID: plan.target.repositoryID,
                                            label: name + " · " + plan.target.sourceBranch + " · 已应用隔离副本", created: plan.created,
                                            relativePaths: [relative], bytes: try ManagedStorageFiles.size(directory), fingerprint: ""))
        }
        return StorageCleanupBasis(policy: policy, backups: backups, items: items.sorted { $0.id < $1.id })
    }

    public func storageOverview() async throws -> StorageOverview {
        try await withStorageLocks {
            let basis = try await self.storageCleanupBasisLocked(includeBackups: true)
            let repositories = try await self.store.repositories(includeHidden: true)
            let targets = try await self.store.targets()
            let tasks = try await self.store.tasks()
            var usage: [StorageRepositoryUsage] = []
            for repository in repositories {
                var targetUsage: [StorageTargetUsage] = []
                for target in targets.filter({ $0.repositoryID == repository.id }) {
                    let epochs = try await self.store.epochs(targetID: target.id)
                    let url = try ManagedStorageFiles.url("repositories/\(repository.id.uuidString)/targets/\(target.id.uuidString)", root: self.root)
                    targetUsage.append(StorageTargetUsage(id: target.id, name: target.name, branch: target.targetBranch,
                                                         epochCount: epochs.count, bytes: try ManagedStorageFiles.size(url)))
                }
                var recoveryBytes: Int64 = 0
                let checkpointIDs = Set(basis.backups.filter { $0.repositoryID == repository.id }.map(\.id))
                    .union(tasks.filter { $0.repositoryID == repository.id }.map(\.id))
                for id in checkpointIDs {
                    recoveryBytes += try ManagedStorageFiles.size(ManagedStorageFiles.url("checkpoints/\(id.uuidString)", root: self.root))
                }
                let source = try ManagedStorageFiles.url("repositories/\(repository.id.uuidString)/source.git", root: self.root)
                usage.append(StorageRepositoryUsage(id: repository.id, name: repository.name, sourceBytes: try ManagedStorageFiles.size(source),
                                                    targets: targetUsage.sorted { $0.name < $1.name }, recoveryBytes: recoveryBytes))
            }
            func size(_ name: String) throws -> Int64 { try ManagedStorageFiles.size(ManagedStorageFiles.url(name, root: self.root)) }
            return StorageOverview(policy: basis.policy, totalBytes: try ManagedStorageFiles.size(self.root), objectBytes: try size("repositories"),
                                   recoveryBytes: try size("checkpoints"), stagingBytes: try size("staging"), logBytes: try size("logs"),
                                   repositories: usage.sorted { $0.name < $1.name }, backups: basis.backups.sorted { $0.created > $1.created },
                                   cleanupCandidates: basis.items)
        }
    }

    public func prepareStorageCleanup(includeBackups: Bool = true) async throws -> StorageCleanupPlan {
        try await withStorageLocks {
            let basis = try await self.storageCleanupBasisLocked(includeBackups: includeBackups)
            var items = basis.items
            for index in items.indices { items[index].fingerprint = try ManagedStorageFiles.fingerprint(items[index].relativePaths, root: self.root) }
            let plan = StorageCleanupPlan(id: UUID(), created: Date(), policy: basis.policy, basisFingerprint: try Codec.fingerprint(basis),
                                          includeBackups: includeBackups, items: items)
            try await self.store.savePlan(plan, id: plan.id, kind: "storage-cleanup-plan")
            return plan
        }
    }

    public func executeStorageCleanup(_ plan: StorageCleanupPlan, selectedIDs: Set<String>? = nil, progress: ProgressSink? = nil) async throws -> StorageCleanupReceipt {
        try await withStorageLocks {
            let saved = try await self.store.plan(StorageCleanupPlan.self, id: plan.id)
            guard try Codec.fingerprint(saved) == Codec.fingerprint(plan) else { throw BridgeError.stale("清理计划与保存记录不一致") }
            let basis = try await self.storageCleanupBasisLocked(includeBackups: plan.includeBackups)
            guard try Codec.fingerprint(basis) == plan.basisFingerprint else { throw BridgeError.stale("保留策略、固定状态或任务发生变化，请重新预览清理") }
            let ids = selectedIDs ?? Set(plan.items.map(\.id))
            guard ids.isSubset(of: Set(plan.items.map(\.id))) else { throw BridgeError.invalid("清理范围不在已展示计划内") }
            let items = plan.items.filter { ids.contains($0.id) }
            for item in items {
                guard try ManagedStorageFiles.fingerprint(item.relativePaths, root: self.root) == item.fingerprint else {
                    throw BridgeError.stale("待清理文件已变化，请重新预览；本次未删除文件")
                }
            }
            var receipt = StorageCleanupReceipt(id: UUID(), planID: plan.id, created: Date(), state: "running", items: items,
                                                completedItems: [], freedBytes: 0, detail: "清理已获确认，原工作区、map/checkpoint 与对象库保留")
            try await self.store.savePlan(receipt, id: receipt.id, kind: "storage-cleanup-receipt")
            do {
                for item in items {
                    try Task.checkCancellation()
                    guard try ManagedStorageFiles.fingerprint(item.relativePaths, root: self.root) == item.fingerprint else {
                        throw BridgeError.stale("清理期间文件发生变化，已停止并保存完成记录")
                    }
                    if item.kind == .applicationBackup {
                        var recovery = try await self.store.plan(RecoveryRecord.self, id: item.recordID)
                        recovery.backupCleanupStartedAt = Date()
                        try await self.saveRecoveryStorageState(recovery)
                    }
                    for path in item.relativePaths {
                        let url = try ManagedStorageFiles.url(path, root: self.root)
                        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
                    }
                    if item.kind == .applicationBackup {
                        var recovery = try await self.store.plan(RecoveryRecord.self, id: item.recordID)
                        recovery.backupRemovedAt = Date()
                        try await self.saveRecoveryStorageState(recovery)
                    }
                    receipt.completedItems.append(item.id); receipt.freedBytes += item.bytes
                    try await self.store.savePlan(receipt, id: receipt.id, kind: "storage-cleanup-receipt")
                    progress?(ProgressEvent(stage: "空间清理", message: item.label, fraction: Double(receipt.completedItems.count) / Double(max(1, items.count))))
                }
                receipt.state = "succeeded"; receipt.detail = "已释放所选恢复文件/隔离副本；历史恢复记录、map/checkpoint 和对象库保留"
            } catch {
                receipt.state = Task.isCancelled ? "cancelled" : "failed"
                receipt.detail = Redactor.clean(error.localizedDescription) + "；已完成项目保留在清理记录中，请刷新查看剩余文件"
            }
            try await self.store.savePlan(receipt, id: receipt.id, kind: "storage-cleanup-receipt")
            return receipt
        }
    }

    func saveRecoveryStorageState(_ recovery: RecoveryRecord) async throws {
        let relative = "checkpoints/\(recovery.id.uuidString)/recovery.json"
        let url = try ManagedStorageFiles.url(relative, root: root)
        // The database and JSON both carry a tombstone; interrupted deletion is
        // reconciled by inspecting the actual files, never by restoring old metadata.
        try await store.savePlan(recovery, id: recovery.id, kind: "recovery")
        try FileSystem.json(recovery, to: url)
    }

    func reconcileStorageCleanup() async throws {
        try await withStorageLocks {
            let records = try await self.store.plans(RecoveryRecord.self, kind: "recovery")
            for var recovery in records where recovery.backupCleanupStartedAt != nil {
                if recovery.backupRemovedAt == nil {
                    let paths = try self.recoveryBackupPaths(recovery)
                    if try paths.allSatisfy({ !FileManager.default.fileExists(atPath: try ManagedStorageFiles.url($0, root: self.root).path) }) {
                        recovery.backupRemovedAt = recovery.backupCleanupStartedAt
                    }
                }
                let json = try ManagedStorageFiles.url("checkpoints/\(recovery.id.uuidString)/recovery.json", root: self.root)
                let disk = try? FileSystem.read(RecoveryRecord.self, from: json)
                if disk?.backupRemovedAt != recovery.backupRemovedAt || disk?.backupCleanupStartedAt != recovery.backupCleanupStartedAt {
                    try await self.saveRecoveryStorageState(recovery)
                }
            }
            let receipts = try await self.store.plans(StorageCleanupReceipt.self, kind: "storage-cleanup-receipt")
            for var receipt in receipts where receipt.state == "running" {
                receipt.completedItems = []; receipt.freedBytes = 0
                for item in receipt.items {
                    if try item.relativePaths.allSatisfy({ !FileManager.default.fileExists(atPath: try ManagedStorageFiles.url($0, root: self.root).path) }) {
                        receipt.completedItems.append(item.id); receipt.freedBytes += item.bytes
                    }
                }
                receipt.state = receipt.completedItems.count == receipt.items.count ? "succeeded" : "interrupted"
                receipt.detail = "重启后核对已释放文件；剩余内容保留，需重新预览清理"
                try await self.store.savePlan(receipt, id: receipt.id, kind: "storage-cleanup-receipt")
            }
            let compactions = try await self.store.plans(StorageCompactionReceipt.self, kind: "storage-compaction-receipt")
            for var receipt in compactions where receipt.state == "running" {
                let plan = try await self.store.plan(StorageCompactionPlan.self, id: receipt.planID)
                receipt.afterBytes = try plan.stores.reduce(Int64(0)) { try $0 + ManagedStorageFiles.size(ManagedStorageFiles.url($1.relativePath, root: self.root)) }
                receipt.state = "interrupted"; receipt.detail = "压缩曾中断，重启后重新统计实际占用；对象与保护 ref 保留，请重新检查压缩计划"
                try await self.store.savePlan(receipt, id: receipt.id, kind: "storage-compaction-receipt")
            }
        }
    }

    public func runAutomaticStorageCleanup(progress: ProgressSink? = nil) async {
        do {
            guard try await storagePolicy().automaticCleanup else { return }
            let plan = try await prepareStorageCleanup()
            // A previously interrupted backup removal always requires a new manual review.
            let records = try await store.plans(RecoveryRecord.self, kind: "recovery")
            let interrupted = Set(records.filter { $0.backupCleanupStartedAt != nil && $0.backupRemovedAt == nil }.map(\.id))
            let ids = Set(plan.items.filter { $0.kind == .staging || !interrupted.contains($0.recordID) }.map(\.id))
            guard !ids.isEmpty else { return }
            let result = try await executeStorageCleanup(plan, selectedIDs: ids, progress: progress)
            progress?(ProgressEvent(stage: "自动空间清理", message: result.detail))
        } catch {
            // Maintenance failure cannot turn a verified Push/Apply into a failed operation.
            progress?(ProgressEvent(stage: "空间清理待处理", message: error.localizedDescription))
        }
    }
}
