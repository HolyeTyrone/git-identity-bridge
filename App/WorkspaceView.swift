import SwiftUI
import GitBridgeCore
import AppKit

struct WorkspaceView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        alertPresentation
    }

    private var batchScopeBadge: some View {
        Group {
            if !model.dirtyCheckedRepositories.isEmpty {
                StatusPill(
                    text: "批量受阻：\(model.dirtyCheckedRepositories.count) 个仓库待处理",
                    symbol: "exclamationmark.triangle.fill",
                    tone: .caution
                )
            } else if model.checkedIDs.isEmpty {
                StatusPill(text: "未勾选批量仓库", tone: .neutral)
            } else {
                StatusPill(
                    text: "批量范围：\(model.checkedIDs.count) 仓库 · \(model.enabledTargets.count) 分支",
                    showDot: true,
                    tone: .accent
                )
            }
        }
    }

    private var mainWorkspace: some View {
        NavigationSplitView {
            RepositorySidebar()
        } detail: {
            VStack(spacing: 0) {
                if !model.dirtyCheckedRepositories.isEmpty && model.checkedIDs.count > 1 {
                    DirtyWorkspaceBlockerBanner()
                        .padding(.horizontal, 20)
                        .padding(.top, 12)
                }
                header
                if let repository = model.focused {
                    HStack(spacing: 12) {
                        Picker("页面", selection: $model.tab) {
                            ForEach(WorkspaceTab.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 12)

                    Divider()

                    Group {
                        switch model.tab {
                        case .overview: OverviewView(repository: repository)
                        case .targets: TargetsView(repository: repository)
                        case .sync: SyncResultsView(repository: repository)
                        case .tasks: TaskHistoryView()
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    WelcomeView()
                }
                Divider()
                progressFooter
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .navigationTitle("Git Identity Bridge")
        .toolbar {
            ToolbarItem(placement: .navigation) {
                batchScopeBadge
            }
            ToolbarItemGroup {
                Button { model.checkSelected() } label: { Label("检查", systemImage: "checkmark.shield") }
                    .accessibilityIdentifier("check-batch")
                    .disabled(model.isBusy || !model.ready)
                Button { model.showBatchRules = true } label: { Label("批量规则", systemImage: "person.2.badge.gearshape") }
                    .disabled(model.enabledTargets.isEmpty || model.isBusy || !model.ready)
                Button { model.preparePush() } label: { Label("预览并推送", systemImage: "arrow.up.circle").labelStyle(.titleAndIcon) }
                    .help("预览已勾选工作区的启用分支，确认后执行 Push")
                    .accessibilityIdentifier("prepare-push")
                    .disabled(model.enabledTargets.isEmpty || model.isBusy || !model.ready)
                Button { model.showSettings = true } label: { Label("设置与恢复", systemImage: "gearshape") }
                    .disabled(model.isBusy)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !model.isBusy else { return false }
            model.addRepositories(urls)
            return true
        }
    }

    private var configurationPresentation: some View {
        mainWorkspace
            .sheet(item: $model.targetDraft) { target in
                TargetEditor(
                    target: target,
                    members: model.targetMembers(target),
                    availableBranches: model.inspections[target.repositoryID]?.branches ?? []
                )
                .environmentObject(model)
            }
            .sheet(item: $model.repositoryDraft) { RepositoryEditor(repository: $0).environmentObject(model) }
            .sheet(item: $model.projectDraft) { ProjectEditor(draft: $0).environmentObject(model) }
            .confirmationDialog(
                "移除「\(model.projectToRemove?.name ?? "")」项目分组？",
                isPresented: Binding(get: { model.projectToRemove != nil }, set: { if !$0 { model.projectToRemove = nil } }),
                titleVisibility: .visible
            ) {
                if let project = model.projectToRemove {
                    Button("移除分组，保留仓库") { model.removeProject(project) }.accessibilityIdentifier("remove-project")
                }
                Button("取消", role: .cancel) { model.projectToRemove = nil }
            } message: {
                Text("该项目中的仓库回到未分组；工作文件、发布目标、身份规则与同步记录均保留。")
            }
            .sheet(item: $model.remoteDraft) { RemoteEditor(draft: $0).environmentObject(model) }
    }

    private var planPresentation: some View {
        configurationPresentation
            .sheet(item: $model.publishBatch) { PublishReview(batch: $0).environmentObject(model) }
            .sheet(item: $model.applyPreview) { ApplyReview(plan: $0).environmentObject(model) }
            .sheet(item: $model.remotePlan) { RemoteReview(plan: $0).environmentObject(model) }
            .sheet(item: $model.trustPlan) { HostTrustReview(plan: $0).environmentObject(model) }
    }

    private var auxiliaryPresentation: some View {
        planPresentation
            .sheet(isPresented: $model.showBatchRules) { BatchRulesEditor().environmentObject(model) }
            .sheet(isPresented: $model.showSettings) { SettingsView().environmentObject(model) }
            .sheet(isPresented: Binding(get: { model.diffText != nil }, set: { if !$0 { model.diffText = nil } })) {
                DiffView(text: model.diffText ?? "").environmentObject(model)
            }
    }

    private var alertPresentation: some View {
        auxiliaryPresentation
            .alert("操作未完成", isPresented: Binding(get: { model.errorText != nil }, set: { if !$0 { model.errorText = nil } })) {
                Button("知道了", role: .cancel) { model.errorText = nil }
                if !model.dirtyCheckedRepositories.isEmpty && model.cleanCheckedRepositoriesCount > 0 {
                    Button("跳过待处理工作区") {
                        model.errorText = nil
                        model.skipDirtyRepositories()
                    }
                }
                Button("设置与恢复") { model.errorText = nil; model.showSettings = true }
            } message: {
                Text(model.errorText ?? "")
            }
            .alert("Git Identity Bridge", isPresented: Binding(get: { model.infoText != nil }, set: { if !$0 { model.infoText = nil } })) {
                Button("完成", role: .cancel) { model.infoText = nil }
            } message: {
                Text(model.infoText ?? "")
            }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    if let project = model.focusedProject {
                        Label(project.name, systemImage: "folder")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 10) {
                        Text(model.focused?.name ?? "Git Identity Bridge")
                            .font(.system(size: 21, weight: .bold))
                        if let inspection = model.focusedInspection {
                            StatusPill(
                                text: inspection.isExecutable ? "工作区干净" : "需先处理状态",
                                symbol: inspection.isExecutable ? "checkmark.circle.fill" : "exclamationmark.circle.fill",
                                tone: inspection.isExecutable ? .positive : .caution
                            )
                        }
                    }
                    Text(model.focused?.path ?? "每个目标独立身份 · 隔离发布 · 双向同步")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(1)
                }
                Spacer()
                if let repository = model.focused {
                    HStack(spacing: 8) {
                        Button("打开目录") {
                            NSWorkspace.shared.open(URL(fileURLWithPath: repository.path))
                        }
                        .controlSize(.small)
                        Button("本机身份…") {
                            model.repositoryDraft = repository
                        }
                        .controlSize(.small)
                        .disabled(model.isBusy)
                    }
                }
            }

            if let repository = model.focused {
                let repoGroups = model.targetGroups(repositoryID: repository.id)
                let repoEnabledCount = model.targets.filter { $0.repositoryID == repository.id && $0.enabled }.count
                let repoPendingApply = SyncPlan.latestPerTarget(model.syncPlans.filter { $0.target.repositoryID == repository.id })
                    .filter { plan in
                        plan.canApply && model.isSyncPlanCurrent(plan) &&
                        model.tasks.first(where: { $0.id == plan.id })?.state == .prepared
                    }
                    .count
                let repoUntrackedBranches = model.remoteDiscoveries.values
                    .filter { $0.repositoryID == repository.id }
                    .reduce(0) { $0 + $1.untrackedItems.count }
                let latestSync = model.targets
                    .filter { $0.repositoryID == repository.id }
                    .compactMap { model.checkpoints[$0.id]?.updated }
                    .max()

                SyncPipelineStrip(
                    repository: repository,
                    inspection: model.focusedInspection,
                    targetGroupsCount: repoGroups.count,
                    enabledBranchesCount: repoEnabledCount,
                    pendingApplyCount: repoPendingApply,
                    untrackedRemoteBranchCount: repoUntrackedBranches,
                    latestSyncDate: latestSync
                )
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private var progressFooter: some View {
        TaskProgressFooter(progress: model.progress)
    }
}

struct DirtyWorkspaceBlockerBanner: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        SurfaceCard(padding: 11, tone: .caution) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    let names = model.dirtyCheckedRepositories.map { $0.0.name }.joined(separator: "、")
                    Text("批量范围包含未提交改动或限制：\(names)")
                        .font(.system(size: 12, weight: .semibold))
                    Text("整批操作要求选中目录干净。应用绝不自动 stash 或 clean，可一键从本次批量勾选跳过受阻仓库。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if model.cleanCheckedRepositoriesCount > 0 {
                    Button("跳过待处理仓库 (保留 \(model.cleanCheckedRepositoriesCount) 仓)") {
                        model.skipDirtyRepositories()
                    }
                    .controlSize(.small)
                    .disabled(model.isBusy)
                }
            }
        }
    }
}

struct TaskProgressFooter: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var progress: TaskProgressState

    var body: some View {
        HStack(spacing: 12) {
            if model.isBusy {
                if let fraction = progress.latestEvent?.fraction {
                    ProgressView(value: fraction).frame(width: 140)
                } else {
                    ProgressView().controlSize(.small)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(progress.latestEvent?.stage ?? model.activeTitle)
                        .font(.caption.bold())
                        .accessibilityIdentifier("task-stage")
                    Text(progress.latestEvent?.message ?? "执行与读取真实 Git 状态")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .accessibilityIdentifier("task-message")
                }
                Spacer()
                if let started = model.activeStarted {
                    HStack(spacing: 4) {
                        Text("已用时")
                        Text(started, style: .timer).monospacedDigit()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("task-elapsed")
                }
                Button("任务记录") { model.tab = .tasks }
                    .font(.caption)
                    .accessibilityIdentifier("active-task-history")
                Button("取消") { model.cancel() }
                    .accessibilityIdentifier("cancel-task")
            } else {
                Label(model.ready ? "就绪 · 隔离对象库保护中" : "Git / 状态需要检查", systemImage: model.ready ? "checkmark.circle" : "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                let attentionCount = model.tasks.filter { $0.state == .unknown || $0.state == .needsRecovery }.count
                Text("\(attentionCount) 个任务待核验 / 恢复")
                    .font(.caption)
                    .foregroundStyle(attentionCount > 0 ? .orange : .secondary)
                Button("任务记录") { model.tab = .tasks }
                    .font(.caption)
            }
        }
        .padding(.horizontal, 20)
        .frame(height: 50)
        .background(Color(nsColor: .controlBackgroundColor))
    }
}

struct WelcomeView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 56, weight: .light))
                .foregroundStyle(.tint)
            Text("把不同身份连接到同一份代码")
                .font(.title2.bold())
            Text("添加本机 Git 工作区，为每个发布目标独立配置身份规则与 SSH Profile。\n改写、Push、远端新分支恢复与合并预演均在隔离副本完成，经确认后才应用。")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 500)
            HStack(spacing: 12) {
                Button("添加 Git 文件夹…") { model.pickRepositories() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(!model.ready || model.isBusy)
                Button("Git 检测、备份与恢复…") { model.showSettings = true }
                    .controlSize(.large)
            }
            Text("macOS 14+ · arm64 · Git / OpenSSH · SQLite")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct OverviewView: View {
    @EnvironmentObject var model: AppModel
    let repository: RepositoryRecord

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button("刷新") { model.inspectFocused() }.disabled(model.isBusy)
                Button("扫描完整历史") { model.inspectFocused(full: true) }.disabled(model.isBusy)
                Button("本机身份与分支…") { model.repositoryDraft = repository }.disabled(model.isBusy)
                Spacer()
                Button("在 Finder 打开") { NSWorkspace.shared.open(URL(fileURLWithPath: repository.path)) }
                Menu("管理") {
                    Button("重新定位（保留 map）…") { model.relocateFocused() }
                    Button("移除管理记录") { model.removeFocused() }
                }
                .fixedSize()
                .disabled(model.isBusy)
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 12)

            if let inspection = model.inspections[repository.id] {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack(alignment: .top, spacing: 14) {
                            SurfaceCard {
                                VStack(alignment: .leading, spacing: 8) {
                                    Label("有效 Author / Committer", systemImage: "person.text.rectangle")
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                    Text("Author：\(inspection.author?.display ?? "缺少配置")")
                                        .font(.system(size: 12.5, weight: .medium))
                                    Text("Committer：\(inspection.committer?.display ?? "缺少配置")")
                                        .font(.system(size: 12.5, weight: .medium))
                                    DisclosureGroup("查看配置来源") {
                                        VStack(alignment: .leading, spacing: 4) {
                                            ForEach(inspection.identitySources, id: \.self) {
                                                Text($0)
                                                    .font(.system(.caption, design: .monospaced))
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                        .padding(.top, 4)
                                    }
                                    .font(.caption)
                                }
                                .textSelection(.enabled)
                            }

                            SurfaceCard {
                                VStack(alignment: .leading, spacing: 8) {
                                    Label("工作区状态与能力边界", systemImage: "checkmark.shield")
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                    HStack(spacing: 12) {
                                        Text("分支：\(repository.sourceRef.replacingOccurrences(of: "refs/heads/", with: ""))")
                                        Text("已扫描提交：\(inspection.commitCount)")
                                            .monospacedDigit()
                                    }
                                    .font(.system(size: 12.5, weight: .medium))

                                    if inspection.issues.isEmpty && inspection.capabilities.isEmpty {
                                        Label("没有未提交文件、锁或能力限制", systemImage: "checkmark.circle.fill")
                                            .foregroundStyle(.green)
                                            .font(.caption)
                                    }
                                    ForEach(inspection.issues) { issue in
                                        Label("\(issue.reason)：\(issue.file ?? "")", systemImage: "exclamationmark.circle")
                                            .foregroundStyle(.orange)
                                            .font(.caption)
                                    }
                                    ForEach(inspection.capabilities, id: \.self) {
                                        Label($0, systemImage: "exclamationmark.triangle")
                                            .foregroundStyle(.orange)
                                            .font(.caption)
                                    }
                                    DisclosureGroup("Git 目录详情") {
                                        Text(repository.commonDirectory)
                                            .font(.system(.caption, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .padding(.top, 4)
                                    }
                                    .font(.caption)
                                }
                                .textSelection(.enabled)
                            }
                        }

                        HStack {
                            Text("源仓库现有 remote（独立保护，发布目标不会改动）")
                                .font(.system(size: 13.5, weight: .semibold))
                            Spacer()
                        }
                        if inspection.remotes.isEmpty {
                            SurfaceCard(padding: 12) {
                                Text("此源仓库没有配置 local remote；可在「发布目标与 SSH」独立添加任意远端目标。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        ForEach(inspection.remotes) { remote in
                            SurfaceCard(padding: 12) {
                                VStack(alignment: .leading, spacing: 7) {
                                    HStack {
                                        Label(remote.name, systemImage: "link")
                                            .font(.system(size: 13, weight: .semibold))
                                        Spacer()
                                        Button("独立修改源 remote…") { model.startRemoteEdit(remote) }
                                            .controlSize(.small)
                                            .disabled(model.isBusy)
                                    }
                                    URLList(label: "配置 fetch", values: remote.fetchConfigured)
                                    URLList(label: "配置 pushurl", values: remote.pushConfigured, empty: "未单独配置，Git 采用 fetch URL")
                                    URLList(label: "有效 fetch", values: remote.fetchEffective)
                                    URLList(label: "有效 push", values: remote.pushEffective)
                                }
                            }
                        }

                        HStack {
                            Text("历史 Author / Committer / Co-Author（未应用 .mailmap）")
                                .font(.system(size: 13.5, weight: .semibold))
                            Spacer()
                            Text("默认聚合最近 1000 个提交，可点击上方扫描完整历史")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Table(inspection.history) {
                            TableColumn("角色", value: \.role).width(95)
                            TableColumn("姓名") { Text($0.identity.name) }
                            TableColumn("邮箱") { Text($0.identity.email).font(.system(.body, design: .monospaced)) }
                            TableColumn("提交数") { Text("\($0.count)").monospacedDigit() }.width(75)
                        }
                        .frame(height: 260)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 20)
                }
            } else {
                CenteredPlaceholder(title: "等待扫描", symbol: "magnifyingglass", message: "点击刷新读取工作区、身份与历史信息。", identifier: "overview-empty")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct URLList: View {
    let label: String
    let values: [String]
    var empty = "无"
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 110, alignment: .leading)
            Text(values.isEmpty ? empty : values.joined(separator: "\n"))
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.caption)
    }
}

struct TargetsView: View {
    @EnvironmentObject var model: AppModel
    let repository: RepositoryRecord

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("程序发布目标")
                            .font(.system(size: 14.5, weight: .semibold))
                        Text("一个目标可同步多个分支；其他电脑新建并推送的分支可一键扫描拉回。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("读取公钥 / agent 候选") { model.loadCandidates() }
                    Button("添加发布目标…") { model.newTarget() }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("add-target")
                }
                .disabled(model.isBusy)

                PublishNextStep(repository: repository)

                ForEach(model.targetGroups(repositoryID: repository.id)) { group in
                    TargetGroupCard(group: group)
                }

                if !model.candidates.isEmpty {
                    SurfaceCard(padding: 12) {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("本机 SSH 候选公钥（存在候选不代表远端服务器已授权）", systemImage: "key")
                                .font(.system(size: 12.5, weight: .semibold))
                            ForEach(model.candidates) { candidate in
                                SubtlePanel(padding: 8) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(candidate.description)
                                            .font(.system(.caption, design: .monospaced))
                                        Text("\(candidate.source) · \(candidate.keyPath ?? "agent-only；选择对应公钥进行固定绑定") · 权限 \(candidate.permissions ?? "agent")")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        .textSelection(.enabled)
                    }
                }
            }
            .padding(20)
        }
    }
}

struct SyncResultsView: View {
    @EnvironmentObject var model: AppModel
    let repository: RepositoryRecord

    var body: some View {
        let plans = SyncPlan.latestPerTarget(model.syncPlans.filter { $0.target.repositoryID == repository.id })
        let availableTargets = model.targets.filter { $0.repositoryID == repository.id && model.checkpoints[$0.id] != nil }
        let baselineGroups = model.targetGroups(repositoryID: repository.id).filter { group in
            group.members.contains { model.checkpoints[$0.id] != nil }
        }
        let repoDiscoveries = baselineGroups.compactMap { model.remoteDiscoveries[$0.id] }
        let untrackedDiscovered = repoDiscoveries.filter { !$0.untrackedItems.isEmpty }

        return VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Text("拉回与隔离合并计划")
                        .font(.system(size: 14.5, weight: .semibold))
                    if !plans.isEmpty {
                        Text("最新预演 · \(plans.count) 个目标分支")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("sync-plan-count")
                    }
                    Spacer()

                    if !baselineGroups.isEmpty {
                        Menu {
                            ForEach(baselineGroups) { group in
                                Button("扫描 \(group.primary.name) 的远端新分支") {
                                    model.discoverRemoteBranches(for: group.primary)
                                }
                            }
                        } label: {
                            Label("扫描远端新分支", systemImage: "arrow.triangle.branch")
                        }
                        .disabled(model.isBusy)
                        .accessibilityIdentifier("sync-discover-remote-branches")
                    }

                    Menu("选择目标与分支拉回") {
                        ForEach(availableTargets) { target in
                            Button(target.displayName) { model.analyze(target) }
                        }
                    }
                    .disabled(model.isBusy || availableTargets.isEmpty)
                }
                Text("每个目标分支仅展示最新预演；其他电脑新建的远端分支可通过「扫描远端新分支」恢复并在本机受控创建。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            if plans.isEmpty && untrackedDiscovered.isEmpty {
                CenteredPlaceholder(
                    title: "尚未分析",
                    symbol: "arrow.down.circle",
                    message: availableTargets.isEmpty ? "先完成目标首次发布，再选择目标分支或扫描远端新分支拉回分析。" : "从上方选择已同步分支拉回，或扫描远端是否有其他电脑新建的分支。",
                    identifier: "sync-empty"
                )
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(untrackedDiscovered) { discovery in
                            if let group = baselineGroups.first(where: { $0.id == discovery.groupID }) {
                                SurfaceCard(padding: 14, tone: .accent) {
                                    VStack(alignment: .leading, spacing: 10) {
                                        Text("\(group.primary.name) · 待拉回的远端新分支")
                                            .font(.system(size: 13.5, weight: .semibold))
                                        RemoteDiscoverySummaryBox(donor: group.primary, discovery: discovery)
                                    }
                                }
                            }
                        }
                        ForEach(plans) { plan in
                            SyncPlanCard(plan: plan)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 20)
                }
                .accessibilityIdentifier("sync-plans-scroll")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct SyncPlanCard: View {
    @EnvironmentObject var model: AppModel
    let plan: SyncPlan
    var currentTarget: PublishTarget? { model.targets.first { $0.id == plan.target.id } }
    var isCurrent: Bool { model.isSyncPlanCurrent(plan) }
    var isApplied: Bool { plan.canApply && model.tasks.first { $0.id == plan.id }?.state == .succeeded }

    var body: some View {
        SurfaceCard(padding: 16) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 10) {
                    Text(plan.target.displayName)
                        .font(.system(size: 14.5, weight: .semibold))
                    if plan.outcome == .createBranch {
                        StatusPill(text: "远端新建分支", symbol: "arrow.triangle.branch", tone: .accent)
                    }
                    Spacer()
                    Text(isApplied ? "已应用" : (isCurrent ? plan.outcome.label : "旧预演 · 请重新分析"))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(isCurrent && plan.outcome != .conflicts || isApplied ? Color.green : Color.orange)
                        .accessibilityIdentifier("sync-outcome")
                }

                HStack {
                    (Text("分析时间：") + Text(plan.created, format: .dateTime.month().day().hour().minute().second()))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let target = currentTarget {
                        HStack(spacing: 8) {
                            Button("编辑导入身份…") { model.targetDraft = target }
                                .controlSize(.small)
                                .accessibilityIdentifier("edit-import-\(target.id.uuidString)")
                            Button("重新分析此分支") { model.analyze(target) }
                                .controlSize(.small)
                                .accessibilityIdentifier("reanalyze-\(target.id.uuidString)")
                        }
                        .disabled(model.isBusy)
                    }
                }

                if !isCurrent {
                    SurfaceCard(padding: 10, tone: isApplied ? .positive : .caution) {
                        VStack(alignment: .leading, spacing: 5) {
                            Label(
                                isApplied ? "此预演已经应用，后续新增提交使用当前导入规则。" : "此预演已过期，请按当前导入身份重新分析。",
                                systemImage: isApplied ? "checkmark.circle.fill" : "arrow.clockwise"
                            )
                            if let target = currentTarget, plan.importRules?.hasSameImportIdentity(as: target.rules) != true {
                                Text("当前导入 Author：\(target.rules.importAuthor.summary)")
                                Text("当前导入 Committer：\(target.rules.importCommitter.summary)")
                                Text("当前导入 Co-Author：\(target.rules.importCoAuthors.summary)")
                            }
                            if !isApplied {
                                Text("以下是保留的旧预演结果，不能直接应用。")
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(isApplied ? Color.green : Color.orange)
                    }
                    .accessibilityIdentifier("sync-plan-stale")
                }

                SyncVisualPreview(plan: plan)

                if plan.canApply {
                    FileChangesPanel(
                        title: plan.outcome == .createBranch ? "创建本机分支 \(plan.target.sourceBranch) 相对于分叉基线的文件变化" : "应用后本机将修改的文件",
                        changes: plan.applicationChanges
                    )
                }

                if !plan.conflicts.isEmpty {
                    SurfaceCard(padding: 12, tone: .caution) {
                        VStack(alignment: .leading, spacing: 7) {
                            Text("冲突保留在隔离副本中（源工作区保持原状态）")
                                .font(.system(size: 12.5, weight: .semibold))
                            ForEach(plan.conflicts, id: \.self) {
                                Label($0, systemImage: "exclamationmark.triangle")
                                    .foregroundStyle(.orange)
                                    .font(.caption)
                            }
                            Text("打开隔离目录解决冲突并执行 git add，随后点击「验证人工解决」。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                DisclosureGroup("技术详情 · 提交映射与同步基线") {
                    VStack(alignment: .leading, spacing: 8) {
                        URLList(label: "基准 anchor", values: ["L0 \(plan.checkpoint.canonicalAnchor)", "R0 \(plan.checkpoint.remoteHead)"])
                        URLList(label: "当前 / 恢复", values: ["local \(plan.sourceSnapshot.selectedOID ?? "（本机尚无此分支）")", "remote \(plan.remoteHead)", "restored \(plan.restoredHead)"])
                        Text("本机相对远端 anchor 待发布 \(plan.localCommitsFromAnchor) 个提交")
                            .font(.caption)
                        Text(plan.diffStat)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    .padding(.top, 8)
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                HStack {
                    Button("查看 diff") { model.viewDiff(plan) }
                    if plan.outcome == .conflicts || plan.outcome == .mergeReady {
                        Button("打开隔离副本") { model.openStaging(plan) }
                    }
                    if plan.outcome == .conflicts {
                        Button("验证人工解决") { model.resolve(plan) }.disabled(!isCurrent)
                    }
                    Spacer()
                    if plan.canApply {
                        Button(plan.outcome == .createBranch ? "查看创建分支计划…" : "查看应用计划…") { model.applyPreview = plan }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("review-apply")
                            .disabled(!isCurrent || model.tasks.first { $0.id == plan.id }?.state != .prepared)
                    }
                }
                .disabled(model.isBusy)
            }
        }
        .accessibilityIdentifier("sync-plan-\(plan.target.id.uuidString)")
    }
}

struct TaskHistoryView: View {
    @EnvironmentObject var model: AppModel
    @State private var selectedTask: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("持久任务 / 逐目标 checkpoint")
                    .font(.system(size: 14.5, weight: .semibold))
                Spacer()
                Button("刷新") { Task { await model.refresh() } }
                if let task = model.tasks.first(where: { $0.id == selectedTask }) {
                    if task.state == .unknown || task.state == .needsRecovery {
                        Button("核验 / 恢复说明") { model.verify(task) }.disabled(model.isBusy)
                    }
                    if task.kind == "push" && task.state == .prepared {
                        Button("打开待执行计划") { model.openTaskPlan(task) }.disabled(model.isBusy)
                    }
                    Button("查看日志") { model.openLog(task) }
                }
            }
            Table(model.tasks, selection: $selectedTask) {
                TableColumn("操作", value: \.kind).width(70)
                TableColumn("目标 / 分支") { task in
                    Text(model.targets.first { $0.id == task.targetID }?.displayName ?? model.repositories.first { $0.id == task.repositoryID }?.name ?? "仓库")
                }
                .width(195)
                TableColumn("状态") {
                    Text($0.state.label)
                        .foregroundStyle($0.state == .succeeded ? .green : ($0.state == .unknown || $0.state == .needsRecovery ? .orange : .primary))
                }
                .width(120)
                TableColumn("结果", value: \.detail)
            }
            .frame(minHeight: 180, idealHeight: 240, maxHeight: 280)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .accessibilityIdentifier("task-table")

            let resultTask = selectedTask.flatMap { id in model.tasks.first { $0.id == id } } ?? model.tasks.first { $0.kind == "push" }
            if let task = resultTask, task.state == .succeeded, let plan = model.publishPlans[task.id] {
                PublishResultCard(task: task, plan: plan)
            }
            Text("实时事件（当前 session；完整脱敏日志按任务保存）")
                .font(.caption)
                .foregroundStyle(.secondary)
            TaskEventsView(progress: model.progress)
        }
        .padding(20)
    }
}

struct TaskEventsView: View {
    @ObservedObject var progress: TaskProgressState

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(progress.events.enumerated()), id: \.offset) { index, event in
                        Text("[\(event.stage)] \(event.message)")
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(index)
                    }
                }
                .padding(12)
            }
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
            .onChange(of: progress.events.count) { _, count in
                if count > 0 { proxy.scrollTo(count - 1, anchor: .bottom) }
            }
        }
    }
}
