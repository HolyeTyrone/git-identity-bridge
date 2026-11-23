import SwiftUI
import GitBridgeCore
import AppKit

struct WorkspaceView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        alertPresentation
    }
    private var mainWorkspace: some View {
        NavigationSplitView {
            RepositorySidebar()
        } detail: {
            VStack(spacing: 0) {
                header
                if let repository = model.focused {
                    Picker("页面", selection: $model.tab) { ForEach(WorkspaceTab.allCases) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented).padding(.horizontal, 22).padding(.bottom, 16)
                    Divider()
                    Group {
                        switch model.tab {
                        case .overview: OverviewView(repository: repository)
                        case .targets: TargetsView(repository: repository)
                        case .sync: SyncResultsView(repository: repository)
                        case .tasks: TaskHistoryView()
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else { WelcomeView() }
                Divider(); progressFooter
            }.background(Color(nsColor: .windowBackgroundColor))
        }
        .navigationTitle("Git Identity Bridge")
        .toolbar {
            ToolbarItemGroup {
                Button { model.checkSelected() } label: { Label("检查", systemImage: "checkmark.shield") }.accessibilityIdentifier("check-batch").disabled(model.isBusy || !model.ready)
                Button { model.showBatchRules = true } label: { Label("批量规则", systemImage: "person.2.badge.gearshape") }.disabled(model.enabledTargets.isEmpty || model.isBusy || !model.ready)
                Button { model.preparePush() } label: { Label("预览并推送", systemImage: "arrow.up.circle").labelStyle(.titleAndIcon) }.help("预览已勾选工作区的启用分支，确认后执行 Push").accessibilityIdentifier("prepare-push").disabled(model.enabledTargets.isEmpty || model.isBusy || !model.ready)
                Button { model.showSettings = true } label: { Label("设置与恢复", systemImage: "gearshape") }.disabled(model.isBusy)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in guard !model.isBusy else { return false }; model.addRepositories(urls); return true }
    }
    private var configurationPresentation: some View {
        mainWorkspace
        .sheet(item: $model.targetDraft) { target in TargetEditor(target: target, members: model.targetMembers(target), availableBranches: model.inspections[target.repositoryID]?.branches ?? []).environmentObject(model) }
        .sheet(item: $model.repositoryDraft) { RepositoryEditor(repository: $0).environmentObject(model) }
        .sheet(item: $model.projectDraft) { ProjectEditor(draft: $0).environmentObject(model) }
        .confirmationDialog("移除「\(model.projectToRemove?.name ?? "")」项目分组？", isPresented: Binding(get: { model.projectToRemove != nil }, set: { if !$0 { model.projectToRemove = nil } }), titleVisibility: .visible) {
            if let project = model.projectToRemove {
                Button("移除分组，保留仓库") { model.removeProject(project) }.accessibilityIdentifier("remove-project")
            }
            Button("取消", role: .cancel) { model.projectToRemove = nil }
        } message: { Text("该项目中的仓库回到未分组；工作文件、发布目标、身份规则与同步记录均保留。") }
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
        .sheet(isPresented: Binding(get: { model.diffText != nil }, set: { if !$0 { model.diffText = nil } })) { DiffView(text: model.diffText ?? "").environmentObject(model) }
    }
    private var alertPresentation: some View {
        auxiliaryPresentation
        .alert("操作未完成", isPresented: Binding(get: { model.errorText != nil }, set: { if !$0 { model.errorText = nil } })) {
            Button("知道了", role: .cancel) { model.errorText = nil }
            Button("设置与恢复") { model.errorText = nil; model.showSettings = true }
        } message: { Text(model.errorText ?? "") }
        .alert("Git Identity Bridge", isPresented: Binding(get: { model.infoText != nil }, set: { if !$0 { model.infoText = nil } })) {
            Button("完成", role: .cancel) { model.infoText = nil }
        } message: { Text(model.infoText ?? "") }
    }
    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 5) {
                if let project = model.focusedProject { Label(project.name, systemImage: "folder").font(.caption).foregroundStyle(.secondary) }
                Text(model.focused?.name ?? "Git Identity Bridge").font(.system(size: 25, weight: .semibold))
                Text(model.focused?.path ?? "每个目标独立身份 · 隔离发布 · 双向同步").font(.caption).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(2)
            }
            Spacer()
            if let inspection = model.focusedInspection {
                VStack(alignment: .trailing, spacing: 6) {
                    Label(inspection.isExecutable ? "可执行" : "需处理", systemImage: inspection.isExecutable ? "checkmark.circle.fill" : "exclamationmark.circle.fill").foregroundStyle(inspection.isExecutable ? .green : .orange)
                    Text(model.focused?.sourceRef.replacingOccurrences(of: "refs/heads/", with: "") ?? "").font(.caption).foregroundStyle(.secondary)
                }
            }
        }.padding(22)
    }
    private var progressFooter: some View {
        TaskProgressFooter(progress: model.progress)
    }
}

struct TaskProgressFooter: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var progress: TaskProgressState

    var body: some View {
        HStack(spacing: 12) {
            if model.isBusy {
                if let fraction = progress.latestEvent?.fraction { ProgressView(value: fraction).frame(width: 140) }
                else { ProgressView().controlSize(.small) }
                VStack(alignment: .leading, spacing: 3) {
                    Text(progress.latestEvent?.stage ?? model.activeTitle).font(.caption.bold()).accessibilityIdentifier("task-stage")
                    Text(progress.latestEvent?.message ?? "执行与读取真实 Git 状态").font(.caption2).foregroundStyle(.secondary).lineLimit(1).accessibilityIdentifier("task-message")
                }
                Spacer()
                if let started = model.activeStarted {
                    HStack(spacing: 4) { Text("已用时"); Text(started, style: .timer).monospacedDigit() }
                        .font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("task-elapsed")
                }
                Button("任务记录") { model.tab = .tasks }.font(.caption).accessibilityIdentifier("active-task-history")
                Button("取消") { model.cancel() }.accessibilityIdentifier("cancel-task")
            } else {
                Label(model.ready ? "就绪" : "Git / 状态需要检查", systemImage: model.ready ? "checkmark.circle" : "exclamationmark.circle").font(.caption).foregroundStyle(.secondary)
                Spacer(); Text("\(model.tasks.filter { $0.state == .unknown || $0.state == .needsRecovery }.count) 个任务待核验 / 恢复").font(.caption).foregroundStyle(.secondary)
                Button("任务记录") { model.tab = .tasks }.font(.caption)
            }
        }.padding(.horizontal, 20).frame(height: 58).background(Color(nsColor: .controlBackgroundColor))
    }
}

struct WelcomeView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(spacing: 22) {
            Image(systemName: "arrow.triangle.branch").font(.system(size: 62)).foregroundStyle(.tint)
            Text("把不同身份连接到同一份代码").font(.title2.bold())
            Text("添加本机 Git 工作区，为发布目标分别配置身份与 SSH profile。\n改写、Push 与拉回预演在隔离副本中完成，结果经确认后应用。").multilineTextAlignment(.center).foregroundStyle(.secondary)
            Button("添加 Git 文件夹…") { model.pickRepositories() }.buttonStyle(.borderedProminent).controlSize(.large).disabled(!model.ready || model.isBusy)
            Button("Git 检测、备份与恢复") { model.showSettings = true }
            Text("macOS 14+ · arm64 · Git / OpenSSH · SQLite").font(.caption).foregroundStyle(.tertiary)
        }.padding(40).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct OverviewView: View {
    @EnvironmentObject var model: AppModel
    let repository: RepositoryRecord
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("刷新") { model.inspectFocused() }.disabled(model.isBusy)
                Button("扫描完整历史") { model.inspectFocused(full: true) }.disabled(model.isBusy)
                Button("本机身份与分支…") { model.repositoryDraft = repository }.disabled(model.isBusy)
                Spacer(); Button("在 Finder 打开") { NSWorkspace.shared.open(URL(fileURLWithPath: repository.path)) }
                Menu("管理") { Button("重新定位（保留 map）…") { model.relocateFocused() }; Button("移除管理记录") { model.removeFocused() } }.fixedSize().disabled(model.isBusy)
                Spacer()
            }.padding(.horizontal, 22).padding(.top, 18).padding(.bottom, 14)
            if let inspection = model.inspections[repository.id] {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        HStack(alignment: .top, spacing: 16) {
                            GroupBox("有效 Author / Committer") {
                                VStack(alignment: .leading, spacing: 9) {
                                    Text("Author：\(inspection.author?.display ?? "缺少配置")")
                                    Text("Committer：\(inspection.committer?.display ?? "缺少配置")")
                                    DisclosureGroup("查看配置来源") {
                                        ForEach(inspection.identitySources, id: \.self) { Text($0).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary) }
                                    }.font(.caption)
                                }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(6)
                            }
                            GroupBox("工作区与能力") {
                                VStack(alignment: .leading, spacing: 9) {
                                    Text("分支：\(repository.sourceRef.replacingOccurrences(of: "refs/heads/", with: ""))")
                                    Text("提交数：\(inspection.commitCount)")
                                    if inspection.issues.isEmpty { Label("没有未提交文件或进行中的 Git 操作", systemImage: "checkmark.circle").foregroundStyle(.green).font(.caption) }
                                    ForEach(inspection.issues) { issue in Text("\(issue.reason)：\(issue.file ?? "")").foregroundStyle(.orange).font(.caption) }
                                    ForEach(inspection.capabilities, id: \.self) { Text($0).foregroundStyle(.orange).font(.caption) }
                                    DisclosureGroup("Git 目录详情") { Text(repository.commonDirectory).font(.caption).foregroundStyle(.secondary) }.font(.caption)
                                }.frame(maxWidth: .infinity, alignment: .leading).padding(6).textSelection(.enabled)
                            }
                        }
                        Text("源仓库现有 remote").font(.headline)
                        if inspection.remotes.isEmpty { Text("此源仓库没有 remote；发布目标可独立添加。").foregroundStyle(.secondary) }
                        ForEach(inspection.remotes) { remote in
                            GroupBox {
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack { Text(remote.name).font(.headline); Spacer(); Button("独立修改源 remote…") { model.startRemoteEdit(remote) }.disabled(model.isBusy) }
                                    URLList(label: "配置 fetch", values: remote.fetchConfigured)
                                    URLList(label: "配置 pushurl", values: remote.pushConfigured, empty: "未单独配置，Git 采用 fetch URL")
                                    URLList(label: "有效 fetch", values: remote.fetchEffective)
                                    URLList(label: "有效 push", values: remote.pushEffective)
                                }.frame(maxWidth: .infinity, alignment: .leading).padding(5)
                            }
                        }
                        HStack { Text("历史 Author / Committer / Co-Author（未应用 .mailmap）").font(.headline); Spacer(); Text("初次聚合最近 1000 个提交，可扫描完整历史").font(.caption).foregroundStyle(.secondary) }
                        Table(inspection.history) {
                            TableColumn("角色", value: \.role).width(90)
                            TableColumn("姓名") { Text($0.identity.name) }
                            TableColumn("邮箱") { Text($0.identity.email) }
                            TableColumn("提交数") { Text("\($0.count)").monospacedDigit() }.width(70)
                        }.frame(height: 280)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 22).padding(.bottom, 22)
                }
            } else {
                CenteredPlaceholder(title: "等待扫描", symbol: "magnifyingglass", message: "点击刷新读取工作区、身份与历史信息。", identifier: "overview-empty")
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct URLList: View {
    let label: String
    let values: [String]
    var empty = "无"
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(label).foregroundStyle(.secondary).frame(width: 110, alignment: .leading)
            Text(values.isEmpty ? empty : values.joined(separator: "\n")).font(.system(.caption, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }.font(.caption)
    }
}

struct TargetsView: View {
    @EnvironmentObject var model: AppModel
    let repository: RepositoryRecord
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack { Text("程序发布目标").font(.headline); Spacer(); Button("读取公钥 / agent 候选") { model.loadCandidates() }; Button("添加发布目标…") { model.newTarget() }.buttonStyle(.borderedProminent).accessibilityIdentifier("add-target") }.disabled(model.isBusy)
                PublishNextStep(repository: repository)
                Text("一个目标可勾选多个本机分支；每个分支单独保存 epoch、map 和 checkpoint。").font(.caption).foregroundStyle(.secondary)
                ForEach(model.targetGroups(repositoryID: repository.id)) { group in TargetGroupCard(group: group) }
                if !model.candidates.isEmpty {
                    GroupBox("配置候选（公钥存在或 agent 加载不等于远端接受）") {
                        VStack(alignment: .leading, spacing: 9) {
                            ForEach(model.candidates) { candidate in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(candidate.description).font(.system(.caption, design: .monospaced))
                                    Text("\(candidate.source) · \(candidate.keyPath ?? "agent-only；选择对应公钥进行固定绑定") · 权限 \(candidate.permissions ?? "agent")").font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                        }.padding(6).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                    }
                }
            }.padding(22)
        }
    }
}

struct SyncResultsView: View {
    @EnvironmentObject var model: AppModel
    let repository: RepositoryRecord
    var body: some View {
        let plans = SyncPlan.latestPerTarget(model.syncPlans.filter { $0.target.repositoryID == repository.id })
        let availableTargets = model.targets.filter { $0.repositoryID == repository.id && model.checkpoints[$0.id] != nil }
        return VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text("拉回与隔离合并计划").font(.headline)
                    Spacer()
                    Menu("选择目标与分支拉回") { ForEach(availableTargets) { target in Button(target.displayName) { model.analyze(target) } } }
                        .disabled(model.isBusy || availableTargets.isEmpty)
                }
                if !plans.isEmpty { Text("最新预演 · \(plans.count) 个目标分支").font(.caption).accessibilityIdentifier("sync-plan-count") }
                Text("每个目标分支仅展示最新预演；修改导入身份后重新分析，历史记录保留在任务与恢复。").font(.caption).foregroundStyle(.secondary)
            }.padding(22)
            if plans.isEmpty {
                CenteredPlaceholder(title: "尚未分析", symbol: "arrow.down.circle", message: availableTargets.isEmpty ? "先完成目标首次发布，再选择目标拉回分析。" : "从上方选择发布目标，检查远端新增内容并预演接入本机历史。", identifier: "sync-empty")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        ForEach(plans) { plan in SyncPlanCard(plan: plan) }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 22).padding(.bottom, 22)
                }.accessibilityIdentifier("sync-plans-scroll")
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct SyncPlanCard: View {
    @EnvironmentObject var model: AppModel
    let plan: SyncPlan
    var currentTarget: PublishTarget? { model.targets.first { $0.id == plan.target.id } }
    var isCurrent: Bool { model.isSyncPlanCurrent(plan) }
    var isApplied: Bool { plan.canApply && model.tasks.first { $0.id == plan.id }?.state == .succeeded }
    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text(plan.target.displayName).font(.headline)
                    Spacer()
                    Text(isApplied ? "已应用" : (isCurrent ? plan.outcome.label : "旧预演 · 请重新分析"))
                        .foregroundStyle(isCurrent && plan.outcome != .conflicts || isApplied ? Color.green : Color.orange)
                        .accessibilityIdentifier("sync-outcome")
                }
                (Text("分析时间：") + Text(plan.created, format: .dateTime.month().day().hour().minute().second())).font(.caption).foregroundStyle(.secondary)
                if let target = currentTarget {
                    HStack {
                        Button("编辑导入身份…") { model.targetDraft = target }.accessibilityIdentifier("edit-import-\(target.id.uuidString)")
                        Button("重新分析此分支") { model.analyze(target) }.accessibilityIdentifier("reanalyze-\(target.id.uuidString)")
                        Spacer()
                    }.disabled(model.isBusy)
                }
                if !isCurrent {
                    VStack(alignment: .leading, spacing: 7) {
                        Label(isApplied ? "此预演已经应用，后续新增提交使用当前导入规则。" : "此预演已过期，请按当前导入身份重新分析。", systemImage: isApplied ? "checkmark.circle" : "arrow.clockwise")
                        if let target = currentTarget, plan.importRules?.hasSameImportIdentity(as: target.rules) != true {
                            Text("当前导入 Author：\(target.rules.importAuthor.summary)")
                            Text("当前导入 Committer：\(target.rules.importCommitter.summary)")
                            Text("当前导入 Co-Author：\(target.rules.importCoAuthors.summary)")
                        }
                        if !isApplied { Text("以下是保留的旧预演结果，不能直接应用。") }
                    }.font(.caption).foregroundStyle(.orange).accessibilityIdentifier("sync-plan-stale")
                }
                SyncVisualPreview(plan: plan)
                if plan.canApply { FileChangesPanel(title: "应用后本机将修改的文件", changes: plan.applicationChanges) }
                if !plan.conflicts.isEmpty {
                    GroupBox("冲突保留在隔离副本中") {
                        VStack(alignment: .leading, spacing: 7) {
                            ForEach(plan.conflicts, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                            Text("打开隔离目录解决并 git add，再验证结果。源工作区保持原状态。").font(.caption).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                    }
                }
                DisclosureGroup("技术详情 · 提交映射与同步基线") {
                    VStack(alignment: .leading, spacing: 8) {
                        URLList(label: "上次 anchor", values: ["L0 \(plan.checkpoint.canonicalAnchor)", "R0 \(plan.checkpoint.remoteHead)"])
                        URLList(label: "当前 / 恢复", values: ["local \(plan.sourceSnapshot.selectedOID ?? "")", "remote \(plan.remoteHead)", "restored \(plan.restoredHead)"])
                        Text("本机相对远端 anchor 待发布 \(plan.localCommitsFromAnchor) 个提交").font(.caption)
                        Text(plan.diffStat).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    }.padding(.top, 8)
                }.font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("查看 diff") { model.viewDiff(plan) }
                    if plan.outcome == .conflicts || plan.outcome == .mergeReady { Button("打开隔离副本") { model.openStaging(plan) } }
                    if plan.outcome == .conflicts { Button("验证人工解决") { model.resolve(plan) }.disabled(!isCurrent) }
                    Spacer()
                    if plan.canApply {
                        Button("查看应用计划…") { model.applyPreview = plan }.buttonStyle(.borderedProminent).accessibilityIdentifier("review-apply")
                            .disabled(!isCurrent || model.tasks.first { $0.id == plan.id }?.state != .prepared)
                    }
                }.disabled(model.isBusy)
            }.padding(10)
        }.accessibilityIdentifier("sync-plan-\(plan.target.id.uuidString)")
    }
}

struct TaskHistoryView: View {
    @EnvironmentObject var model: AppModel
    @State private var selectedTask: UUID?
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("持久任务 / 逐目标 checkpoint").font(.headline)
                Spacer(); Button("刷新") { Task { await model.refresh() } }
                if let task = model.tasks.first(where: { $0.id == selectedTask }) {
                    if task.state == .unknown || task.state == .needsRecovery { Button("核验 / 恢复说明") { model.verify(task) }.disabled(model.isBusy) }
                    if task.kind == "push" && task.state == .prepared { Button("打开待执行计划") { model.openTaskPlan(task) }.disabled(model.isBusy) }
                    Button("查看日志") { model.openLog(task) }
                }
            }
            Table(model.tasks, selection: $selectedTask) {
                TableColumn("操作", value: \.kind).width(70)
                TableColumn("目标 / 分支") { task in Text(model.targets.first { $0.id == task.targetID }?.displayName ?? model.repositories.first { $0.id == task.repositoryID }?.name ?? "仓库") }.width(190)
                TableColumn("状态") { Text($0.state.label).foregroundStyle($0.state == .succeeded ? .green : ($0.state == .unknown || $0.state == .needsRecovery ? .orange : .primary)) }.width(120)
                TableColumn("结果", value: \.detail)
            }.frame(minHeight: 180, idealHeight: 240, maxHeight: 280).accessibilityIdentifier("task-table")
            let resultTask = selectedTask.flatMap { id in model.tasks.first { $0.id == id } } ?? model.tasks.first { $0.kind == "push" }
            if let task = resultTask, task.state == .succeeded, let plan = model.publishPlans[task.id] {
                PublishResultCard(task: task, plan: plan)
            }
            Text("实时事件（当前 session；完整脱敏日志按任务保存）").font(.caption).foregroundStyle(.secondary)
            TaskEventsView(progress: model.progress)
        }.padding(22)
    }
}

struct TaskEventsView: View {
    @ObservedObject var progress: TaskProgressState

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(progress.events.enumerated()), id: \.offset) { index, event in
                        Text("[\(event.stage)] \(event.message)").font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).id(index)
                    }
                }.padding(12)
            }.background(Color(nsColor: .textBackgroundColor)).clipShape(RoundedRectangle(cornerRadius: 8))
                .onChange(of: progress.events.count) { _, count in if count > 0 { proxy.scrollTo(count - 1, anchor: .bottom) } }
        }
    }
}
