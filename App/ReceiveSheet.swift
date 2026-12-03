import SwiftUI
import GitBridgeCore
import GitBridgeWorkflow

struct ReceiveHost: View {
    let flow: ReceiveFlow
    var body: some View { ReceiveSheet(flow: flow) }
}

/// 「从 B 取回」: one card per branch; the checked, applicable ones are merged after one confirmation.
struct ReceiveSheet: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Bindable var flow: ReceiveFlow
    @State private var restoreTarget: RestoreTarget?

    struct RestoreTarget: Identifiable { var id: UUID }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("从 \(flow.peerName) 取回").font(.title3.weight(.semibold)).padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 10)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer.padding(16)
        }
        .frame(minWidth: 860, minHeight: 640)
        .interactiveDismissDisabled(flow.phase == .running || flow.phase == .checking)
        .sheet(item: $restoreTarget) { target in RestorePanel(flow: flow, repositoryID: target.id) }
    }

    private func name(_ id: UUID) -> String { app.library.repositories.first { $0.id == id }?.name ?? "" }
    private func openTasks() { dismiss(); app.selection = .tasks }

    @ViewBuilder private var content: some View {
        switch flow.phase {
        case .checking, .running:
            ProgressPanel(tasks: app.tasks)
        case .blocked:
            ScrollView {
                BlockedList(issues: flow.batch?.blocked ?? [], library: app.library,
                            onSkip: { id in Task { await flow.skip(id) } }, onRecheck: { Task { await flow.start() } })
                    .padding(20)
            }
        case .review:
            review
        case .done:
            results
        case .failed(let message):
            VStack(spacing: 12) {
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled)
                Button("重新检查") { Task { await flow.start() } }.accessibilityIdentifier("receive-recheck")
            }
            .padding(24)
        }
    }

    private var deletedTargets: [PublishTarget] {
        let ids = Set(flow.batch?.remoteDeletedTargetIDs ?? [])
        return app.library.targets.filter { ids.contains($0.id) }
    }

    /// Repositories in the order their first branch appears.
    private func repositoryOrder(_ items: [ReceiveItem]) -> [UUID] {
        var seen: Set<UUID> = [], order: [UUID] = []
        for item in items where seen.insert(item.repositoryID).inserted { order.append(item.repositoryID) }
        return order
    }

    @ViewBuilder private func summary(_ items: [ReceiveItem]) -> some View {
        let ready = items.filter(flow.isApplicable).count
        let failed = items.filter { $0.failure != nil }.count
        let waiting = items.count - ready - failed
        if !items.isEmpty {
            HStack(spacing: 16) {
                Label("\(ready) 个分支可以合入", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                if waiting > 0 { Label("\(waiting) 个要先处理冲突", systemImage: "exclamationmark.circle.fill").foregroundStyle(.orange) }
                if failed > 0 { Label("\(failed) 个暂时不能取回", systemImage: "xmark.circle.fill").foregroundStyle(.red) }
            }
            .font(.callout)
            .accessibilityIdentifier("receive-summary")
        }
    }

    private var review: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ErrorLine(text: app.tasks.lastError)
                let items = flow.batch?.items ?? []
                summary(items)
                if items.isEmpty && deletedTargets.isEmpty { Text("\(flow.peerName) 上没有新内容").foregroundStyle(.secondary) }
                ForEach(repositoryOrder(items), id: \.self) { repositoryID in
                    let group = items.filter { $0.repositoryID == repositoryID }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: "folder").foregroundStyle(.secondary)
                            Text(name(repositoryID)).font(.headline)
                            Text("\(group.count) 个分支").font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(group) { item in
                            ReceiveItemCard(flow: flow, item: item, name: name(item.repositoryID),
                                            onRestore: { restoreTarget = RestoreTarget(id: item.repositoryID) }, openTasks: openTasks)
                        }
                    }
                }
                ForEach(deletedTargets, id: \.id) { target in
                    HStack {
                        Text("\(name(target.repositoryID))：\(flow.peerName) 上已删除 \(Presentation.branch(target.targetRef))").foregroundStyle(.secondary)
                        Spacer()
                        Button("停止交接") { Task { await flow.stopHandoff(target.id) } }
                            .accessibilityIdentifier("receive-stop-\(name(target.repositoryID))-\(Presentation.branch(target.sourceRef))")
                    }
                    .padding(12)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                }
                let unchanged = (flow.batch?.unchangedRepositoryIDs ?? []).map(name).filter { !$0.isEmpty }
                if !unchanged.isEmpty { Text("\(unchanged.joined(separator: "、")) 无新内容").foregroundStyle(.secondary) }
            }
            .padding(20)
        }
    }

    private var results: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(flow.results) { result in
                    Card {
                        HStack {
                            Image(systemName: result.state == .applied ? "checkmark.circle" : "exclamationmark.triangle")
                                .foregroundStyle(result.state == .applied ? Color.green : Color.orange)
                            Text(name(result.repositoryID))
                            Text(Presentation.branch(result.localRef)).font(.body.monospaced())
                            Spacer()
                            Text(label(result)).foregroundStyle(.secondary)
                        }
                        if result.state != .applied { Text(result.detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                        if result.state == .failed || result.state == .needsRecovery { Button("去任务与恢复", action: openTasks) }
                    }
                }
            }
            .padding(20)
        }
    }

    private func label(_ result: ReceiveResult) -> String {
        switch result.state {
        case .applied:
            switch flow.plans[result.id]?.outcome {
            case .fastForward?: "快进"
            case .createBranch?: "新建分支"
            case .mergeReady?: "合并"
            default: "已合入"
            }
        case .failed: "失败"
        case .needsRecovery: "需要恢复"
        case .skipped: "已跳过"
        }
    }

    private var footer: some View {
        HStack {
            ShieldNote("合入前自动备份")
            Spacer()
            switch flow.phase {
            case .done:
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction).accessibilityIdentifier("receive-done")
            case .checking, .running:
                Button("取消") { app.tasks.cancel() }
            default:
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                if flow.phase == .review {
                    Button("合入本机 · \(flow.confirmCount) 个仓库") { Task { await flow.apply() } }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .disabled(flow.confirmCount == 0 || app.tasks.isBusy)
                        .accessibilityIdentifier("receive-confirm")
                }
            }
        }
    }
}

struct ReceiveItemCard: View {
    @Environment(AppState.self) private var app
    @Environment(\.openWindow) private var openWindow
    let flow: ReceiveFlow
    let item: ReceiveItem
    let name: String
    let onRestore: () -> Void
    let openTasks: () -> Void
    @State private var expanded = false
    @State private var renaming = false
    @State private var newName = ""

    private var plan: SyncPlan? { item.planID.flatMap { flow.plans[$0] } }
    private var branch: String { Presentation.branch(item.localRef) }

    var body: some View {
        Card {
            if let failure = item.failure {
                let explained = Presentation.receiveFailure(failure, peerName: flow.peerName)
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.title3)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(Presentation.branch(item.remoteRef)) 暂时不能取回").font(.headline)
                        Text(explained.cause)
                        Text(explained.advice).font(.callout).foregroundStyle(.secondary)
                        DisclosureGroup("技术细节") {
                            Text(failure).font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .font(.caption)
                    }
                    Spacer()
                    Button("任务与恢复", action: openTasks)
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("receive-failure-\(name)-\(Presentation.branch(item.remoteRef))")
            } else if let plan {
                header(plan)
                commits(plan)
                HStack(spacing: 6) {
                    let restore = restoreText(plan)
                    Text("作者还原：\(restore.short)").font(.callout).help(restore.full)
                    Button("修改", action: onRestore).buttonStyle(.link).accessibilityIdentifier("receive-restore-\(name)")
                }
                files(plan)
                if !item.isNewBranch && plan.sourceSnapshot.branch.map(Presentation.branch) != branch {
                    Text("\(branch) 未检出，只更新分支").font(.caption).foregroundStyle(.secondary)
                }
                if plan.outcome == .conflicts { conflicts(plan) }
            }
        }
        .overlay {
            if item.failure != nil { RoundedRectangle(cornerRadius: 8).strokeBorder(Color.orange.opacity(0.5)) }
        }
        .alert("改本机分支名", isPresented: $renaming) {
            TextField("分支名", text: $newName)
            Button("改名") { let value = newName; Task { await flow.rename(item, to: value) } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("\(flow.peerName) 上的 \(Presentation.branch(item.remoteRef)) 将在本机建为这个分支")
        }
    }

    private func header(_ plan: SyncPlan) -> some View {
        HStack(spacing: 8) {
            Toggle("", isOn: Binding(get: { flow.selection.contains(item.id) && flow.isApplicable(item) },
                                     set: { if $0 { flow.selection.insert(item.id) } else { flow.selection.remove(item.id) } }))
                .labelsHidden().toggleStyle(.checkbox)
                .disabled(!flow.isApplicable(item))
                .accessibilityIdentifier("receive-select-\(name)-\(branch)")
            Text(item.isNewBranch && Presentation.branch(item.remoteRef) != branch ? "\(Presentation.branch(item.remoteRef)) → \(branch)" : branch)
                .font(.body.monospaced().weight(.semibold))
            StatusCapsule(Presentation.outcome(plan.outcome))
            Spacer()
            if plan.remoteNewCommits > 0 { Text("\(plan.remoteNewCommits) 个新提交").font(.callout).foregroundStyle(.secondary) }
            if item.isNewBranch {
                Menu {
                    Button("改本机分支名…") { newName = branch; renaming = true }
                    Button("忽略这个分支") { Task { await flow.ignore(item) } }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).fixedSize()
                .accessibilityIdentifier("receive-more-\(name)-\(branch)")
            }
        }
    }

    @ViewBuilder private func commits(_ plan: SyncPlan) -> some View {
        let previews = plan.restore.commitPreviews ?? []
        if !previews.isEmpty {
            let total = max(plan.remoteNewCommits, previews.count)
            let shown = expanded ? previews : Array(previews.prefix(2))
            VStack(alignment: .leading, spacing: 2) {
                ForEach(shown, id: \.oid) { commit in
                    HStack {
                        Text(commit.title).lineLimit(1)
                        Spacer()
                        Text(Date(timeIntervalSince1970: TimeInterval(commit.timestamp)).formatted(date: .abbreviated, time: .shortened))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if total > shown.count {
                    if expanded { Text("其余 \(total - shown.count) 个未列出").font(.caption).foregroundStyle(.secondary) }
                    else { Button("还有 \(total - shown.count) 个") { expanded = true }.buttonStyle(.link) }
                }
            }
            .padding(.leading, 26)
        }
    }

    private func restoreText(_ plan: SyncPlan) -> (short: String, full: String) {
        let changes = (plan.restore.identityPreview ?? []).filter(\.changed)
        guard let change = changes.first(where: { $0.role == .author }) ?? changes.first, let from = change.from, let to = change.to else { return ("保留原样", "保留原样") }
        return ("\(from.name) → \(to.name)", "\(from.display) → \(to.display)")
    }

    @ViewBuilder private func files(_ plan: SyncPlan) -> some View {
        let changes = plan.remoteChanges ?? []
        if !changes.isEmpty || !plan.changedFiles.isEmpty {
            HStack(spacing: 6) {
                Text("文件：\(summary(changes, fallback: plan.changedFiles.count))").font(.callout).foregroundStyle(.secondary)
                Button("查看差异") { openWindow(value: plan.id) }.buttonStyle(.link).accessibilityIdentifier("receive-diff-\(name)-\(branch)")
            }
        }
    }

    private func summary(_ changes: [FileChangePreview], fallback: Int) -> String {
        guard !changes.isEmpty else { return "\(fallback) 个文件" }
        let parts: [(String, Int)] = [
            ("修改", changes.filter { $0.kind == .modified || $0.kind == .typeChanged }.count),
            ("新增", changes.filter { $0.kind == .added || $0.kind == .copied }.count),
            ("删除", changes.filter { $0.kind == .deleted }.count),
            ("重命名", changes.filter { $0.kind == .renamed }.count),
        ]
        return parts.filter { $0.1 > 0 }.map { "\($0.0) \($0.1)" }.joined(separator: " · ")
    }

    private func conflicts(_ plan: SyncPlan) -> some View {
        let path = app.engine.isolatedMergeDirectory(planID: plan.id).path
        return VStack(alignment: .leading, spacing: 6) {
            Text("冲突文件").font(.caption.weight(.semibold))
            ForEach(plan.conflicts, id: \.self) { Text($0).font(.caption.monospaced()) }
            Text("在隔离副本中解决并 git add，原仓库不受影响：").font(.caption).foregroundStyle(.secondary)
            Text(path).font(.caption.monospaced()).textSelection(.enabled).accessibilityIdentifier("receive-isolated-path-\(name)")
            HStack {
                Button("打开隔离副本") { AppActions.open(URL(fileURLWithPath: path)) }
                Button("我已解决") { Task { await flow.markResolved(item) } }.accessibilityIdentifier("receive-resolved-\(name)")
                Button("本次跳过") { flow.selection.remove(item.id) }
            }
        }
        .padding(10)
        .background(Color.red.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
    }
}

/// How this repository's received commits are restored; saving re-checks only this repository.
struct RestorePanel: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    let flow: ReceiveFlow
    let repositoryID: UUID
    @State private var restore: RestoreMode?
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("取回时还原为").font(.title3.weight(.semibold))
            Text(app.library.repositories.first { $0.id == repositoryID }?.name ?? "").foregroundStyle(.secondary)
            RestorePicker(selection: $restore, includeFollow: true, identifier: "receive-restore-mode")
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存并重新检查") {
                    let mode = restore
                    dismiss()
                    Task { await flow.changeRestore(repositoryID, to: mode) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!loaded)
                .accessibilityIdentifier("receive-restore-save")
            }
        }
        .padding(20)
        .frame(width: 520)
        .task {
            if let draft = try? await app.engine.handoffDraft(repositoryID: repositoryID, peerID: flow.peerID) { restore = draft.restore }
            loaded = true
        }
    }
}
