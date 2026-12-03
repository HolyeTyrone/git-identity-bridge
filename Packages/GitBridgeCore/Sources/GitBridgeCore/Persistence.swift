import Foundation
import CSQLite

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private final class SQLiteConnection: @unchecked Sendable {
    var db: OpaquePointer?
    init(path: String) throws {
        let result = sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard result == SQLITE_OK else { throw BridgeError.persistence("SQLite 无法打开：\(path)") }
        sqlite3_busy_timeout(db, 5000)
    }
    deinit { sqlite3_close_v2(db) }
    func execute(_ sql: String, values: [Data] = []) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw error() }
        defer { sqlite3_finalize(statement) }
        for (index, data) in values.enumerated() {
            _ = data.withUnsafeBytes { sqlite3_bind_blob(statement, Int32(index + 1), $0.baseAddress, Int32($0.count), sqliteTransient) }
        }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw error() }
    }
    func script(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw error() }
    }
    func rows(_ sql: String, values: [Data] = []) throws -> [[Data]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw error() }
        defer { sqlite3_finalize(statement) }
        for (index, data) in values.enumerated() {
            _ = data.withUnsafeBytes { sqlite3_bind_blob(statement, Int32(index + 1), $0.baseAddress, Int32($0.count), sqliteTransient) }
        }
        var rows: [[Data]] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { return rows }
            guard code == SQLITE_ROW else { throw error() }
            rows.append((0..<sqlite3_column_count(statement)).map {
                let size = Int(sqlite3_column_bytes(statement, $0))
                guard size > 0, let bytes = sqlite3_column_blob(statement, $0) else { return Data() }
                return Data(bytes: bytes, count: size)
            })
        }
    }
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try script("BEGIN IMMEDIATE")
        do { let value = try body(); try script("COMMIT"); return value }
        catch { try? script("ROLLBACK"); throw error }
    }
    func error() -> BridgeError { .persistence("SQLite：\(Redactor.clean(String(cString: sqlite3_errmsg(db))))") }
}

/// A plan row written inside another store transaction.
struct StoredPlan: Sendable {
    let id: UUID
    let kind: String
    let json: Data
    init<T: Encodable>(_ value: T, id: UUID, kind: String) throws { self.id = id; self.kind = kind; json = try Codec.encode(value) }
}

public actor BridgeStore {
    public nonisolated let path: String
    private let connection: SQLiteConnection
    private var taskRevision: UInt64 = 0
    private static func key(_ value: UUID) -> Data { Data(value.uuidString.utf8) }

    public init(path: String) throws {
        self.path = path
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let connection = try SQLiteConnection(path: path); self.connection = connection
        try connection.script("PRAGMA foreign_keys=ON; PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;")
        let version = try connection.rows("PRAGMA user_version").first?.first.map { String(decoding: $0, as: UTF8.self) } ?? "0"
        guard version == "0" || version == "1" || version == "2" else { throw BridgeError.persistence("状态数据库 schema \(version) 比此应用新") }
        if version == "0" {
            try connection.transaction {
                try connection.script("""
                CREATE TABLE repositories(id BLOB PRIMARY KEY, json BLOB NOT NULL, hidden INTEGER NOT NULL DEFAULT 0);
                CREATE TABLE targets(id BLOB PRIMARY KEY, repository_id BLOB NOT NULL REFERENCES repositories(id), json BLOB NOT NULL);
                CREATE TABLE epochs(id BLOB PRIMARY KEY, target_id BLOB NOT NULL REFERENCES targets(id), json BLOB NOT NULL);
                CREATE TABLE mappings(epoch_id BLOB NOT NULL REFERENCES epochs(id), canonical BLOB NOT NULL, published BLOB NOT NULL, json BLOB NOT NULL, PRIMARY KEY(epoch_id,canonical), UNIQUE(epoch_id,published));
                CREATE TABLE checkpoints(target_id BLOB PRIMARY KEY REFERENCES targets(id), epoch_id BLOB NOT NULL REFERENCES epochs(id), json BLOB NOT NULL);
                CREATE TABLE tasks(id BLOB PRIMARY KEY, repository_id BLOB NOT NULL REFERENCES repositories(id), json BLOB NOT NULL);
                CREATE TABLE plans(id BLOB PRIMARY KEY, kind BLOB NOT NULL, json BLOB NOT NULL);
                PRAGMA user_version=1;
                """)
            }
        }
        if version != "2" {
            try connection.transaction {
                try connection.script("""
                CREATE TABLE projects(id BLOB PRIMARY KEY, json BLOB NOT NULL);
                CREATE TABLE project_repositories(repository_id BLOB PRIMARY KEY REFERENCES repositories(id) ON DELETE CASCADE, project_id BLOB NOT NULL REFERENCES projects(id) ON DELETE CASCADE);
                PRAGMA user_version=2;
                """)
            }
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    }
    public func repositories(includeHidden: Bool = false) throws -> [RepositoryRecord] {
        try connection.rows("SELECT json FROM repositories" + (includeHidden ? "" : " WHERE hidden=0")).map { try Codec.decode(RepositoryRecord.self, $0[0]) }
    }
    public func repository(_ id: UUID) throws -> RepositoryRecord {
        guard let data = try connection.rows("SELECT json FROM repositories WHERE id=?", values: [Self.key(id)]).first?.first else { throw BridgeError.invalid("仓库管理记录不存在") }
        return try Codec.decode(RepositoryRecord.self, data)
    }
    public func saveRepository(_ repo: RepositoryRecord) throws {
        try connection.execute("INSERT INTO repositories(id,json) VALUES(?,?) ON CONFLICT(id) DO UPDATE SET json=excluded.json,hidden=0", values: [Self.key(repo.id), try Codec.encode(repo)])
    }
    public func hideRepository(_ id: UUID) throws { try connection.execute("UPDATE repositories SET hidden=1 WHERE id=?", values: [Self.key(id)]) }
    public func targets(repositoryID: UUID? = nil) throws -> [PublishTarget] {
        let rows = try connection.rows("SELECT json FROM targets" + (repositoryID == nil ? "" : " WHERE repository_id=?"), values: repositoryID.map { [Self.key($0)] } ?? [])
        return try rows.map { try Codec.decode(PublishTarget.self, $0[0]) }
    }
    public func target(_ id: UUID) throws -> PublishTarget {
        guard let data = try connection.rows("SELECT json FROM targets WHERE id=?", values: [Self.key(id)]).first?.first else { throw BridgeError.invalid("发布目标不存在") }
        return try Codec.decode(PublishTarget.self, data)
    }
    public func saveTarget(_ target: PublishTarget) throws {
        try saveTargets([target])
    }
    public func saveTargets(_ targets: [PublishTarget]) throws {
        try connection.transaction { try writeTargetRows(targets) }
    }
    /// Optional repository record, targets (with their epochs) and plan rows in one transaction.
    func saveConfiguration(repository: RepositoryRecord? = nil, targets: [PublishTarget], plans: [StoredPlan]) throws {
        try connection.transaction {
            if let repository { try saveRepository(repository) }
            try writeTargetRows(targets)
            for plan in plans { try writePlanRow(plan) }
        }
    }
    func writePlanRow(_ plan: StoredPlan) throws {
        try connection.execute("INSERT INTO plans(id,kind,json) VALUES(?,?,?) ON CONFLICT(id) DO UPDATE SET kind=excluded.kind,json=excluded.json", values: [Self.key(plan.id), Data(plan.kind.utf8), plan.json])
    }
    private func writeTargetRows(_ targets: [PublishTarget]) throws {
        for target in targets {
            if let row = try connection.rows("SELECT json FROM targets WHERE id=?", values: [Self.key(target.id)]).first {
                guard try Codec.decode(PublishTarget.self, row[0]).repositoryID == target.repositoryID else { throw BridgeError.mapping("target 的 repositoryID 不可变") }
            }
            try connection.execute("INSERT INTO targets(id,repository_id,json) VALUES(?,?,?) ON CONFLICT(id) DO UPDATE SET json=excluded.json", values: [Self.key(target.id), Self.key(target.repositoryID), try Codec.encode(target)])
            try saveEpoch(MappingEpoch(target: target))
        }
    }
    public func epoch(_ id: UUID) throws -> MappingEpoch {
        guard let row = try connection.rows("SELECT json FROM epochs WHERE id=?", values: [Self.key(id)]).first else { throw BridgeError.mapping("epoch 丢失") }
        return try Codec.decode(MappingEpoch.self, row[0])
    }

    public func epochs(targetID: UUID) throws -> [MappingEpoch] {
        try connection.rows("SELECT json FROM epochs WHERE target_id=?", values: [Self.key(targetID)]).map { try Codec.decode(MappingEpoch.self, $0[0]) }
    }
    public func saveEpoch(_ epoch: MappingEpoch) throws {
        guard try target(epoch.targetID).repositoryID == epoch.repositoryID else { throw BridgeError.mapping("epoch 不能混用另一仓库的 target") }
        try epoch.rules.validate()
        if let row = try connection.rows("SELECT json FROM epochs WHERE id=?", values: [Self.key(epoch.id)]).first {
            let old = try Codec.decode(MappingEpoch.self, row[0])
            guard old.targetID == epoch.targetID, old.repositoryID == epoch.repositoryID, old.url == epoch.url,
                  old.sourceRef == epoch.sourceRef, old.targetRef == epoch.targetRef, old.rules == epoch.rules else {
                throw BridgeError.mapping("epoch 是不可变的，修改 URL、ref 或规则必须建立新 epoch")
            }
        } else {
            try connection.execute("INSERT INTO epochs(id,target_id,json) VALUES(?,?,?)", values: [Self.key(epoch.id), Self.key(epoch.targetID), try Codec.encode(epoch)])
        }
    }
    public func mappings(epochID: UUID) throws -> [CommitMapping] {
        try connection.rows("SELECT json FROM mappings WHERE epoch_id=?", values: [Self.key(epochID)]).map { try Codec.decode(CommitMapping.self, $0[0]) }
    }
    /// The maps of `epochID` whose published commit is one of `published` (looked up in chunks).
    public func mappings(epochID: UUID, published: [String]) throws -> [CommitMapping] {
        var result: [CommitMapping] = []
        for start in stride(from: 0, to: published.count, by: 400) {
            let chunk = published[start..<min(start + 400, published.count)]
            let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            result += try connection.rows("SELECT json FROM mappings WHERE epoch_id=? AND published IN (\(marks))",
                                          values: [Self.key(epochID)] + chunk.map { Data($0.utf8) }).map { try Codec.decode(CommitMapping.self, $0[0]) }
        }
        return result
    }
    public func saveMappings(_ maps: [CommitMapping]) throws {
        try connection.transaction {
            for map in maps {
                for oid in [map.canonical, map.published, map.tree] + map.canonicalParents + map.publishedParents { try ObjectID.validate(oid) }
                let oldRows = try connection.rows("SELECT json FROM mappings WHERE epoch_id=? AND (canonical=? OR published=?)", values: [Self.key(map.epochID), Data(map.canonical.utf8), Data(map.published.utf8)])
                if !oldRows.isEmpty {
                    for row in oldRows {
                        let old = try Codec.decode(CommitMapping.self, row[0])
                        guard old.canonical == map.canonical, old.published == map.published, old.tree == map.tree,
                              old.canonicalParents == map.canonicalParents, old.publishedParents == map.publishedParents else {
                            throw BridgeError.mapping("检测到多对一/反向歧义：\(map.canonical) ↔ \(map.published)，自动处理已停止")
                        }
                    }
                    continue
                }
                try connection.execute("INSERT INTO mappings(epoch_id,canonical,published,json) VALUES(?,?,?,?)", values: [Self.key(map.epochID), Data(map.canonical.utf8), Data(map.published.utf8), try Codec.encode(map)])
            }
        }
    }
    public func checkpoint(_ targetID: UUID) throws -> SyncCheckpoint? {
        try connection.rows("SELECT json FROM checkpoints WHERE target_id=?", values: [Self.key(targetID)]).first.map { try Codec.decode(SyncCheckpoint.self, $0[0]) }
    }
    public func saveCheckpoint(_ checkpoint: SyncCheckpoint) throws {
        guard try epoch(checkpoint.epochID).targetID == checkpoint.targetID else { throw BridgeError.mapping("checkpoint 不能混用另一 target 的 epoch") }
        for oid in [checkpoint.canonicalAnchor, checkpoint.remoteHead, checkpoint.localHeadAtSync, checkpoint.tree] { try ObjectID.validate(oid) }
        let maps = try connection.rows("SELECT json FROM mappings WHERE epoch_id=? AND canonical=? AND published=?", values: [Self.key(checkpoint.epochID), Data(checkpoint.canonicalAnchor.utf8), Data(checkpoint.remoteHead.utf8)])
        guard maps.count == 1 else { throw BridgeError.mapping("checkpoint 缺少精确 canonical ↔ remote anchor") }
        guard try Codec.decode(CommitMapping.self, maps[0][0]).tree == checkpoint.tree else { throw BridgeError.mapping("checkpoint tree 与精确 map 不一致") }
        try connection.execute("INSERT INTO checkpoints(target_id,epoch_id,json) VALUES(?,?,?) ON CONFLICT(target_id) DO UPDATE SET epoch_id=excluded.epoch_id,json=excluded.json", values: [Self.key(checkpoint.targetID), Self.key(checkpoint.epochID), try Codec.encode(checkpoint)])
    }
    // Remote verification and activation are separate steps. Commit the new epoch and baseline together.
    func confirmPublication(_ plan: PublishPlan, checkpoint confirmed: SyncCheckpoint) throws {
        try connection.transaction {
            let expected = plan.expectedTarget
            guard try target(expected.id) == expected, try checkpoint(expected.id) == plan.expectedCheckpoint else {
                throw BridgeError.stale("交出后目标配置或同步记录已改变；保留现有配置，请核验此任务")
            }
            guard confirmed.targetID == plan.target.id, confirmed.epochID == plan.target.epochID,
                  confirmed.canonicalAnchor == plan.snapshot.selectedOID, confirmed.remoteHead == plan.rewrite.head else {
                throw BridgeError.mapping("发布核验与计划的精确映射不一致")
            }
            if plan.historyReplacement != nil {
                var previous = plan.target; previous.epochID = expected.epochID
                guard plan.mode == .migration, previous == expected, plan.target.epochID != expected.epochID else {
                    throw BridgeError.mapping("历史覆盖只能切换本目标的独立映射版本")
                }
                try saveEpoch(MappingEpoch(target: plan.target))
                try connection.execute("UPDATE targets SET json=? WHERE id=?", values: [try Codec.encode(plan.target), Self.key(plan.target.id)])
            }
            try saveCheckpoint(confirmed)
        }
    }
    func activateImportedBranchTarget(_ expectedTarget: PublishTarget, checkpoint confirmed: SyncCheckpoint) throws {
        try connection.transaction {
            guard try target(expectedTarget.id) == expectedTarget, try checkpoint(expectedTarget.id) == nil else {
                throw BridgeError.stale("新分支目标配置或同步记录已改变；请重新检查后再合入")
            }
            guard confirmed.targetID == expectedTarget.id else {
                throw BridgeError.mapping("新分支同步记录与目标 ID 不一致")
            }
            let baseline = try epoch(confirmed.epochID)
            guard baseline.targetID == expectedTarget.id, baseline.repositoryID == expectedTarget.repositoryID,
                  baseline.sourceRef == expectedTarget.sourceRef, baseline.targetRef == expectedTarget.targetRef,
                  try TargetURL.normalized(baseline.url) == TargetURL.normalized(expectedTarget.url),
                  baseline.rules.hasSameImportIdentity(as: expectedTarget.rules) else {
                throw BridgeError.mapping("新分支同步记录的映射版本与目标配置不一致")
            }
            try requireUniqueEnabledDestination(expectedTarget)
            var activated = expectedTarget
            activated.enabled = true
            // The baseline epoch holds exactly the confirmed and restored maps of the applied
            // preview. Make it the target's current epoch together with the checkpoint, so a later
            // publish reuses it instead of inheriting into an epoch with stale preview maps.
            // An import-only epoch (pending export migration) keeps the configured target epoch.
            if baseline.url == expectedTarget.url, baseline.rules == expectedTarget.rules {
                activated.epochID = baseline.id
                try saveEpoch(MappingEpoch(target: activated))
            }
            try connection.execute("UPDATE targets SET json=? WHERE id=?", values: [try Codec.encode(activated), Self.key(activated.id)])
            try saveCheckpoint(confirmed)
        }
    }
    /// One remote branch may be managed by at most one enabled target (normalized URL + ref).
    func requireUniqueEnabledDestination(_ candidate: PublishTarget) throws {
        let destination = try TargetURL.normalized(candidate.url) + "#" + candidate.targetRef
        for other in try targets() where other.id != candidate.id && other.enabled {
            if (try? TargetURL.normalized(other.url) + "#" + other.targetRef) == destination {
                throw BridgeError.invalid("此远端分支已由另一个启用目标管理（\(other.displayName)）；请停用重复配置后再拉回或应用")
            }
        }
    }
    /// Discovery rows use a derived id. Rows from earlier builds used the group id itself
    /// (which can equal a target id shared with its ssh-diagnostic row); only such an old
    /// discovery row is retired, so a group never has two discovery rows.
    func saveRemoteBranchDiscovery(_ discovery: RemoteBranchDiscovery, id: UUID) throws {
        try connection.transaction {
            try connection.execute("DELETE FROM plans WHERE id=? AND kind=?", values: [Self.key(discovery.groupID), Data("remote-branch-discovery".utf8)])
            try savePlan(discovery, id: id, kind: "remote-branch-discovery")
        }
    }
    public func saveTask(_ task: BridgeTask) throws {
        var safeTask = task; safeTask.detail = Redactor.clean(task.detail)
        try connection.execute("INSERT INTO tasks(id,repository_id,json) VALUES(?,?,?) ON CONFLICT(id) DO UPDATE SET json=excluded.json", values: [Self.key(task.id), Self.key(task.repositoryID), try Codec.encode(safeTask)])
        taskRevision += 1
    }
    public func tasks() throws -> [BridgeTask] {
        try connection.rows("SELECT json FROM tasks").map { try Codec.decode(BridgeTask.self, $0[0]) }.sorted { $0.created > $1.created }
    }
    public func changedTasks(since revision: UInt64?) throws -> (revision: UInt64, tasks: [BridgeTask])? {
        guard revision != taskRevision else { return nil }
        return (taskRevision, try tasks())
    }
    public func task(_ id: UUID) throws -> BridgeTask {
        guard let row = try connection.rows("SELECT json FROM tasks WHERE id=?", values: [Self.key(id)]).first else { throw BridgeError.invalid("任务不存在") }
        return try Codec.decode(BridgeTask.self, row[0])
    }
    public func savePlan<T: Encodable>(_ plan: T, id: UUID, kind: String) throws {
        try connection.execute("INSERT INTO plans(id,kind,json) VALUES(?,?,?) ON CONFLICT(id) DO UPDATE SET kind=excluded.kind,json=excluded.json", values: [Self.key(id), Data(kind.utf8), try Codec.encode(plan)])
    }
    public func plan<T: Decodable>(_ type: T.Type, id: UUID) throws -> T {
        guard let row = try connection.rows("SELECT json FROM plans WHERE id=?", values: [Self.key(id)]).first else { throw BridgeError.invalid("计划不存在") }
        return try Codec.decode(type, row[0])
    }
    public func plans<T: Decodable>(_ type: T.Type, kind: String) throws -> [T] {
        try connection.rows("SELECT json FROM plans WHERE kind=?", values: [Data(kind.utf8)]).map { try Codec.decode(type, $0[0]) }
    }
    public func recoverInterruptedTasks() throws {
        for var task in try tasks() where [.running, .verifying].contains(task.state) {
            task.state = task.kind == "apply" ? .needsRecovery : .unknown
            task.detail = "应用上次退出时任务未完成，请读取实际 ref / 恢复记录核验"
            task.updated = Date(); try saveTask(task)
        }
    }
    public func backup(to destination: String) throws {
        let target = try SQLiteConnection(path: destination)
        guard let backup = sqlite3_backup_init(target.db, "main", connection.db, "main") else { throw target.error() }
        let code = sqlite3_backup_step(backup, -1)
        let finished = sqlite3_backup_finish(backup)
        guard code == SQLITE_DONE, finished == SQLITE_OK else { throw target.error() }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination)
    }
    public func integrityCheck() throws {
        let result = try connection.rows("PRAGMA integrity_check")
        guard result.count == 1, String(decoding: result[0][0], as: UTF8.self) == "ok" else { throw BridgeError.persistence("SQLite integrity_check 失败") }
        guard try connection.rows("PRAGMA foreign_key_check").isEmpty else { throw BridgeError.persistence("SQLite 外键校验失败") }
    }
}

extension BridgeStore {
    public func projects() throws -> [ProjectRecord] {
        try connection.rows("SELECT json FROM projects").map { try Codec.decode(ProjectRecord.self, $0[0]) }
    }

    public func projectMemberships() throws -> [UUID: UUID] {
        var memberships: [UUID: UUID] = [:]
        for row in try connection.rows("SELECT repository_id,project_id FROM project_repositories") {
            guard let repositoryID = UUID(uuidString: String(decoding: row[0], as: UTF8.self)),
                  let projectID = UUID(uuidString: String(decoding: row[1], as: UTF8.self)) else {
                throw BridgeError.persistence("项目归属记录含无效 UUID")
            }
            memberships[repositoryID] = projectID
        }
        return memberships
    }

    @discardableResult
    public func saveProject(_ project: ProjectRecord, repositoryIDs: Set<UUID>) throws -> ProjectRecord {
        try saveProject(project, repositoryIDs: repositoryIDs, plans: [])
    }

    /// Membership change plus plan rows (adjusted handoff bindings) in one transaction.
    @discardableResult
    func saveProject(_ project: ProjectRecord, repositoryIDs: Set<UUID>, plans: [StoredPlan]) throws -> ProjectRecord {
        var saved = project
        saved.name = saved.name.trimmingCharacters(in: .whitespacesAndNewlines)
        try saved.validate()
        guard try projects().allSatisfy({ $0.id == saved.id || $0.name.caseInsensitiveCompare(saved.name) != .orderedSame }) else {
            throw BridgeError.invalid("已有同名项目，请使用不同的项目名")
        }
        let visible = Set(try repositories().map(\.id))
        guard repositoryIDs.isSubset(of: visible) else { throw BridgeError.invalid("项目包含已移除或不存在的仓库，请刷新后重试") }
        try connection.transaction {
            try connection.execute("INSERT INTO projects(id,json) VALUES(?,?) ON CONFLICT(id) DO UPDATE SET json=excluded.json", values: [Self.key(saved.id), try Codec.encode(saved)])
            let previous = try projectMemberships()
            for repositoryID in visible where previous[repositoryID] == saved.id && !repositoryIDs.contains(repositoryID) {
                try connection.execute("DELETE FROM project_repositories WHERE repository_id=?", values: [Self.key(repositoryID)])
            }
            for repositoryID in repositoryIDs {
                try connection.execute("INSERT INTO project_repositories(repository_id,project_id) VALUES(?,?) ON CONFLICT(repository_id) DO UPDATE SET project_id=excluded.project_id", values: [Self.key(repositoryID), Self.key(saved.id)])
            }
            for plan in plans { try writePlanRow(plan) }
        }
        return saved
    }

    public func assignRepositories(_ repositoryIDs: Set<UUID>, to projectID: UUID?) throws {
        try assignRepositories(repositoryIDs, to: projectID, plans: [])
    }

    func assignRepositories(_ repositoryIDs: Set<UUID>, to projectID: UUID?, plans: [StoredPlan]) throws {
        let visible = Set(try repositories().map(\.id))
        guard repositoryIDs.isSubset(of: visible) else { throw BridgeError.invalid("待移动的仓库已移除或不存在") }
        if let projectID, try projects().allSatisfy({ $0.id != projectID }) { throw BridgeError.invalid("目标项目不存在") }
        try connection.transaction {
            for repositoryID in repositoryIDs {
                if let projectID {
                    try connection.execute("INSERT INTO project_repositories(repository_id,project_id) VALUES(?,?) ON CONFLICT(repository_id) DO UPDATE SET project_id=excluded.project_id", values: [Self.key(repositoryID), Self.key(projectID)])
                } else {
                    try connection.execute("DELETE FROM project_repositories WHERE repository_id=?", values: [Self.key(repositoryID)])
                }
            }
            for plan in plans { try writePlanRow(plan) }
        }
    }

    public func setProjectExpanded(_ projectID: UUID, expanded: Bool) throws {
        guard var project = try projects().first(where: { $0.id == projectID }) else { throw BridgeError.invalid("项目不存在") }
        project.isExpanded = expanded
        try connection.execute("UPDATE projects SET json=? WHERE id=?", values: [try Codec.encode(project), Self.key(projectID)])
    }

    func deletePlans(ids: [UUID]) throws {
        try connection.transaction {
            for id in ids { try connection.execute("DELETE FROM plans WHERE id=?", values: [Self.key(id)]) }
        }
    }

    public func removeProject(_ projectID: UUID) throws {
        try removeProject(projectID, plans: [])
    }

    func removeProject(_ projectID: UUID, plans: [StoredPlan]) throws {
        try connection.transaction {
            try connection.execute("DELETE FROM projects WHERE id=?", values: [Self.key(projectID)])
            for plan in plans { try writePlanRow(plan) }
        }
    }
}
