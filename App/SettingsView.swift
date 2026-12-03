import SwiftUI
import GitBridgeCore
import GitBridgeWorkflow

/// The Settings window (⌘,): Git and OpenSSH, identity presets, backup and restore, disk space.
struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettings().tabItem { Label("通用", systemImage: "gearshape") }
            PresetSettings().tabItem { Label("身份预设", systemImage: "person.text.rectangle") }
            BackupSettings().tabItem { Label("备份与恢复", systemImage: "externaldrive") }
            StorageSettings().tabItem { Label("空间", systemImage: "internaldrive") }
        }
        .frame(width: 820, height: 620)
    }
}

// MARK: 通用

struct GeneralSettings: View {
    @Environment(AppState.self) private var app
    @State private var installation: GitInstallation?
    @State private var ssh = ""
    @State private var message: String?
    @State private var working = false

    var body: some View {
        Form {
            Section("Git") {
                LabeledContent("路径") {
                    HStack {
                        Text(installation?.executable ?? AppActions.gitPath).font(.callout.monospaced()).textSelection(.enabled)
                        Button("选择 Git…") { chooseGit() }.disabled(working || app.tasks.isBusy).accessibilityIdentifier("settings-choose-git")
                    }
                }
                LabeledContent("版本", value: installation?.version ?? "未检测")
                if let features = installation?.verifiedFeatures, !features.isEmpty {
                    LabeledContent("已验证能力") { Text(features.joined(separator: "、")).font(.callout) }
                }
            }
            Section("OpenSSH") {
                Text(ssh.isEmpty ? "检测中…" : ssh).font(.callout.monospaced()).textSelection(.enabled)
                    .help("SSH 私钥由 OpenSSH / ssh-agent 使用；应用只保存路径、公钥指纹和 profile")
            }
            Section("数据") {
                LabeledContent("数据目录") { Text(app.rootPath).font(.callout.monospaced()).textSelection(.enabled) }
                Button("在 Finder 中显示") { AppActions.reveal(URL(fileURLWithPath: app.rootPath)) }
            }
            if let message { ErrorLine(text: message) }
        }
        .formStyle(.grouped)
        .task(id: app.rootPath) {
            installation = await app.engine.gitInstallation
            if ssh.isEmpty { ssh = await Self.sshVersion() }
        }
    }

    static func sshVersion() async -> String {
        do {
            let result = try await GitRunner(executable: "/usr/bin/ssh").run(["-V"], timeout: 10)
            let text = String(decoding: result.stderr + result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? "无法读取 /usr/bin/ssh 版本" : text
        } catch {
            return "无法运行 /usr/bin/ssh：\(Redactor.clean(error.localizedDescription))"
        }
    }

    /// Checks the file and `--version` first; only then is the choice saved and the engine replaced.
    private func chooseGit() {
        guard let url = AppActions.chooseFile(title: "选择 Git 可执行文件") else { return }
        message = nil; working = true
        let path = url.path, root = app.rootPath
        Task {
            defer { working = false }
            do {
                guard FileManager.default.isExecutableFile(atPath: path) else { throw BridgeError.invalid("不是可执行文件：\(path)") }
                let result = try await GitRunner(executable: path).run(["--version"], timeout: 20).checked()
                guard String(decoding: result.stdout, as: UTF8.self).hasPrefix("git version") else { throw BridgeError.invalid("这不是 Git：\(path)") }
                let engine = try AppActions.makeEngine(root: root, git: path)
                UserDefaults.standard.set(path, forKey: "GitExecutable")
                await app.replaceEngine(engine)
                installation = await app.engine.gitInstallation
            } catch {
                message = Redactor.clean(error.localizedDescription)
            }
        }
    }
}

// MARK: 身份预设

struct PresetSettings: View {
    @Environment(AppState.self) private var app
    @Environment(IdentityPresetStore.self) private var presets
    @State private var title = ""
    @State private var name = ""
    @State private var email = ""
    @State private var sshKeyPath: String?
    @State private var sshFingerprint: String?
    @State private var candidates: [SSHCandidate] = []
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            List {
                if presets.saved.isEmpty { Text("还没有身份预设").foregroundStyle(.secondary) }
                ForEach(presets.saved) { preset in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(preset.title)
                            Text("\(preset.name) <\(preset.email)>").font(.caption).foregroundStyle(.secondary)
                            if let fingerprint = preset.sshFingerprint ?? preset.sshKeyPath {
                                Label(fingerprint, systemImage: "key").font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                        }
                        Spacer()
                        Button { presets.removePreset(preset.id) } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("preset-remove-\(preset.title)")
                    }
                }
            }
            .frame(minHeight: 240)
            Text("添加预设").font(.headline)
            HStack {
                TextField("名称", text: $title).accessibilityIdentifier("preset-title")
                TextField("作者名", text: $name).accessibilityIdentifier("preset-name")
                TextField("邮箱", text: $email).accessibilityIdentifier("preset-email")
                Button("添加") { add() }.disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || email.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityIdentifier("preset-add")
            }
            .textFieldStyle(.roundedBorder)
            HStack(spacing: 8) {
                Menu(sshFingerprint ?? "关联 SSH key") {
                    if sshKeyPath != nil || sshFingerprint != nil {
                        Button("不关联 SSH key") { sshKeyPath = nil; sshFingerprint = nil }
                        Divider()
                    }
                    ForEach(candidates) { candidate in
                        Button("\(candidate.displayName) · \(candidate.shortFingerprint)") { selectKey(candidate) }
                    }
                    Divider()
                    Button("选择公钥文件…") { pickPublicKey() }
                }
                .fixedSize()
                if let path = sshKeyPath { Text(path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
            }
            ErrorLine(text: message)
        }
        .padding(20)
        .task { if candidates.isEmpty { candidates = (try? await app.engine.ssh.candidates()) ?? [] } }
    }

    private func selectKey(_ candidate: SSHCandidate) {
        if let path = candidate.keyPath { sshKeyPath = path; sshFingerprint = candidate.fingerprint; return }
        Task {
            do {
                let materialized = try await app.engine.ssh.materializeAgentPublicKey(fingerprint: candidate.fingerprint)
                sshKeyPath = materialized.keyPath; sshFingerprint = materialized.fingerprint
            } catch { message = Redactor.clean(error.localizedDescription) }
        }
    }

    private func pickPublicKey() {
        guard let url = AppActions.chooseFile(title: "选择公钥 .pub") else { return }
        Task {
            do {
                let candidate = try await app.engine.ssh.publicCandidate(path: url.path)
                sshKeyPath = candidate.keyPath ?? url.path; sshFingerprint = candidate.fingerprint
            } catch { message = Redactor.clean(error.localizedDescription) }
        }
    }

    private func add() {
        let identity = Identity(name: name.trimmingCharacters(in: .whitespacesAndNewlines), email: email.trimmingCharacters(in: .whitespacesAndNewlines))
        do { try identity.validate() } catch { message = Redactor.clean(error.localizedDescription); return }
        presets.savePreset(title: title, name: identity.name, email: identity.email, sshKeyPath: sshKeyPath, sshFingerprint: sshFingerprint)
        title = ""; name = ""; email = ""; sshKeyPath = nil; sshFingerprint = nil; message = nil
    }
}

// MARK: 备份与恢复

struct BackupSettings: View {
    @Environment(AppState.self) private var app
    @State private var backupPath = ""
    @State private var restorePath = ""
    @State private var backupResult: String?
    @State private var restoreResult: String?
    @State private var restoring = false

    private static func url(_ path: String) -> URL? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath)
    }

    var body: some View {
        Form {
            Section("备份") {
                HStack {
                    TextField("备份到", text: $backupPath, prompt: Text("应用目录外的新目录")).accessibilityIdentifier("settings-backup-path")
                    Button("选择…") {
                        if let url = AppActions.chooseSaveLocation(title: "备份到", name: "GitIdentityBridge 备份") { backupPath = url.path }
                    }
                }
                HStack {
                    Button("创建备份") { createBackup() }
                        .disabled(Self.url(backupPath) == nil || app.tasks.isBusy || restoring)
                        .help("包含应用数据库、隔离历史、恢复记录、SSH profile 和日志；不含源仓库与私钥正文")
                        .accessibilityIdentifier("settings-backup-create")
                    if let backupResult { Text(backupResult).font(.callout).textSelection(.enabled).accessibilityIdentifier("settings-backup-result") }
                }
            }
            Section("从备份恢复") {
                HStack {
                    TextField("备份目录", text: $restorePath, prompt: Text("之前创建的备份目录")).accessibilityIdentifier("settings-restore-path")
                    Button("选择…") {
                        if let url = AppActions.chooseFolders(title: "选择备份目录", multiple: false).first { restorePath = url.path }
                    }
                }
                HStack {
                    Button("恢复") { restore() }
                        .disabled(Self.url(restorePath) == nil || app.tasks.isBusy || restoring)
                        .help("校验清单和文件摘要后恢复到当前数据目录旁的新目录并切换，当前数据保持不动")
                        .accessibilityIdentifier("settings-backup-restore")
                    if let restoreResult { Text(restoreResult).font(.callout).textSelection(.enabled).accessibilityIdentifier("settings-restore-result") }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func createBackup() {
        guard let destination = Self.url(backupPath) else { return }
        backupResult = nil
        let engine = app.engine
        Task {
            let ok = await app.tasks.perform("创建备份") {
                let manifest = try await engine.backup(to: destination)
                backupResult = "备份完成：\(manifest.repositories) 个仓库、\(manifest.targets) 个发布目标、\(manifest.files.count) 个文件"
            }
            if !ok { backupResult = "备份失败：\(app.tasks.lastError ?? "")"; app.tasks.clearError() }
        }
    }

    /// Validates, copies into `GitIdentityBridge-Restored-<8>` beside the current data directory, then switches engines.
    private func restore() {
        guard let source = Self.url(restorePath) else { return }
        restoreResult = nil; restoring = true
        let newRoot = URL(fileURLWithPath: app.rootPath).deletingLastPathComponent()
            .appendingPathComponent("GitIdentityBridge-Restored-\(UUID().uuidString.prefix(8))")
        Task {
            defer { restoring = false }
            let ok = await app.tasks.perform("从备份恢复") {
                _ = try await Task.detached { try BridgeEngine.restoreBackup(from: source, to: newRoot) }.value
            }
            guard ok else { restoreResult = "恢复失败：\(app.tasks.lastError ?? "")"; app.tasks.clearError(); return }
            do {
                let engine = try AppActions.makeEngine(root: newRoot.path)
                if AppActions.dataRootOverride == nil { UserDefaults.standard.set(newRoot.path, forKey: "DataRoot") }
                await app.replaceEngine(engine)
                restoreResult = "已恢复到 \(newRoot.path)"
            } catch {
                restoreResult = "恢复的数据无法打开：\(Redactor.clean(error.localizedDescription))"
            }
        }
    }
}

// MARK: 空间

private func storageSize(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
}

struct StorageMetric: View {
    let title: String
    let bytes: Int64
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(storageSize(bytes)).font(.title3.weight(.semibold)).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Usage per repository and target, backup retention, pinning, planned cleanup and compaction.
struct StorageSettings: View {
    @Environment(AppState.self) private var app
    @State private var overview: StorageOverview?
    @State private var keepCount = 3
    @State private var automatic = false
    @State private var cleanupPlan: StorageCleanupPlan?
    @State private var selectedItems: Set<String> = []
    @State private var compactPlan: StorageCompactionPlan?
    @State private var receipts: [StorageCleanupReceipt] = []
    @State private var compactions: [StorageCompactionReceipt] = []
    @State private var status: String?
    @State private var loading = true

    private var engine: BridgeEngine { app.engine }
    private var busy: Bool { app.tasks.isBusy }

    private var policyChanged: Bool {
        guard let policy = overview?.policy else { return false }
        return policy.retainedApplicationBackups != keepCount || policy.automaticCleanup != automatic
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let overview {
                        HStack {
                            StorageMetric(title: "应用状态总计", bytes: overview.totalBytes)
                            StorageMetric(title: "隔离 Git 历史", bytes: overview.objectBytes)
                            StorageMetric(title: "恢复备份", bytes: overview.recoveryBytes)
                            StorageMetric(title: "可安全清理", bytes: overview.reclaimableBytes)
                        }
                        usage(overview)
                        retentionSettings
                        backups(overview.backups)
                        maintenance
                        history
                    } else if loading {
                        HStack { ProgressView(); Text("正在统计本地空间…") }.frame(maxWidth: .infinity).padding(40)
                    }
                    if let status { Text(status).font(.callout).textSelection(.enabled).accessibilityIdentifier("storage-status") }
                }
                .padding(2)
            }
            .accessibilityIdentifier("storage-management-scroll")
            HStack {
                if busy {
                    ProgressView().controlSize(.small)
                    Text(app.tasks.activeTitle ?? "").font(.caption)
                    Button("取消") { app.tasks.cancel() }
                }
                Spacer()
                Button("刷新占用") { run("统计空间") { try await reload(resetPolicy: true) } }.disabled(busy)
            }
        }
        .padding(20)
        .task(id: app.rootPath) {
            do { try await reload(resetPolicy: true) } catch { status = Redactor.clean(error.localizedDescription) }
            loading = false
        }
    }

    private func usage(_ overview: StorageOverview) -> some View {
        DisclosureGroup("各仓库与发布目标的占用") {
            ForEach(overview.repositories) { repository in
                VStack(alignment: .leading, spacing: 6) {
                    HStack { Text(repository.name).font(.headline); Spacer(); Text(storageSize(repository.totalBytes)).monospacedDigit() }
                    Text("本机隔离历史：\(storageSize(repository.sourceBytes)) · 恢复记录与备份：\(storageSize(repository.recoveryBytes))")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(repository.targets) { target in
                        HStack {
                            Text("\(target.name) · \(target.branch) · \(target.epochCount) 个历史版本")
                            Spacer()
                            Text(storageSize(target.bytes)).monospacedDigit()
                        }
                        .font(.caption)
                    }
                }
                .padding(.vertical, 8)
            }
            Text("隔离合并副本：\(storageSize(overview.stagingBytes)) · 日志：\(storageSize(overview.logBytes))。数值为当前磁盘分配量，外部完整备份需在其所在磁盘管理。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var retentionSettings: some View {
        GroupBox("备份保留策略") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Stepper("每个仓库分支保留最近 \(keepCount) 份成功合入的备份", value: $keepCount, in: 1...100)
                        .accessibilityIdentifier("retained-backup-count")
                    Spacer()
                    Button("保存保留策略") {
                        let keep = keepCount, auto = automatic
                        run("保存保留策略") {
                            try await engine.saveStoragePolicy(retainedApplicationBackups: keep, automaticCleanup: auto)
                            try await reload(resetPolicy: true)
                            status = auto ? "保留策略已保存；之后成功合入、推送及重启时自动清理。当前已有文件请查看下面的清理预览。"
                                : "保留策略已保存；自动清理关闭，文件只在确认清理计划后释放。"
                        }
                    }
                    .disabled(busy || !policyChanged)
                    .accessibilityIdentifier("save-storage-policy")
                }
                Toggle("启用自动清理已完成副本及超过保留数量的成功合入备份", isOn: $automatic)
                    .accessibilityIdentifier("automatic-storage-cleanup")
                Text("手动固定、失败、待核验和未完成合入的恢复信息继续保留。自动清理默认关闭，升级不会直接删除旧备份。远端历史替换备份单独保留。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(8).disabled(busy)
        }
        .onChange(of: keepCount) { _, _ in cleanupPlan = nil; compactPlan = nil }
        .onChange(of: automatic) { _, _ in cleanupPlan = nil; compactPlan = nil }
    }

    private func backups(_ entries: [StorageRecoveryBackup]) -> some View {
        GroupBox("合入前恢复备份") {
            if entries.isEmpty {
                Text("尚无合入前备份。").font(.caption).foregroundStyle(.secondary).padding(8)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(entries) { backup in
                            HStack(alignment: .top, spacing: 12) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("\(backup.repositoryName) · \(backup.branch)").font(.subheadline.weight(.medium))
                                    Text(backup.created, format: .dateTime.year().month().day().hour().minute()).font(.caption).foregroundStyle(.secondary)
                                    Text(backup.reason).font(.caption).foregroundStyle(backup.canCleanup ? .orange : .secondary)
                                }
                                Spacer()
                                Text(storageSize(backup.bytes)).font(.caption).monospacedDigit()
                                Toggle("固定", isOn: Binding(get: { backup.pinned }, set: { value in
                                    let id = backup.id
                                    run("更新备份固定状态") {
                                        try await engine.setRecoveryPinned(id, pinned: value)
                                        cleanupPlan = nil
                                        try await reload()
                                    }
                                }))
                                .toggleStyle(.checkbox).disabled(busy || !backup.bundlePresent)
                                .accessibilityIdentifier("pin-backup-\(backup.id.uuidString)")
                            }
                            Divider()
                        }
                    }
                    .padding(8)
                }
                .frame(maxHeight: 210)
                .accessibilityIdentifier("recovery-backup-list")
            }
        }
    }

    private var maintenance: some View {
        GroupBox("按计划清理与压缩") {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Button("预览可清理内容") {
                        run("检查清理范围") {
                            let plan = try await engine.prepareStorageCleanup()
                            cleanupPlan = plan; selectedItems = Set(plan.items.map(\.id)); compactPlan = nil
                        }
                    }
                    .accessibilityIdentifier("prepare-storage-cleanup")
                    Button("检查对象库压缩") {
                        run("核对精确映射与对象") { compactPlan = try await engine.prepareStorageCompaction(); cleanupPlan = nil }
                    }
                    .accessibilityIdentifier("prepare-storage-compaction")
                    if policyChanged { Text("先保存上面的保留策略。").font(.caption).foregroundStyle(.secondary) }
                }
                .disabled(busy || policyChanged)
                if let plan = cleanupPlan { cleanup(plan) }
                if let plan = compactPlan {
                    Text("已核对 \(plan.stores.count) 个隔离对象库、\(plan.protectedCommits) 个精确提交。压缩保留全部版本及不可达对象，完成后再核验 tree 和 parents；释放空间以实际结果为准。")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("确认压缩已核对的对象库") {
                        let sink = app.tasks.progressSink
                        run("压缩并核验隔离对象库") {
                            let result = try await engine.executeStorageCompaction(plan, progress: sink)
                            compactPlan = nil
                            try await reload()
                            let state = result.state == "succeeded" ? "完成" : "已停止"
                            status = result.freedBytes >= 0 ? "压缩\(state) · 净释放约 \(storageSize(result.freedBytes))。\n\(result.detail)"
                                : "压缩\(state) · 对象已保留，磁盘增加约 \(storageSize(-result.freedBytes))。\n\(result.detail)"
                        }
                    }
                    .disabled(busy || plan.stores.isEmpty)
                    .accessibilityIdentifier("execute-storage-compaction")
                }
                Text("清理前会再次检查固定状态、任务及文件内容。源文件夹、所有规则版本、map/checkpoint 和远端均不属于清理范围。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .padding(8)
        }
    }

    @ViewBuilder private func cleanup(_ plan: StorageCleanupPlan) -> some View {
        if plan.items.isEmpty {
            Text("没有符合当前保留策略的可清理内容。").font(.caption).foregroundStyle(.secondary)
        } else {
            Text("清理后，下面这些日期的合入前恢复文件或已合入的隔离副本将被释放。对应恢复记录仍保留，已释放的合入前文件无法再从该记录恢复。")
                .font(.caption).foregroundStyle(.orange)
            ForEach(plan.items) { item in
                Toggle(isOn: Binding(get: { selectedItems.contains(item.id) },
                                     set: { if $0 { selectedItems.insert(item.id) } else { selectedItems.remove(item.id) } })) {
                    HStack {
                        Text(item.label)
                        Text(item.created, format: .dateTime.month().day().hour().minute()).foregroundStyle(.secondary)
                        Spacer()
                        Text(storageSize(item.bytes)).monospacedDigit()
                    }
                }
                .toggleStyle(.checkbox).font(.caption).disabled(busy)
                .accessibilityIdentifier("cleanup-item-\(item.id)")
            }
            let bytes = plan.items.filter { selectedItems.contains($0.id) }.reduce(Int64(0)) { $0 + $1.bytes }
            Button("确认清理所选内容 · 释放约 \(storageSize(bytes))") {
                let selected = selectedItems, sink = app.tasks.progressSink
                run("释放已确认的恢复文件") {
                    let result = try await engine.executeStorageCleanup(plan, selectedIDs: selected, progress: sink)
                    cleanupPlan = nil
                    try await reload()
                    status = "\(result.state == "succeeded" ? "清理完成" : "清理已停止") · 已释放约 \(storageSize(result.freedBytes))。\n\(result.detail)"
                }
            }
            .buttonStyle(.borderedProminent).disabled(busy || selectedItems.isEmpty)
            .accessibilityIdentifier("execute-storage-cleanup")
        }
    }

    private var history: some View {
        DisclosureGroup("最近空间管理结果") {
            ForEach(receipts.prefix(3)) { result in
                Text("\(result.created.formatted()) · 清理 \(result.completedItems.count)/\(result.items.count) 项 · \(storageSize(result.freedBytes)) · \(result.detail)")
                    .font(.caption).textSelection(.enabled)
            }
            ForEach(compactions.prefix(3)) { result in
                Text("\(result.created.formatted()) · 压缩 \(result.completedStores.count) 个对象库 · \(result.detail)")
                    .font(.caption).textSelection(.enabled)
            }
        }
    }

    private func reload(resetPolicy: Bool = false) async throws {
        let engine = engine
        overview = try await engine.storageOverview()
        if resetPolicy, let policy = overview?.policy { keepCount = policy.retainedApplicationBackups; automatic = policy.automaticCleanup }
        receipts = try await engine.store.plans(StorageCleanupReceipt.self, kind: "storage-cleanup-receipt").sorted { $0.created > $1.created }
        compactions = try await engine.store.plans(StorageCompactionReceipt.self, kind: "storage-compaction-receipt").sorted { $0.created > $1.created }
    }

    private func run(_ title: String, _ operation: @escaping @MainActor () async throws -> Void) {
        status = nil
        Task {
            if !(await app.tasks.perform(title, operation)) { status = app.tasks.lastError; app.tasks.clearError() }
        }
    }
}
