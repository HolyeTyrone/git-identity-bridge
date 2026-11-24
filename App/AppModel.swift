import SwiftUI
import AppKit
import GitBridgeCore

@MainActor
final class TaskProgressState: ObservableObject {
    @Published var events: [ProgressEvent] = []
    @Published var latestEvent: ProgressEvent?

    func append(_ incoming: [ProgressEvent]) {
        guard let latest = incoming.last else { return }
        events = Array((events + incoming).suffix(2000))
        latestEvent = latest
    }
}

private final class ProgressBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [ProgressEvent] = []

    func append(_ event: ProgressEvent) {
        lock.lock(); defer { lock.unlock() }
        if event.fraction != nil, let latest = events.last,
           latest.taskID == event.taskID, latest.stage == event.stage, latest.stream == event.stream {
            events[events.count - 1] = event
            return
        }
        events.append(event)
        if events.count > 2000 { events.removeFirst(events.count - 2000) }
    }

    func drain() -> [ProgressEvent] {
        lock.lock(); defer { events = []; lock.unlock() }
        return events
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var repositories: [RepositoryRecord] = []
    @Published var projects: [ProjectRecord] = []
    @Published var projectMemberships: [UUID: UUID] = [:]
    @Published var projectDraft: ProjectDraft?
    @Published var projectToRemove: ProjectRecord?
    @Published var targets: [PublishTarget] = []
    @Published var inspections: [UUID: RepositoryInspection] = [:]
    @Published var checkpoints: [UUID: SyncCheckpoint] = [:]
    @Published var baselineEpochs: [UUID: MappingEpoch] = [:]
    @Published var tasks: [BridgeTask] = []
    @Published var syncPlans: [SyncPlan] = []
    @Published var publishPlans: [UUID: PublishPlan] = [:]
    @Published var diagnostics: [UUID: SSHDiagnostic] = [:]
    @Published var remoteDiscoveries: [UUID: RemoteBranchDiscovery] = [:]
    @Published var candidates: [SSHCandidate] = []
    @Published var selectedID: UUID?
    @Published var checkedIDs: Set<UUID> = []
    @Published var sidebarFilter: String = ""
    @Published var tab = WorkspaceTab.overview
    let presetStore = IdentityPresetStore()
    @Published var isBusy = false
    @Published var ready = false
    @Published var activeTitle = "启动检查"
    @Published var activeStarted: Date?
    let progress = TaskProgressState()
    @Published var errorText: String?
    @Published var infoText: String?
    @Published var publishBatch: PublishBatch?
    @Published var applyPreview: SyncPlan?
    @Published var targetDraft: PublishTarget?
    @Published var repositoryDraft: RepositoryRecord?
    @Published var remoteDraft: RemoteDraft?
    @Published var remotePlan: RemoteEditPlan?
    @Published var trustPlan: HostTrustPlan?
    @Published var showSettings = false
    @Published var showBatchRules = false
    @Published var diffText: String?
    @Published var gitPath: String
    @Published var gitInstallation: GitInstallation?
    @Published var rootPath: String
    var engine: BridgeEngine?
    private var activeJob: Task<Void, Never>?
    private var booted = false
    private let progressBuffer = ProgressBuffer()

    var focused: RepositoryRecord? { repositories.first { $0.id == selectedID } ?? repositories.first }
    var focusedInspection: RepositoryInspection? { focused.flatMap { inspections[$0.id] } }
    var selectedRepositories: [RepositoryRecord] { repositories.filter { checkedIDs.contains($0.id) } }
    var enabledTargets: [PublishTarget] { targets.filter { checkedIDs.contains($0.repositoryID) && $0.enabled } }
    var dirtyCheckedRepositories: [(RepositoryRecord, RepositoryInspection)] {
        selectedRepositories.compactMap { repo in
            guard let inspection = inspections[repo.id], !inspection.isExecutable else { return nil }
            return (repo, inspection)
        }
    }
    var cleanCheckedRepositoriesCount: Int {
        selectedRepositories.filter { repo in inspections[repo.id]?.isExecutable != false }.count
    }
    func skipDirtyRepositories() {
        let dirtyIDs = Set(dirtyCheckedRepositories.map { $0.0.id })
        checkedIDs.subtract(dirtyIDs)
        receive(ProgressEvent(stage: "批量范围调整", message: "已从批量范围跳过 \(dirtyIDs.count) 个待处理工作区，保留 \(checkedIDs.count) 个工作区"))
    }
    func selectCleanRepositories() {
        checkedIDs = Set(repositories.filter { inspections[$0.id]?.isExecutable != false }.map(\.id))
    }
    func targetGroups(repositoryID: UUID? = nil) -> [TargetGroup] {
        let values = targets.filter { repositoryID == nil || $0.repositoryID == repositoryID }
        return Dictionary(grouping: values, by: \.presentationID).values.map {
            TargetGroup(members: $0.sorted { $0.sourceRef.localizedStandardCompare($1.sourceRef) == .orderedAscending })
        }.sorted { $0.primary.name.localizedStandardCompare($1.primary.name) == .orderedAscending }
    }
    func targetMembers(_ target: PublishTarget) -> [PublishTarget] {
        let members = targets.filter { $0.repositoryID == target.repositoryID && $0.presentationID == target.presentationID }
        return members.isEmpty ? [target] : members
    }
    var helpersDirectory: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers") }

    init() {
        let environment = ProcessInfo.processInfo.environment
        gitPath = environment["GIB_GIT_PATH"] ?? UserDefaults.standard.string(forKey: "GitExecutable") ?? "/usr/bin/git"
        rootPath = environment["GIB_DATA_ROOT"] ?? UserDefaults.standard.string(forKey: "DataRoot") ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/GitIdentityBridge").path
        do { try createEngine() } catch { errorText = error.localizedDescription }
    }
    func createEngine() throws {
        engine = try BridgeEngine(root: URL(fileURLWithPath: rootPath), gitExecutable: gitPath,
                                  sshHelper: helpersDirectory.appendingPathComponent("GitBridgeSSH").path,
                                  askpassHelper: helpersDirectory.appendingPathComponent("GitBridgeAskpass").path)
        rootPath = engine!.root.path
    }
    func core() throws -> BridgeEngine {
        guard let engine else { throw BridgeError.invalid("应用状态不可用，请检查设置与恢复") }; return engine
    }
    func bootstrap() async {
        guard !booted else { return }; booted = true
        perform("启动、扫描与恢复") {
            let engine = try self.core(); try await engine.startup(); self.ready = true
            await self.refresh()
            if self.selectedID == nil { self.selectedID = self.repositories.first?.id }
            if self.checkedIDs.isEmpty { self.checkedIDs = Set(self.repositories.map(\.id)) }
            for repo in self.repositories {
                if Task.isCancelled { break }
                do { self.inspections[repo.id] = try await engine.inspect(repo.id, historyLimit: 1000, progress: self.progressSink) }
                catch { self.receive(ProgressEvent(stage: "扫描提示", message: "\(repo.name)：\(error.localizedDescription)")) }
            }
            for task in self.tasks where task.state == .unknown && task.kind == "push" {
                if Task.isCancelled { break }
                do { _ = try await engine.verifyUnknownPush(taskID: task.id, progress: self.progressSink) }
                catch { self.receive(ProgressEvent(taskID: task.id, stage: "待核验", message: error.localizedDescription)) }
            }
        }
        await activeJob?.value
    }
    func refresh() async {
        guard let engine else { return }
        do {
            gitInstallation = await engine.gitInstallation
            repositories = try await engine.store.repositories().sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            projects = try await engine.store.projects().sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            projectMemberships = try await engine.store.projectMemberships()
            targets = try await engine.store.targets().sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            let updatedTasks = try await engine.store.tasks()
            if tasks != updatedTasks { tasks = updatedTasks }
            syncPlans = try await engine.store.plans(SyncPlan.self, kind: "sync").sorted { $0.created > $1.created }
            publishPlans = Dictionary(uniqueKeysWithValues: try await engine.store.plans(PublishPlan.self, kind: "publish").map { ($0.id, $0) })
            diagnostics = Dictionary(uniqueKeysWithValues: try await engine.store.plans(SSHDiagnostic.self, kind: "ssh-diagnostic").map { ($0.targetID, $0) })
            remoteDiscoveries = Dictionary(uniqueKeysWithValues: try await engine.store.plans(RemoteBranchDiscovery.self, kind: "remote-branch-discovery").map { ($0.groupID, $0) })
            var updated: [UUID: SyncCheckpoint] = [:]
            var epochs: [UUID: MappingEpoch] = [:]
            for target in targets {
                if let checkpoint = try await engine.store.checkpoint(target.id) {
                    updated[target.id] = checkpoint
                    epochs[target.id] = try await engine.store.epoch(checkpoint.epochID)
                }
            }
            checkpoints = updated; baselineEpochs = epochs
        } catch { receive(ProgressEvent(stage: "读取状态失败", message: error.localizedDescription)) }
    }
    var progressSink: ProgressSink {
        let buffer = progressBuffer
        return { buffer.append($0) }
    }
    func isSyncPlanCurrent(_ plan: SyncPlan) -> Bool {
        guard targets.first(where: { $0.id == plan.target.id }) == plan.target, plan.usesCurrentImportIdentity else { return false }
        if checkpoints[plan.target.id] == nil && plan.checkpoint.operation == "branch-fork-anchor" {
            return true
        }
        guard let checkpoint = checkpoints[plan.target.id] else { return false }
        if checkpoint == plan.checkpoint { return true }
        return (plan.outcome == .noChanges || plan.outcome == .alreadyIntegrated) &&
            checkpoint.epochID == plan.epochID && checkpoint.remoteHead == plan.remoteHead &&
            checkpoint.canonicalAnchor == plan.restoredHead && checkpoint.localHeadAtSync == plan.sourceSnapshot.selectedOID
    }
    func needsPublishingMigration(_ target: PublishTarget) -> Bool {
        guard let baseline = baselineEpochs[target.id] else { return false }
        return baseline.sourceRef != target.sourceRef || baseline.targetRef != target.targetRef ||
            (try? TargetURL.normalized(baseline.url)) != (try? TargetURL.normalized(target.url)) ||
            !baseline.rules.hasSameExportIdentity(as: target.rules)
    }

    func receive(_ event: ProgressEvent) {
        progress.append(progressBuffer.drain() + [event])
    }
    func perform(_ title: String, onFailure: (@MainActor (Error) -> Void)? = nil, operation: @escaping @MainActor () async throws -> Void) {
        guard !isBusy else { return }
        isBusy = true; activeTitle = title; activeStarted = Date(); progress.latestEvent = nil
        activeJob = Task {
            let monitor = Task { [weak self] in
                var revision: UInt64?
                while !Task.isCancelled {
                    guard let self else { return }
                    self.progress.append(self.progressBuffer.drain())
                    if let engine = self.engine, let update = try? await engine.store.changedTasks(since: revision) {
                        revision = update.revision
                        if self.tasks != update.tasks { self.tasks = update.tasks }
                    }
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            do { try await operation() }
            catch {
                if !Task.isCancelled {
                    if let onFailure { onFailure(error) } else { errorText = Redactor.clean(error.localizedDescription) }
                }
                receive(ProgressEvent(stage: Task.isCancelled ? "已取消" : "操作停止", message: error.localizedDescription))
            }
            monitor.cancel(); await monitor.value
            progress.append(progressBuffer.drain())
            await refresh(); isBusy = false; activeTitle = "就绪"; activeStarted = nil
        }
    }
    func cancel() { activeJob?.cancel(); receive(ProgressEvent(stage: "取消请求", message: "正在停止进程组；已发生的远端写入会独立核验")) }
    func waitForIdle() async { await activeJob?.value }

    func pickRepositories(projectID: UUID? = nil) {
        let panel = NSOpenPanel(); panel.title = "选择本机 Git 工作区"; panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.allowsMultipleSelection = true
        if panel.runModal() == .OK { addRepositories(panel.urls, projectID: projectID) }
    }
    func addRepositories(_ urls: [URL], projectID: UUID? = nil) {
        perform("添加与扫描") {
            let engine = try self.core()
            for url in urls {
                let bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
                let repository = try await engine.addRepository(path: url.path, bookmark: bookmark)
                if let projectID { try await engine.assignRepositories([repository.id], to: projectID) }
                self.checkedIDs.insert(repository.id); self.selectedID = repository.id
                self.inspections[repository.id] = try await engine.inspect(repository.id, historyLimit: 1000)
            }
        }
    }
    func inspectFocused(full: Bool = false) {
        guard let focused else { return }
        perform(full ? "完整历史扫描" : "刷新仓库") { self.inspections[focused.id] = try await self.core().inspect(focused.id, historyLimit: full ? nil : 1000, progress: self.progressSink) }
    }
    func checkSelected() {
        perform("整批工作区检查") {
            guard !self.checkedIDs.isEmpty else { throw BridgeError.invalid("请勾选至少一个工作区") }
            let snapshots = try await self.core().preflight(repositoryIDs: Array(self.checkedIDs), progress: self.progressSink)
            self.infoText = "\(snapshots.count) 个选中工作区检查通过。计划创建、任务启动与最终应用仍会再次检查。"
        }
    }
    func preparePush(targetIDs: Set<UUID>? = nil, replacementTargetIDs: Set<UUID> = []) {
        if let targetIDs { checkedIDs.formUnion(targets.filter { targetIDs.contains($0.id) }.map(\.repositoryID)) }
        perform(replacementTargetIDs.isEmpty ? "第 2 步：生成隔离 Push 预览" : "预览用当前本机历史覆盖远端") {
            self.publishBatch = try await self.core().preparePublish(repositoryIDs: Array(self.checkedIDs), targetIDs: targetIDs,
                                                                    replacementTargetIDs: replacementTargetIDs, progress: self.progressSink)
        }
    }
    func executePush(_ batch: PublishBatch, migrations: Set<UUID>) {
        publishBatch = nil; tab = .tasks
        perform("发布与远端核验") { _ = try await self.core().executePublish(batch, approvedMigrations: migrations, progress: self.progressSink) }
    }
    func analyze(_ target: PublishTarget) {
        checkedIDs.insert(target.repositoryID); tab = .sync
        perform("拉回与隔离合并分析") {
            _ = try await self.core().analyzeSync(targetID: target.id, selectedRepositoryIDs: Array(self.checkedIDs), progress: self.progressSink)
        }
    }
    func discoverRemoteBranches(for target: PublishTarget) {
        perform("扫描远端全部分支") {
            let discovery = try await self.core().discoverRemoteBranches(targetID: target.id, progress: self.progressSink)
            self.remoteDiscoveries[discovery.groupID] = discovery
        }
    }
    func analyzeDiscoveredBranch(donor: PublishTarget, remoteRef: String, localRef: String? = nil) {
        checkedIDs.insert(donor.repositoryID); tab = .sync
        perform("拉回远端新分支并隔离预演") {
            _ = try await self.core().analyzeRemoteBranch(donorTargetID: donor.id, remoteRef: remoteRef, localRef: localRef, selectedRepositoryIDs: Array(self.checkedIDs), progress: self.progressSink)
            if let updatedDiscovery = try? await self.core().discoverRemoteBranches(targetID: donor.id) {
                self.remoteDiscoveries[updatedDiscovery.groupID] = updatedDiscovery
            }
        }
    }
    func apply(_ plan: SyncPlan) {
        applyPreview = nil
        perform("备份并受控应用") {
            let result = try await self.core().applySync(planID: plan.id, progress: self.progressSink)
            if result.task.state != .succeeded { throw BridgeError.stale(result.task.detail) }
            self.inspections[plan.target.repositoryID] = try await self.core().inspect(plan.target.repositoryID, historyLimit: 1000)
            if let updatedDiscovery = try? await self.core().discoverRemoteBranches(targetID: plan.target.id) {
                self.remoteDiscoveries[updatedDiscovery.groupID] = updatedDiscovery
            }
            if plan.outcome == .createBranch {
                self.infoText = "候选已应用：已在源工作区创建本地分支 \(plan.target.sourceBranch) 并启用同步基线。\n恢复记录：\(result.recovery.id.uuidString)\n原检出分支、工作文件及 remote / identity 配置保持不变。"
            } else {
                self.infoText = "候选已应用。恢复记录：\(result.recovery.id.uuidString)\n原 remote / identity 配置保留；后续发布请重新创建 Push 计划。"
            }
        }
    }
    func resolve(_ plan: SyncPlan) { perform("验证隔离冲突解决结果") { _ = try await self.core().readResolvedConflict(planID: plan.id) } }
    func viewDiff(_ plan: SyncPlan, file: String? = nil) { perform("读取候选 diff") { self.diffText = try await self.core().readSyncDiff(planID: plan.id, file: file) } }
    func openStaging(_ plan: SyncPlan) {
        guard let engine else { return }
        NSWorkspace.shared.open(engine.isolatedMergeDirectory(planID: plan.id))
    }
    func newTarget() {
        guard let repo = focused else { return }
        let author = repo.localAuthor ?? focusedInspection?.author ?? Identity(name: "", email: "")
        let committer = repo.localCommitter ?? focusedInspection?.committer ?? Identity(name: "", email: "")
        targetDraft = PublishTarget(repositoryID: repo.id, name: "发布目标", url: "", sourceRef: repo.sourceRef,
                                    targetRef: repo.sourceRef,
                                    rules: IdentityRules(author: .unify(author), committer: .unify(committer), importAuthor: .unify(author), importCommitter: .unify(committer)))
    }
    func saveTarget(_ target: PublishTarget) {
        targetDraft = nil
        perform("保存独立发布目标") { _ = try await self.core().saveTarget(target) }
    }
    func saveTargetConfiguration(_ targets: [PublishTarget], onFailure: @escaping @MainActor (Error) -> Void) {
        let returnToSync = tab == .sync
        perform("保存发布目标的分支与身份", onFailure: onFailure) {
            _ = try await self.core().saveTargets(targets)
            self.checkedIDs.formUnion(targets.map(\.repositoryID))
            self.tab = returnToSync ? .sync : .targets; self.targetDraft = nil
        }
    }
    func setEnabled(_ target: PublishTarget, _ enabled: Bool) { var updated = target; updated.enabled = enabled; saveTarget(updated) }
    func saveRepository(_ repository: RepositoryRecord) {
        repositoryDraft = nil
        perform("保存本机导入/合并身份") { try await self.core().saveRepository(repository); self.inspections[repository.id] = try await self.core().inspect(repository.id, historyLimit: 1000) }
    }
    func removeFocused() {
        guard let repository = focused else { return }
        perform("移除管理记录") {
            try await self.core().removeRepository(repository.id); self.checkedIDs.remove(repository.id)
            self.selectedID = self.repositories.first(where: { $0.id != repository.id })?.id
        }
    }
    func relocateFocused() {
        guard let repository = focused else { return }
        let panel = NSOpenPanel(); panel.title = "重新定位 \(repository.name)（保留 map）"; panel.canChooseFiles = false; panel.canChooseDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        perform("验证并重新定位") {
            let bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            _ = try await self.core().relocateRepository(id: repository.id, to: url.path, bookmark: bookmark)
            self.inspections[repository.id] = try await self.core().inspect(repository.id, historyLimit: 1000)
        }
    }
    func loadCandidates() { perform("读取公钥与 agent 候选") { self.candidates = try await self.core().ssh.candidates() } }
    func diagnose(_ target: PublishTarget) { perform("只读 Git 认证诊断") { _ = try await self.core().diagnostic(targetID: target.id, progress: self.progressSink) } }
    func scanHost(_ target: PublishTarget) { perform("获取 SSH 主机公钥（只读）") { self.trustPlan = try await self.core().ssh.scanHost(target: target) } }
    func trustHost(_ plan: HostTrustPlan) {
        trustPlan = nil
        perform("保存经确认的主机公钥") { try self.core().ssh.trustHost(plan) }
    }
    func verify(_ task: BridgeTask) {
        perform("恢复任务结果核验") {
            if task.kind == "push" { _ = try await self.core().verifyUnknownPush(taskID: task.id, progress: self.progressSink) }
            else if task.kind == "apply" {
                _ = try await self.core().verifyInterruptedApply(task.id)
                self.infoText = try await self.core().inspectRecovery(task.id)
            }
            else if task.kind == "remote-edit" {
                let plan = try await self.core().store.plan(RemoteEditPlan.self, id: task.id)
                self.infoText = "\(plan.remoteName)\n旧 fetch：\(plan.oldFetchURLs.joined(separator: "\n"))\n新 fetch：\(plan.newFetchURLs.joined(separator: "\n"))\n旧 push：\(plan.oldPushURLs.joined(separator: "\n"))\n新 push：\(plan.newPushURLs.joined(separator: "\n"))\n请先在概览刷新实际配置，再创建独立修复计划。"
            }
        }
    }
    func openTaskPlan(_ task: BridgeTask) {
        perform("恢复待执行发布计划") {
            let batches = try await self.core().store.plans(PublishBatch.self, kind: "publish-batch")
            guard let batch = batches.first(where: { $0.plans.contains { $0.id == task.id } }) else { throw BridgeError.invalid("没有此任务的完整批量计划，请重新生成") }
            self.publishBatch = batch
        }
    }
    func openLog(_ task: BridgeTask) {
        guard let engine else { return }
        let path = engine.root.appendingPathComponent("logs/\(task.id.uuidString).jsonl")
        if FileManager.default.fileExists(atPath: path.path) { NSWorkspace.shared.open(path) }
        else { infoText = "此任务没有子进程日志；结果已保存在 SQLite 任务记录中。" }
    }
    func startRemoteEdit(_ remote: RemoteInfo) {
        guard let repository = focused else { return }
        remoteDraft = RemoteDraft(id: UUID(), repositoryID: repository.id, name: remote.name, fetch: remote.fetchConfigured, push: remote.pushConfigured)
    }
    func prepareRemoteEdit(_ draft: RemoteDraft, fetch: [String], push: [String]) {
        remoteDraft = nil
        perform("准备独立 source remote 计划") { self.remotePlan = try await self.core().prepareRemoteEdit(repositoryID: draft.repositoryID, remoteName: draft.name, fetchURLs: fetch, pushURLs: push, selectedRepositoryIDs: Array(self.checkedIDs)) }
    }
    func applyRemote(_ plan: RemoteEditPlan) {
        remotePlan = nil
        perform("应用选定 remote URL 更新") {
            let result = try await self.core().applyRemoteEdit(planID: plan.id)
            if result.state != .succeeded { throw BridgeError.stale(result.detail) }
            self.inspections[plan.repositoryID] = try await self.core().inspect(plan.repositoryID, historyLimit: 1000)
        }
    }
    func pickGit() {
        let panel = NSOpenPanel(); panel.title = "选择 Git 可执行文件"; panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        perform("检测所选 Git") {
            guard FileManager.default.isExecutableFile(atPath: url.path) else { throw BridgeError.invalid("该文件不可执行") }
            _ = try await GitRunner(executable: url.path).run(["--version"]).checked()
            self.gitPath = url.path; UserDefaults.standard.set(url.path, forKey: "GitExecutable"); try self.createEngine(); try await self.core().startup(); self.ready = true
        }
    }
    func exportBackup() {
        let panel = NSSavePanel(); panel.title = "创建包含 SQLite、map 与 Git 对象的完整备份"; panel.nameFieldStringValue = "GitIdentityBridge-\(Date().formatted(.iso8601.year().month().day()))"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        perform("一致性备份") {
            let manifest = try await self.core().backup(to: url)
            self.infoText = "备份完成：\(url.path)\n\(manifest.repositories) 个仓库 / \(manifest.targets) 个目标 / \(manifest.files.count) 个校验文件。私钥未复制。"
        }
    }
    func importBackup() {
        let panel = NSOpenPanel(); panel.title = "选择完整备份目录"; panel.canChooseFiles = false; panel.canChooseDirectories = true
        guard panel.runModal() == .OK, let backup = panel.url else { return }
        perform("校验并恢复到新状态目录") {
            let manifest = try BridgeEngine.validateBackup(backup)
            let newRoot = URL(fileURLWithPath: self.rootPath).deletingLastPathComponent().appendingPathComponent("GitIdentityBridge-Restored-\(UUID().uuidString.prefix(8))")
            _ = try BridgeEngine.restoreBackup(from: backup, to: newRoot)
            self.rootPath = newRoot.path; UserDefaults.standard.set(newRoot.path, forKey: "DataRoot")
            try self.createEngine(); try await self.core().startup(); self.ready = true
            self.inspections = [:]
            self.infoText = "已校验 \(manifest.files.count) 个文件并恢复到 \(newRoot.path)。原应用状态目录保留；源工作区未更改。"
        }
    }
    func cleanup() {
        perform("清理已应用的 staging") {
            let paths = try await self.core().safeCleanupCandidates()
            try await self.core().cleanupStaging(paths)
            self.infoText = "已清理 \(paths.count) 个完成的 staging；map、对象库、checkpoint、冲突与恢复 bundle 保留。"
        }
    }
}

enum WorkspaceTab: String, CaseIterable, Identifiable { case overview = "概览与作者", targets = "发布目标与 SSH", sync = "拉回与合并", tasks = "任务与恢复"; var id: String { rawValue } }
struct RemoteDraft: Identifiable { var id: UUID; var repositoryID: UUID; var name: String; var fetch: [String]; var push: [String] }
