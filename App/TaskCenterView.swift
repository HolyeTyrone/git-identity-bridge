import SwiftUI
import GitBridgeCore
import GitBridgeWorkflow

/// 「任务与恢复」: every push, apply and remote edit, what needs checking, and the live event stream.
struct TaskCenterView: View {
    @Environment(AppState.self) private var app
    @State private var filter: Filter = .all
    @State private var projectID: UUID?
    @State private var selection: UUID?

    enum Filter: String, CaseIterable, Identifiable {
        case all = "全部", attention = "需要处理", running = "进行中"
        var id: String { rawValue }
    }

    /// Branch analyses run on every check; only the operations a person started are listed, plus anything needing a check.
    private static let listedKinds: Set<String> = ["push", "apply", "remote-edit"]

    private var rows: [BridgeTask] {
        var list = app.tasks.tasks.filter { Self.listedKinds.contains($0.kind) || Self.needsAttention($0) }
        switch filter {
        case .all: break
        case .attention: list = list.filter(Self.needsAttention)
        case .running: list = list.filter { $0.state == .running || $0.state == .verifying }
        }
        if let projectID { list = list.filter { app.library.memberships[$0.repositoryID] == projectID } }
        return list.sorted { $0.updated > $1.updated }
    }

    private var selected: BridgeTask? { selection.flatMap { id in app.tasks.tasks.first { $0.id == id } } }

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 18).padding(.vertical, 10)
                .background(.bar)
            Divider()
            HSplitView {
                table
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75))
                    .padding(14)
                    .frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
                Group {
                    if let selected {
                        ScrollView { TaskDetailView(task: selected).id(selected.id).padding(16) }
                    } else {
                        ContentUnavailableView("选择一个任务", systemImage: "list.bullet.rectangle")
                    }
                }
                .frame(minWidth: 320, idealWidth: 400, maxWidth: 520, maxHeight: .infinity)
            }
            Divider()
            events
                .padding(.horizontal, 18).padding(.vertical, 10)
                .background(.bar)
        }
        .navigationTitle("任务与恢复")
        .onAppear { if !app.tasks.needsAttention.isEmpty { filter = .attention } }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Picker("筛选", selection: $filter) {
                ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .accessibilityIdentifier("tasks-filter")
            Picker("项目", selection: $projectID) {
                Text("全部项目").tag(UUID?.none)
                ForEach(app.library.projects) { Text($0.name).tag(UUID?.some($0.id)) }
            }
            .fixedSize()
            .accessibilityIdentifier("tasks-project")
            Spacer()
            Button("刷新") { Task { await app.tasks.refresh() } }.accessibilityIdentifier("tasks-refresh")
        }
    }

    private var table: some View {
        Table(rows, selection: $selection) {
            TableColumn("") { task in
                Image(systemName: Self.icon(task.state)).foregroundStyle(Self.color(task.state))
            }
            .width(20)
            TableColumn("时间") { task in
                Text(task.updated.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
            }
            .width(min: 110, ideal: 140)
            TableColumn("项目 · 仓库") { task in Text(place(task)).lineLimit(1).accessibilityIdentifier("task-row-\(task.id.uuidString)") }
            TableColumn("操作") { task in Text(Self.kindLabel(task.kind)) }
                .width(min: 70, ideal: 100)
            TableColumn("状态") { task in StatusCapsule(Self.pill(task.state)) }
                .width(min: 90, ideal: 110)
        }
        .accessibilityIdentifier("tasks-table")
    }

    private var events: some View {
        let recent = Array(app.tasks.events.suffix(200).enumerated().reversed())
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("实时事件").font(.callout.weight(.semibold))
                if !recent.isEmpty {
                    StatusCapsule(Pill("\(recent.count)", .neutral))
                }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    if recent.isEmpty { Text("暂无事件").font(.caption).foregroundStyle(.secondary) }
                    ForEach(recent, id: \.offset) { _, event in
                        Text(event.fraction.map { "\(event.stage) · \(event.message) · \(Int($0 * 100))%" } ?? "\(event.stage) · \(event.message)")
                            .font(.caption.monospaced()).lineLimit(2).textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }
            .frame(height: 118)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75))
            .accessibilityIdentifier("task-events")
        }
    }

    private func place(_ task: BridgeTask) -> String {
        let repository = app.library.repositories.first { $0.id == task.repositoryID }?.name ?? "已移除的仓库"
        let project = app.library.memberships[task.repositoryID].flatMap { id in app.library.projects.first { $0.id == id }?.name } ?? "未分组"
        return "\(project) · \(repository)"
    }

    static func needsAttention(_ task: BridgeTask) -> Bool { task.state == .unknown || task.state == .needsRecovery }

    static func kindLabel(_ kind: String) -> String {
        switch kind {
        case "push": "交出"
        case "apply": "取回合入"
        case "remote-edit": "修改源远端"
        case "sync": "取回检查"
        default: kind
        }
    }

    static func pill(_ state: TaskState) -> Pill {
        switch state {
        case .succeeded: Pill(state.label, .success)
        case .failed: Pill(state.label, .danger)
        case .unknown, .needsRecovery: Pill(state.label, .warning)
        case .running, .verifying: Pill(state.label, .incoming)
        case .prepared, .cancelled: Pill(state.label, .neutral)
        }
    }

    static func icon(_ state: TaskState) -> String {
        switch state {
        case .succeeded: "checkmark.circle"
        case .failed: "xmark.octagon"
        case .unknown, .needsRecovery: "exclamationmark.triangle"
        case .running, .verifying: "arrow.triangle.2.circlepath"
        case .prepared: "clock"
        case .cancelled: "minus.circle"
        }
    }

    static func color(_ state: TaskState) -> Color {
        switch state {
        case .succeeded: .green
        case .failed: .red
        case .unknown, .needsRecovery: .orange
        case .running, .verifying: .blue
        case .prepared, .cancelled: .secondary
        }
    }
}

/// What one task needs: verify an unknown push, check an interrupted apply, reopen or discard an unexecuted plan, pin a backup.
struct TaskDetailView: View {
    @Environment(AppState.self) private var app
    let task: BridgeTask
    @State private var publish: PublishPlan?
    @State private var recovery: RecoveryRecord?
    @State private var recoveryText: String?
    @State private var pinned = false
    @State private var message: String?

    private var engine: BridgeEngine { app.engine }

    private var title: String {
        switch (task.kind, task.state) {
        case ("push", .unknown): "待核验交出"
        case ("apply", .needsRecovery): "需检查的合入"
        case ("push", .prepared): "未执行交出"
        case ("apply", .succeeded): "已完成合入"
        case ("push", .succeeded) where publish?.mode == .migration: "覆盖历史交出"
        default: TaskCenterView.kindLabel(task.kind)
        }
    }

    var body: some View {
        let tone: CardTone = switch task.state {
        case .failed: .danger
        case .unknown, .needsRecovery: .warning
        case .succeeded: .plain
        default: .plain
        }
        VStack(alignment: .leading, spacing: 12) {
            Card(tone: tone) {
                HStack(spacing: 10) {
                    ToneIconBadge(systemImage: TaskCenterView.icon(task.state), tone: TaskCenterView.pill(task.state).tone, size: 30)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Text(title).font(.headline)
                            StatusCapsule(TaskCenterView.pill(task.state))
                        }
                        Text("\(task.created.formatted(date: .abbreviated, time: .shortened)) 创建 · \(task.updated.formatted(date: .abbreviated, time: .shortened)) 更新")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                if !task.detail.isEmpty {
                    Text(task.detail)
                        .font(.callout)
                        .textSelection(.enabled)
                        .padding(9)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .accessibilityIdentifier("task-detail")
                }
            }
            Card {
                content
            }
            ErrorLine(text: message)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: task.state) { await load() }
    }

    @ViewBuilder private var content: some View {
        if let publish { target(publish) }
        switch (task.kind, task.state) {
        case ("push", .unknown):
            if let publish {
                facts([("计划推送提交", publish.rewrite.head), ("交出前远端", publish.expectedRemote ?? "分支不存在")])
            }
            HStack {
                Button("重新核验") { run("核验交出结果") { [engine, id = task.id, sink = app.tasks.progressSink] in _ = try await engine.verifyUnknownPush(taskID: id, progress: sink) } }
                    .buttonStyle(.borderedProminent).disabled(app.tasks.isBusy).accessibilityIdentifier("task-verify")
                logButton
            }
        case ("apply", .needsRecovery):
            if let recoveryText { Text(recoveryText).font(.caption.monospaced()).textSelection(.enabled) }
            HStack {
                Button("核验当前状态") { run("核验合入状态") { [engine, id = task.id] in _ = try await engine.verifyInterruptedApply(id) } }
                    .buttonStyle(.borderedProminent).disabled(app.tasks.isBusy).accessibilityIdentifier("task-verify")
                backupButton
                logButton
            }
        case ("push", .prepared):
            HStack {
                Button("重新打开") { reopen() }.disabled(app.tasks.isBusy).accessibilityIdentifier("task-reopen")
                Button("丢弃") { run("丢弃交出计划") { [engine, id = task.id] in try await engine.discardPreparedPublish(taskID: id) } }
                    .disabled(app.tasks.isBusy).accessibilityIdentifier("task-discard")
            }
        case ("apply", .succeeded):
            if let recovery {
                facts([("合入前 HEAD", recovery.sourceSnapshot.head ?? "无"), ("合入后", recovery.candidateHead),
                       ("备份", recovery.backupRemovedAt.map { "已于 \($0.formatted(date: .abbreviated, time: .shortened)) 释放" } ?? "保留中")])
                Toggle("永久保留这份恢复备份", isOn: Binding(get: { pinned }, set: { pin($0) }))
                    .help("勾选后不参与自动清理")
                    .disabled(app.tasks.isBusy || recovery.backupRemovedAt != nil)
                    .accessibilityIdentifier("task-pin")
                HStack { backupButton; logButton }
            }
        default:
            if let guidance = publish?.remoteRefreshGuidance, task.state == .succeeded {
                Text("在 \(publish?.target.name ?? "另一台电脑") 上已有的克隆需要刷新到新历史：").font(.callout)
                CommandBox(command: guidance.command, identifier: "task-copy-guidance")
                Text(guidance.explanation).font(.caption).foregroundStyle(.secondary)
            }
            logButton
        }
    }

    private func target(_ plan: PublishPlan) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            BranchChip(name: "\(Presentation.branch(plan.target.sourceRef)) → \(Presentation.branch(plan.target.targetRef))")
            Text(Redactor.clean(plan.target.url)).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    private func facts(_ rows: [(String, String)]) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 4) {
            ForEach(rows, id: \.0) { row in
                GridRow {
                    Text(row.0).foregroundStyle(.secondary)
                    Text(row.1).font(.callout.monospaced()).textSelection(.enabled)
                }
            }
        }
    }

    private var logButton: some View {
        Button("日志") {
            let log = engine.root.appendingPathComponent("logs/\(task.id.uuidString).jsonl")
            AppActions.reveal(FileManager.default.fileExists(atPath: log.path) ? log : engine.root.appendingPathComponent("logs"))
        }
    }

    private var backupButton: some View {
        Button("显示备份") {
            guard let recovery else { return }
            let bundle = engine.root.appendingPathComponent(recovery.bundle)
            AppActions.reveal(FileManager.default.fileExists(atPath: bundle.path) ? bundle : engine.root.appendingPathComponent("checkpoints"))
        }
        .disabled(recovery == nil)
    }

    /// Read-only: the saved plan and recovery record; the recovery explanation inspects the workspace without changing it.
    private func load() async {
        let store = engine.store
        if task.kind == "push" { publish = try? await store.plan(PublishPlan.self, id: task.id) }
        guard task.kind == "apply" else { return }
        recovery = try? await store.plan(RecoveryRecord.self, id: task.id)
        if task.state == .needsRecovery { recoveryText = try? await engine.inspectRecovery(task.id) }
        pinned = (try? await engine.storagePolicy().pinnedRecoveries.contains(task.id)) ?? false
    }

    private func run(_ title: String, _ operation: @escaping @MainActor () async throws -> Void) {
        message = nil
        Task {
            if !(await app.tasks.perform(title, operation)) { message = app.tasks.lastError; app.tasks.clearError() }
        }
    }

    private func pin(_ value: Bool) {
        message = nil
        let engine = engine, id = task.id
        Task {
            if await app.tasks.perform(value ? "固定恢复备份" : "取消固定恢复备份", { try await engine.setRecoveryPinned(id, pinned: value) }) {
                pinned = value
            } else {
                message = app.tasks.lastError; app.tasks.clearError()
            }
        }
    }

    /// Reopens the send sheet on the batch this unexecuted plan belongs to.
    private func reopen() {
        message = nil
        let id = task.id, repositoryID = task.repositoryID
        Task {
            do {
                let batches = try await engine.store.plans(PublishBatch.self, kind: "publish-batch")
                guard let batch = batches.first(where: { $0.plans.contains { $0.id == id } }),
                      let plan = batch.plans.first(where: { $0.id == id }) else { throw BridgeError.invalid("找不到这个推送计划所在的批次") }
                guard let peer = app.library.peers.first(where: { $0.bindings.contains { $0.groupID == plan.target.presentationID } }) else {
                    throw BridgeError.invalid("这个推送计划的目标还没有归类到电脑，请先在仓库详情中归类")
                }
                let flow = await SendFlow.resuming(batch, scope: app.library.scope(of: repositoryID), peerID: peer.id, library: app.library, tasks: app.tasks)
                app.sheet = .send(flow)
            } catch {
                message = Redactor.clean(error.localizedDescription)
            }
        }
    }
}
