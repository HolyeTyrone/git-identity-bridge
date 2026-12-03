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
        .frame(width: 840, height: 640)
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
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Card {
                    HStack(spacing: 10) {
                        ToneIconBadge(systemImage: "terminal", tone: .incoming, size: 30)
                        Text("Git").font(.headline)
                        if let version = installation?.version {
                            StatusCapsule(Pill(version, .success), icon: "checkmark")
                        } else {
                            StatusCapsule(Pill("未检测", .warning))
                        }
                        Spacer()
                        Button("选择 Git…") { chooseGit() }
                            .controlSize(.small)
                            .disabled(working || app.tasks.isBusy)
                            .accessibilityIdentifier("settings-choose-git")
                    }
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 8) {
                        GridRow {
                            Text("可执行文件").foregroundStyle(.secondary).frame(minWidth: 76, alignment: .leading)
                            Text(installation?.executable ?? AppActions.gitPath)
                                .font(.callout.monospaced())
                                .textSelection(.enabled)
                                .padding(.horizontal, 9).padding(.vertical, 5)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        if let features = installation?.verifiedFeatures, !features.isEmpty {
                            GridRow(alignment: .top) {
                                Text("已验证能力").foregroundStyle(.secondary).padding(.top, 3)
                                HStack(spacing: 6) {
                                    ForEach(features, id: \.self) { feature in
                                        StatusCapsule(Pill(feature, .neutral))
                                    }
                                }
                            }
                        }
                    }
                }

                Card {
                    HStack(spacing: 10) {
                        ToneIconBadge(systemImage: "key", tone: .neutral, size: 30)
                        Text("OpenSSH").font(.headline)
                        Spacer()
                        ShieldNote("私钥由系统保管")
                    }
                    Text(ssh.isEmpty ? "检测中…" : ssh)
                        .font(.callout.monospaced())
                        .foregroundStyle(ssh.isEmpty ? .secondary : .primary)
                        .textSelection(.enabled)
                        .padding(.horizontal, 9).padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .help("SSH 私钥由 OpenSSH / ssh-agent 使用；应用只保存路径、公钥指纹和 profile")
                }

                Card {
                    HStack(spacing: 10) {
                        ToneIconBadge(systemImage: "folder", tone: .neutral, size: 30)
                        Text("应用数据").font(.headline)
                        Spacer()
                        Button("在 Finder 中显示") { AppActions.reveal(URL(fileURLWithPath: app.rootPath)) }
                            .controlSize(.small)
                    }
                    Text(app.rootPath)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        .padding(.horizontal, 9).padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }

                if let message { ErrorLine(text: message) }
            }
            .padding(20)
        }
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
    @State private var keyPickerOpen = false
    @State private var message: String?

    private var selectedKeyTitle: String {
        if let candidate = candidates.first(where: { $0.fingerprint == sshFingerprint || (sshKeyPath != nil && ($0.keyPath == sshKeyPath || $0.publicPath == sshKeyPath)) }) {
            return "\(candidate.displayName) · \(candidate.shortFingerprint)"
        }
        if let path = sshKeyPath {
            let url = URL(fileURLWithPath: path)
            return url.pathExtension == "pub" ? url.deletingPathExtension().lastPathComponent : url.lastPathComponent
        }
        if let fp = sshFingerprint { return String(fp.prefix(16)) }
        return "关联 SSH key"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Card {
                    HStack(spacing: 10) {
                        ToneIconBadge(systemImage: "person.text.rectangle", tone: .incoming, size: 30)
                        Text("已保存预设").font(.headline)
                        StatusCapsule(Pill("\(presets.saved.count) 项", .neutral))
                        Spacer()
                    }
                    if presets.saved.isEmpty {
                        VStack(spacing: 6) {
                            Image(systemName: "person.crop.circle.badge.plus")
                                .font(.title2)
                                .foregroundStyle(.tertiary)
                            Text("还没有身份预设").font(.callout).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(presets.saved.enumerated()), id: \.element.id) { index, preset in
                                presetRow(preset)
                                if index < presets.saved.count - 1 { Divider().padding(.horizontal, 10) }
                            }
                        }
                        .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75))
                    }
                }

                Card(tone: .subtle) {
                    HStack(spacing: 10) {
                        ToneIconBadge(systemImage: "plus", tone: .neutral, size: 26)
                        Text("添加预设").font(.headline)
                        Spacer()
                    }
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 9) {
                        GridRow {
                            Text("名称").foregroundStyle(.secondary).frame(minWidth: 70, alignment: .leading)
                            TextField("例如：公司账号", text: $title)
                                .textFieldStyle(.roundedBorder)
                                .accessibilityIdentifier("preset-title")
                        }
                        GridRow {
                            Text("作者与邮箱").foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                TextField("作者名", text: $name).accessibilityIdentifier("preset-name")
                                TextField("邮箱", text: $email)
                                    .font(.callout.monospaced())
                                    .accessibilityIdentifier("preset-email")
                            }
                            .textFieldStyle(.roundedBorder)
                        }
                        GridRow {
                            Text("SSH key").foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                Button { keyPickerOpen.toggle() } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: "key").foregroundStyle(sshKeyPath == nil && sshFingerprint == nil ? Color.secondary : Color.blue)
                                        Text(selectedKeyTitle).lineLimit(1)
                                        Image(systemName: "chevron.down").font(.caption2).foregroundStyle(.tertiary)
                                    }
                                }
                                .popover(isPresented: $keyPickerOpen, arrowEdge: .bottom) {
                                    SSHKeyCandidatePopover(
                                        candidates: candidates,
                                        selectedPath: sshKeyPath,
                                        selectedFingerprint: sshFingerprint,
                                        matchEmail: email,
                                        allowClear: true,
                                        onSelect: { candidate in
                                            keyPickerOpen = false
                                            selectKey(candidate)
                                        },
                                        onClear: {
                                            keyPickerOpen = false
                                            sshKeyPath = nil
                                            sshFingerprint = nil
                                        },
                                        onPickFile: {
                                            keyPickerOpen = false
                                            pickPublicKey()
                                        }
                                    )
                                }
                                Spacer()
                                Button("添加") { add() }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || email.trimmingCharacters(in: .whitespaces).isEmpty)
                                    .accessibilityIdentifier("preset-add")
                            }
                        }
                    }
                    ErrorLine(text: message)
                }
            }
            .padding(20)
        }
        .task { if candidates.isEmpty { candidates = (try? await app.engine.ssh.candidates()) ?? [] } }
    }

    private func presetRow(_ preset: IdentityPreset) -> some View {
        HStack(spacing: 11) {
            ToneIconBadge(systemImage: "person", tone: .incoming, size: 28)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(preset.title).font(.callout.weight(.semibold))
                    if let keyLabel = presetKeyLabel(preset) {
                        StatusCapsule(Pill(keyLabel, .neutral), icon: "key")
                            .help(preset.sshKeyPath ?? preset.sshFingerprint ?? "")
                    }
                }
                Text("\(preset.name) <\(preset.email)>")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Spacer()
            Button { presets.removePreset(preset.id) } label: {
                Image(systemName: "trash").foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("删除预设")
            .accessibilityIdentifier("preset-remove-\(preset.title)")
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
    }

    private func presetKeyLabel(_ preset: IdentityPreset) -> String? {
        if let path = preset.sshKeyPath {
            let url = URL(fileURLWithPath: path)
            let stem = url.pathExtension == "pub" ? url.deletingPathExtension().lastPathComponent : url.lastPathComponent
            if let fp = preset.sshFingerprint {
                let short = fp.count > 16 ? "\(fp.prefix(15))…" : fp
                return "\(stem) · \(short)"
            }
            return stem
        }
        if let fp = preset.sshFingerprint {
            return fp.count > 18 ? "\(fp.prefix(17))…" : fp
        }
        return nil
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
    @State private var backupSucceeded = true
    @State private var restoreResult: String?
    @State private var restoreSucceeded = true
    @State private var restoring = false

    private static func url(_ path: String) -> URL? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Card {
                    HStack(spacing: 10) {
                        ToneIconBadge(systemImage: "arrow.up.doc", tone: .incoming, size: 30)
                        Text("创建备份").font(.headline)
                        Spacer()
                        ShieldNote("不含源仓库与私钥")
                    }
                    HStack(spacing: 8) {
                        TextField("应用目录外的新目录", text: $backupPath)
                            .textFieldStyle(.roundedBorder)
                            .font(.callout.monospaced())
                            .accessibilityIdentifier("settings-backup-path")
                        Button("选择…") {
                            if let url = AppActions.chooseSaveLocation(title: "备份到", name: "GitIdentityBridge 备份") { backupPath = url.path }
                        }
                    }
                    HStack {
                        Spacer()
                        Button("创建备份") { createBackup() }
                            .buttonStyle(.borderedProminent)
                            .disabled(Self.url(backupPath) == nil || app.tasks.isBusy || restoring)
                            .help("包含应用数据库、隔离历史、恢复记录、SSH profile 和日志；不含源仓库与私钥正文")
                            .accessibilityIdentifier("settings-backup-create")
                    }
                    if let backupResult {
                        Card(tone: backupSucceeded ? .success : .danger, padding: 10) {
                            HStack(spacing: 8) {
                                Image(systemName: backupSucceeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .foregroundStyle(backupSucceeded ? Color.green : Color.red)
                                Text(backupResult)
                                    .font(.callout)
                                    .textSelection(.enabled)
                                    .accessibilityIdentifier("settings-backup-result")
                            }
                        }
                    }
                }

                Card {
                    HStack(spacing: 10) {
                        ToneIconBadge(systemImage: "arrow.down.doc", tone: .override, size: 30)
                        Text("从备份恢复").font(.headline)
                        Spacer()
                        ShieldNote("恢复到新目录，原数据不变")
                    }
                    HStack(spacing: 8) {
                        TextField("之前创建的备份目录", text: $restorePath)
                            .textFieldStyle(.roundedBorder)
                            .font(.callout.monospaced())
                            .accessibilityIdentifier("settings-restore-path")
                        Button("选择…") {
                            if let url = AppActions.chooseFolders(title: "选择备份目录", multiple: false).first { restorePath = url.path }
                        }
                    }
                    HStack {
                        Spacer()
                        Button("恢复") { restore() }
                            .disabled(Self.url(restorePath) == nil || app.tasks.isBusy || restoring)
                            .help("校验清单和文件摘要后恢复到当前数据目录旁的新目录并切换，当前数据保持不动")
                            .accessibilityIdentifier("settings-backup-restore")
                    }
                    if let restoreResult {
                        Card(tone: restoreSucceeded ? .success : .danger, padding: 10) {
                            HStack(spacing: 8) {
                                Image(systemName: restoreSucceeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .foregroundStyle(restoreSucceeded ? Color.green : Color.red)
                                Text(restoreResult)
                                    .font(.callout)
                                    .textSelection(.enabled)
                                    .accessibilityIdentifier("settings-restore-result")
                            }
                        }
                    }
                }
            }
            .padding(20)
        }
    }

    private func createBackup() {
        guard let destination = Self.url(backupPath) else { return }
        backupResult = nil
        let engine = app.engine
        Task {
            let ok = await app.tasks.perform("创建备份") {
                let manifest = try await engine.backup(to: destination)
                backupSucceeded = true
                backupResult = "备份完成：\(manifest.repositories) 个仓库、\(manifest.targets) 个发布目标、\(manifest.files.count) 个文件"
            }
            if !ok {
                backupSucceeded = false
                backupResult = "备份失败：\(app.tasks.lastError ?? "")"
                app.tasks.clearError()
            }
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
            guard ok else {
                restoreSucceeded = false
                restoreResult = "恢复失败：\(app.tasks.lastError ?? "")"
                app.tasks.clearError()
                return
            }
            do {
                let engine = try AppActions.makeEngine(root: newRoot.path)
                if AppActions.dataRootOverride == nil { UserDefaults.standard.set(newRoot.path, forKey: "DataRoot") }
                await app.replaceEngine(engine)
                restoreSucceeded = true
                restoreResult = "已恢复到 \(newRoot.path)"
            } catch {
                restoreSucceeded = false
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
    var systemImage: String = "internaldrive"
    var tone: Tone = .neutral

    var body: some View {
        Card(tone: tone == .warning && bytes > 0 ? .warning : .plain, padding: 12) {
            HStack(spacing: 7) {
                ToneIconBadge(systemImage: systemImage, tone: bytes > 0 ? tone : .neutral, size: 24)
                Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Text(storageSize(bytes))
                .font(.title3.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(tone == .warning && bytes > 0 ? Color.orange : Color.primary)
        }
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
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let overview {
                        HStack(spacing: 10) {
                            StorageMetric(title: "应用状态总计", bytes: overview.totalBytes, systemImage: "internaldrive", tone: .incoming)
                            StorageMetric(title: "隔离 Git 历史", bytes: overview.objectBytes, systemImage: "archivebox", tone: .neutral)
                            StorageMetric(title: "恢复备份", bytes: overview.recoveryBytes, systemImage: "clock.arrow.circlepath", tone: .override)
                            StorageMetric(title: "可安全清理", bytes: overview.reclaimableBytes, systemImage: "sparkles", tone: .warning)
                        }
                        usage(overview)
                        retentionSettings
                        backups(overview.backups)
                        maintenance
                        if !receipts.isEmpty || !compactions.isEmpty { history }
                    } else if loading {
                        HStack(spacing: 8) { ProgressView().controlSize(.small); Text("正在统计本地空间…").foregroundStyle(.secondary) }
                            .frame(maxWidth: .infinity)
                            .padding(48)
                    }
                    if let status {
                        Card(tone: .subtle, padding: 11) {
                            Text(status)
                                .font(.callout)
                                .textSelection(.enabled)
                                .accessibilityIdentifier("storage-status")
                        }
                    }
                }
                .padding(20)
            }
            .accessibilityIdentifier("storage-management-scroll")
            Divider()
            HStack {
                if busy {
                    ProgressView().controlSize(.small)
                    Text(app.tasks.activeTitle ?? "").font(.caption).foregroundStyle(.secondary)
                    Button("取消") { app.tasks.cancel() }.controlSize(.small)
                } else {
                    ShieldNote("源仓库与映射记录永不清理")
                }
                Spacer()
                Button("刷新占用") { run("统计空间") { try await reload(resetPolicy: true) } }
                    .controlSize(.small)
                    .disabled(busy)
            }
            .padding(.horizontal, 20).padding(.vertical, 11)
            .background(.bar)
        }
        .task(id: app.rootPath) {
            do { try await reload(resetPolicy: true) } catch { status = Redactor.clean(error.localizedDescription) }
            loading = false
        }
    }

    private func usage(_ overview: StorageOverview) -> some View {
        Card {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(overview.repositories) { repository in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                ToneIconBadge(systemImage: "folder", tone: .incoming, size: 22)
                                Text(repository.name).font(.callout.weight(.semibold))
                                Spacer()
                                Text(storageSize(repository.totalBytes)).font(.callout.weight(.medium)).monospacedDigit()
                            }
                            HStack(spacing: 8) {
                                StatusCapsule(Pill("隔离历史 · \(storageSize(repository.sourceBytes))", .neutral))
                                StatusCapsule(Pill("恢复备份 · \(storageSize(repository.recoveryBytes))", .neutral))
                            }
                            ForEach(repository.targets) { target in
                                HStack(spacing: 8) {
                                    Text(target.name).font(.caption).foregroundStyle(.secondary)
                                    BranchChip(name: target.branch)
                                    Text("\(target.epochCount) 个版本").font(.caption).foregroundStyle(.tertiary)
                                    Spacer()
                                    Text(storageSize(target.bytes)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(10)
                        .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    HStack(spacing: 8) {
                        StatusCapsule(Pill("隔离合并副本 · \(storageSize(overview.stagingBytes))", .neutral))
                        StatusCapsule(Pill("日志 · \(storageSize(overview.logBytes))", .neutral))
                    }
                }
                .padding(.top, 8)
            } label: {
                HStack(spacing: 8) {
                    Text("各仓库与发布目标占用").font(.headline)
                    StatusCapsule(Pill("\(overview.repositories.count) 个仓库", .neutral))
                }
            }
        }
    }

    private var retentionSettings: some View {
        Card {
            HStack(spacing: 10) {
                ToneIconBadge(systemImage: "slider.horizontal.3", tone: .neutral, size: 26)
                Text("备份保留策略").font(.headline)
                Spacer()
                Button("保存保留策略") {
                    let keep = keepCount, auto = automatic
                    run("保存保留策略") {
                        try await engine.saveStoragePolicy(retainedApplicationBackups: keep, automaticCleanup: auto)
                        try await reload(resetPolicy: true)
                        status = auto ? "保留策略已保存 · 自动清理已开启" : "保留策略已保存 · 仅按确认计划清理"
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(busy || !policyChanged)
                .accessibilityIdentifier("save-storage-policy")
            }
            Stepper("每个仓库分支保留最近 \(keepCount) 份成功合入的备份", value: $keepCount, in: 1...100)
                .accessibilityIdentifier("retained-backup-count")
            Toggle("启用自动清理已完成副本及超过保留数量的成功合入备份", isOn: $automatic)
                .help("手动固定、失败、待核验和未完成合入的恢复信息始终保留")
                .accessibilityIdentifier("automatic-storage-cleanup")
        }
        .disabled(busy)
        .onChange(of: keepCount) { _, _ in cleanupPlan = nil; compactPlan = nil }
        .onChange(of: automatic) { _, _ in cleanupPlan = nil; compactPlan = nil }
    }

    private func backups(_ entries: [StorageRecoveryBackup]) -> some View {
        Card {
            HStack(spacing: 10) {
                ToneIconBadge(systemImage: "clock.arrow.circlepath", tone: .override, size: 26)
                Text("合入前恢复备份").font(.headline)
                StatusCapsule(Pill("\(entries.count) 份", .neutral))
                Spacer()
            }
            if entries.isEmpty {
                Text("尚无合入前备份").font(.callout).foregroundStyle(.secondary).padding(.vertical, 6)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(entries.enumerated()), id: \.element.id) { index, backup in
                            HStack(alignment: .center, spacing: 10) {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 7) {
                                        Text(backup.repositoryName).font(.callout.weight(.medium))
                                        BranchChip(name: backup.branch)
                                        StatusCapsule(Pill(backup.reason, backup.canCleanup ? .warning : .neutral))
                                    }
                                    Text(backup.created, format: .dateTime.year().month().day().hour().minute())
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(storageSize(backup.bytes))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Toggle("固定", isOn: Binding(get: { backup.pinned }, set: { value in
                                    let id = backup.id
                                    run("更新备份固定状态") {
                                        try await engine.setRecoveryPinned(id, pinned: value)
                                        cleanupPlan = nil
                                        try await reload()
                                    }
                                }))
                                .toggleStyle(.checkbox)
                                .disabled(busy || !backup.bundlePresent)
                                .accessibilityIdentifier("pin-backup-\(backup.id.uuidString)")
                            }
                            .padding(.horizontal, 10).padding(.vertical, 8)
                            if index < entries.count - 1 { Divider().padding(.horizontal, 10) }
                        }
                    }
                }
                .frame(maxHeight: 200)
                .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75))
                .accessibilityIdentifier("recovery-backup-list")
            }
        }
    }

    private var maintenance: some View {
        Card {
            HStack(spacing: 10) {
                ToneIconBadge(systemImage: "sparkles", tone: .warning, size: 26)
                Text("按计划清理与压缩").font(.headline)
                Spacer()
                if policyChanged {
                    StatusCapsule(Pill("请先保存保留策略", .warning))
                }
            }
            HStack(spacing: 8) {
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
            }
            .disabled(busy || policyChanged)

            if let plan = cleanupPlan { cleanup(plan) }
            if let plan = compactPlan {
                Card(tone: .subtle, padding: 11) {
                    HStack(spacing: 8) {
                        StatusCapsule(Pill("\(plan.stores.count) 个隔离对象库", .incoming))
                        StatusCapsule(Pill("\(plan.protectedCommits) 个精确提交已受保护", .success), icon: "checkmark.shield")
                        Spacer()
                        Button("确认压缩对象库") {
                            let sink = app.tasks.progressSink
                            run("压缩并核验隔离对象库") {
                                let result = try await engine.executeStorageCompaction(plan, progress: sink)
                                compactPlan = nil
                                try await reload()
                                let state = result.state == "succeeded" ? "完成" : "已停止"
                                status = result.freedBytes >= 0 ? "压缩\(state) · 净释放约 \(storageSize(result.freedBytes))\n\(result.detail)"
                                    : "压缩\(state) · 对象已保留，磁盘增加约 \(storageSize(-result.freedBytes))\n\(result.detail)"
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(busy || plan.stores.isEmpty)
                        .accessibilityIdentifier("execute-storage-compaction")
                    }
                }
            }
        }
    }

    @ViewBuilder private func cleanup(_ plan: StorageCleanupPlan) -> some View {
        if plan.items.isEmpty {
            StatusCapsule(Pill("当前没有可清理内容", .success), icon: "checkmark")
        } else {
            Card(tone: .warning, padding: 11) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(plan.items) { item in
                        Toggle(isOn: Binding(get: { selectedItems.contains(item.id) },
                                             set: { if $0 { selectedItems.insert(item.id) } else { selectedItems.remove(item.id) } })) {
                            HStack(spacing: 8) {
                                Text(item.label).font(.callout)
                                Text(item.created, format: .dateTime.month().day().hour().minute())
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(storageSize(item.bytes)).font(.caption.monospacedDigit())
                            }
                        }
                        .toggleStyle(.checkbox)
                        .disabled(busy)
                        .accessibilityIdentifier("cleanup-item-\(item.id)")
                    }
                }
                let bytes = plan.items.filter { selectedItems.contains($0.id) }.reduce(Int64(0)) { $0 + $1.bytes }
                HStack {
                    ShieldNote("仅释放选中的旧恢复文件")
                    Spacer()
                    Button("确认清理 · 约 \(storageSize(bytes))") {
                        let selected = selectedItems, sink = app.tasks.progressSink
                        run("释放已确认的恢复文件") {
                            let result = try await engine.executeStorageCleanup(plan, selectedIDs: selected, progress: sink)
                            cleanupPlan = nil
                            try await reload()
                            status = "\(result.state == "succeeded" ? "清理完成" : "清理已停止") · 已释放约 \(storageSize(result.freedBytes))\n\(result.detail)"
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(busy || selectedItems.isEmpty)
                    .accessibilityIdentifier("execute-storage-cleanup")
                }
            }
        }
    }

    private var history: some View {
        Card(tone: .subtle) {
            DisclosureGroup("最近空间管理结果") {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(receipts.prefix(3)) { result in
                        Text("\(result.created.formatted()) · 清理 \(result.completedItems.count)/\(result.items.count) 项 · \(storageSize(result.freedBytes)) · \(result.detail)")
                            .font(.caption.monospaced()).textSelection(.enabled)
                    }
                    ForEach(compactions.prefix(3)) { result in
                        Text("\(result.created.formatted()) · 压缩 \(result.completedStores.count) 个对象库 · \(result.detail)")
                            .font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
                .padding(.top, 6)
            }
            .font(.callout.weight(.medium))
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
