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

    private var scopeTitle: String {
        switch flow.scope {
        case .project(let id): app.library.projects.first { $0.id == id }?.name ?? "项目"
        case .repository(let id): app.library.repositories.first { $0.id == id }?.name ?? "仓库"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "从 \(flow.peerName) 取回", systemImage: "arrow.down", tone: .incoming, scopePill: scopeTitle) {
                if flow.phase == .review {
                    Button { Task { await flow.start() } } label: {
                        Label("重新检查", systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .disabled(app.tasks.isBusy)
                    .accessibilityIdentifier("receive-review-recheck")
                }
            }
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
                .padding(.horizontal, 20).padding(.vertical, 12)
                .background(.bar)
        }
        .frame(minWidth: 860, minHeight: 650)
        .interactiveDismissDisabled(flow.phase == .running || flow.phase == .checking)
        .sheet(item: $restoreTarget) { target in RestorePanel(flow: flow, repositoryID: target.id) }
    }

    private func name(_ id: UUID) -> String { app.library.repositories.first { $0.id == id }?.name ?? "" }
    private func openTasks() { dismiss(); app.selection = .tasks }

    @ViewBuilder private var content: some View {
        switch flow.phase {
        case .checking:
            ProgressPanel(tasks: app.tasks, steps: ["预检工作区", "隔离预演", "合入本机"], activeStep: 1)
        case .running:
            ProgressPanel(tasks: app.tasks, steps: ["预检工作区", "隔离预演", "合入本机"], activeStep: 2)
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
            VStack(spacing: 14) {
                ToneIconBadge(systemImage: "exclamationmark.triangle", tone: .danger, size: 40)
                Text(message).foregroundStyle(.red).textSelection(.enabled)
                Button("重新检查") { Task { await flow.start() } }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("receive-recheck")
            }
            .padding(28)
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
            HStack(spacing: 8) {
                StatusCapsule(Pill("\(ready) 个分支可以合入", .success), icon: "checkmark")
                if waiting > 0 { StatusCapsule(Pill("\(waiting) 个有冲突", .danger), icon: "exclamationmark.triangle") }
                if failed > 0 { StatusCapsule(Pill("\(failed) 个暂时不能取回", .warning), icon: "xmark") }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("receive-summary")
        }
    }

    private var review: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ErrorLine(text: app.tasks.lastError)
                let items = flow.batch?.items ?? []
                summary(items)
                if items.isEmpty && deletedTargets.isEmpty {
                    ContentUnavailableView("\(flow.peerName) 上没有新内容", systemImage: "checkmark.circle")
                        .frame(maxWidth: .infinity, minHeight: 240)
                }
                ForEach(repositoryOrder(items), id: \.self) { repositoryID in
                    let group = items.filter { $0.repositoryID == repositoryID }
                    let hasIssue = group.contains { $0.failure != nil || flow.plans[$0.planID ?? UUID()]?.outcome == .conflicts }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 7) {
                            ToneIconBadge(systemImage: "folder", tone: hasIssue ? .warning : .incoming, size: 22)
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
                    Card(tone: .subtle, padding: 11) {
                        HStack {
                            Text("\(name(target.repositoryID)) · \(flow.peerName) 上已删除 \(Presentation.branch(target.targetRef))")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("停止交接") { Task { await flow.stopHandoff(target.id) } }
                                .controlSize(.small)
                                .accessibilityIdentifier("receive-stop-\(name(target.repositoryID))-\(Presentation.branch(target.sourceRef))")
                        }
                    }
                }
                let unchanged = (flow.batch?.unchangedRepositoryIDs ?? []).map(name).filter { !$0.isEmpty }
                if !unchanged.isEmpty {
                    Label("\(unchanged.joined(separator: "、")) 无新内容", systemImage: "checkmark")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(20)
        }
    }

    private var results: some View {
        let applied = flow.results.filter { $0.state == .applied }
        let appliedRepos = Set(applied.map(\.repositoryID)).count
        let allOK = !flow.results.isEmpty && applied.count == flow.results.count
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Card(tone: allOK ? .success : .warning) {
                    HStack(spacing: 12) {
                        ToneIconBadge(systemImage: allOK ? "checkmark" : "exclamationmark.triangle", tone: allOK ? .success : .warning, size: 36)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(allOK ? "已合入 \(appliedRepos) 个仓库 · \(applied.count) 个分支" : "合入完成 · \(applied.count)/\(flow.results.count) 成功")
                                .font(.headline)
                            Text(allOK ? "合入前恢复备份已保存" : "部分分支需要处理")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                ForEach(flow.results) { result in
                    Card(tone: result.state == .applied ? .plain : .warning) {
                        HStack(spacing: 9) {
                            Image(systemName: result.state == .applied ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(result.state == .applied ? Color.green : Color.orange)
                            Text(name(result.repositoryID)).fontWeight(.medium)
                            BranchChip(name: Presentation.branch(result.localRef))
                            Spacer()
                            StatusCapsule(Pill(label(result), result.state == .applied ? .incoming : .warning))
                        }
                        if result.state != .applied {
                            Text(result.detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        if result.state == .failed || result.state == .needsRecovery {
                            Button("去任务与恢复", action: openTasks).controlSize(.small)
                        }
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
                Button("完成") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("receive-done")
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
    private var cardTone: CardTone {
        if item.failure != nil { return .warning }
        if plan?.outcome == .conflicts { return .danger }
        return .plain
    }

    var body: some View {
        Card(tone: cardTone) {
            if let failure = item.failure {
                let explained = Presentation.receiveFailure(failure, peerName: flow.peerName)
                HStack(alignment: .top, spacing: 11) {
                    ToneIconBadge(systemImage: "exclamationmark.triangle", tone: .warning, size: 28)
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) {
                            BranchChip(name: Presentation.branch(item.remoteRef))
                            StatusCapsule(Pill(item.baselineChoices == nil ? "暂时不能取回" : "需选起点分支", .warning))
                        }
                        Text(explained.cause).font(.callout.weight(.medium))
                        Text(explained.advice).font(.caption).foregroundStyle(.secondary)
                        DisclosureGroup("技术细节") {
                            Text(failure).font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .font(.caption)
                    }
                    Spacer()
                    if let choices = item.baselineChoices {
                        Menu("选择起点分支") {
                            ForEach(choices) { choice in
                                let local = Presentation.branch(choice.sourceRef), remote = Presentation.branch(choice.remoteRef)
                                let label = local == remote ? local : "\(local) → \(remote)"
                                Button("\(label) · 上次同步 \(choice.canonicalAnchor.prefix(8))") {
                                    Task { await flow.chooseBaseline(choice, for: item) }
                                }
                                .accessibilityIdentifier("receive-baseline-option-\(local)")
                            }
                        }
                        .controlSize(.small).fixedSize()
                        .disabled(app.tasks.isBusy)
                        .accessibilityIdentifier("receive-baseline-\(name)-\(branch)")
                    } else {
                        Button("任务与恢复", action: openTasks).controlSize(.small)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("receive-failure-\(name)-\(Presentation.branch(item.remoteRef))")
            } else if let plan {
                header(plan)
                if item.isNewBranch, let baseline = flow.chosenBaseline(for: item) {
                    Label("起点分支 · \(Presentation.branch(baseline.sourceRef)) · \(plan.checkpoint.canonicalAnchor.prefix(8))",
                          systemImage: "arrow.triangle.branch")
                        .font(.caption).foregroundStyle(.secondary)
                }
                commits(plan)
                let restore = Presentation.restoreSummary(plan.restore)
                HStack(spacing: 14) {
                    HStack(spacing: 6) {
                        Label("取回身份", systemImage: "person")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(restore.short).font(.callout.weight(.medium)).help(restore.full)
                        Button("修改", action: onRestore)
                            .buttonStyle(.link)
                            .font(.callout)
                            .accessibilityIdentifier("receive-restore-\(name)")
                    }
                    files(plan)
                }
                if restore.full != restore.short {
                    DisclosureGroup("身份变化详情") {
                        Text(restore.full).font(.caption).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.caption)
                }
                ForEach(restore.coAuthors) { line in
                    Text(line.text)
                        .font(.caption)
                        .foregroundStyle(line.tone == .warning ? .orange : .secondary)
                        .help(line.detail)
                }
                HStack(spacing: 12) {
                    if plan.outcome == .mergeReady {
                        Label("合并提交作者 · \(plan.mergeAuthor.name)", systemImage: "arrow.triangle.merge")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .help(plan.mergeAuthor.display)
                    }
                    if !item.isNewBranch && plan.sourceSnapshot.branch.map(Presentation.branch) != branch {
                        Label("\(branch) 未检出，仅更新分支", systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if plan.outcome == .conflicts { conflicts(plan) }
            }
        }
        .alert("改本机分支名", isPresented: $renaming) {
            TextField("分支名", text: $newName)
            Button("改名") { let value = newName; Task { await flow.rename(item, to: value) } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("\(flow.peerName) · \(Presentation.branch(item.remoteRef))")
        }
    }

    private func header(_ plan: SyncPlan) -> some View {
        HStack(spacing: 8) {
            if plan.outcome == .conflicts {
                ToneIconBadge(systemImage: "exclamationmark.triangle", tone: .danger, size: 22)
            } else {
                Toggle("", isOn: Binding(get: { flow.selection.contains(item.id) && flow.isApplicable(item) },
                                         set: { if $0 { flow.selection.insert(item.id) } else { flow.selection.remove(item.id) } }))
                    .labelsHidden().toggleStyle(.checkbox)
                    .disabled(!flow.isApplicable(item))
                    .accessibilityIdentifier("receive-select-\(name)-\(branch)")
            }
            BranchChip(name: item.isNewBranch && Presentation.branch(item.remoteRef) != branch ? "\(Presentation.branch(item.remoteRef)) → \(branch)" : branch)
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
            VStack(alignment: .leading, spacing: 4) {
                ForEach(shown, id: \.oid) { commit in
                    HStack(spacing: 8) {
                        Circle().fill(Color.secondary.opacity(0.45)).frame(width: 5, height: 5)
                        Text(commit.title).font(.callout).lineLimit(1)
                        Spacer()
                        Text(Date(timeIntervalSince1970: TimeInterval(commit.timestamp)).formatted(date: .abbreviated, time: .shortened))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if total > shown.count {
                    if expanded {
                        Text("其余 \(total - shown.count) 个未列出").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Button("还有 \(total - shown.count) 个") { expanded = true }.buttonStyle(.link).font(.caption)
                    }
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5))
        }
    }

    @ViewBuilder private func files(_ plan: SyncPlan) -> some View {
        let changes = plan.remoteChanges ?? []
        if !changes.isEmpty || !plan.changedFiles.isEmpty {
            HStack(spacing: 6) {
                Image(systemName: "doc").foregroundStyle(.secondary).font(.caption)
                Text(summary(changes, fallback: plan.changedFiles.count)).font(.callout).foregroundStyle(.secondary)
                Button("查看差异") { openWindow(value: plan.id) }
                    .buttonStyle(.link)
                    .font(.callout)
                    .accessibilityIdentifier("receive-diff-\(name)-\(branch)")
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
        return VStack(alignment: .leading, spacing: 7) {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(plan.conflicts, id: \.self) { file in
                    HStack(spacing: 6) {
                        Text("!").font(.caption.monospaced().bold()).foregroundStyle(.red)
                        Text(file).font(.caption.monospaced()).foregroundStyle(.red)
                    }
                }
                Text(path)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("receive-isolated-path-\(name)")
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            HStack(spacing: 8) {
                Button("打开隔离副本") { AppActions.open(URL(fileURLWithPath: path)) }
                    .controlSize(.small)
                    .help("在隔离副本中解决冲突并执行 git add，原仓库不受影响")
                Button("核对解决结果") { Task { await flow.markResolved(item) } }
                    .controlSize(.small)
                    .help("在隔离副本中解决冲突并执行 git add 后点击核对")
                    .accessibilityIdentifier("receive-resolved-\(name)")
                Button("本次跳过") { flow.skipItem(item) }
                    .controlSize(.small)
                    .accessibilityIdentifier("receive-skip-conflict-\(name)-\(branch)")
            }
        }
    }
}

/// How this repository's received commits are restored; saving re-checks only this repository.
struct RestorePanel: View {
    @Environment(AppState.self) private var app
    @Environment(IdentityPresetStore.self) private var presets
    @Environment(\.dismiss) private var dismiss
    let flow: ReceiveFlow
    let repositoryID: UUID
    @State private var restore: RestoreMode?
    @State private var importAuthor = TransformDraft(.preserve)
    @State private var importCommitter = TransformDraft(.preserve)
    @State private var importCommitterSame = true
    @State private var error: String?
    @State private var loaded = false

    private var repository: RepositoryRecord? { app.library.repositories.first { $0.id == repositoryID } }
    private var peer: PeerProfile? { app.library.peers.first { $0.id == flow.peerID } }
    private var availablePresets: [IdentityPreset] { presets.merged(with: peer?.extraIdentities ?? []) }
    private var isExplicit: Bool { if case .explicit? = restore { true } else { false } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "取回身份", systemImage: "person.crop.circle", tone: .incoming, scopePill: repository?.name)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Card {
                        Text("取回时还原为").font(.headline)
                        RestorePicker(
                            selection: $restore,
                            includeFollow: true,
                            includeReverse: true,
                            includeExplicit: true,
                            presets: availablePresets,
                            localIdentityPreview: repository?.localAuthor?.display,
                            showMissingLocalHint: true,
                            identifier: "receive-restore-mode"
                        )
                        if isExplicit {
                            TransformEditor(title: "取回作者", draft: $importAuthor, identifier: "receive-import-author", isImport: true)
                            Toggle("提交者同规则", isOn: $importCommitterSame)
                            if !importCommitterSame {
                                TransformEditor(title: "取回提交者", draft: $importCommitter, identifier: "receive-import-committer", isImport: true)
                            }
                        }
                    }
                    ErrorLine(text: error)
                }
                .padding(20)
            }
            Divider()
            HStack {
                ShieldNote("仅影响新取回的提交")
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存并重新检查") { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!loaded)
                    .accessibilityIdentifier("receive-restore-save")
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            .background(.bar)
        }
        .frame(width: isExplicit ? 680 : 560, height: isExplicit ? 560 : 320)
        .task {
            if let draft = try? await app.engine.handoffDraft(repositoryID: repositoryID, peerID: flow.peerID) {
                restore = draft.restore
                if case .explicit(let importA, let importC)? = draft.restore {
                    importAuthor = TransformDraft(importA)
                    importCommitter = TransformDraft(importC)
                    importCommitterSame = importA == importC
                }
            }
            loaded = true
        }
    }

    private func save() {
        error = nil
        do {
            let resolved: RestoreMode?
            switch restore {
            case .identity(let identity)?:
                try identity.validate()
                resolved = .identity(identity)
            case .explicit?:
                let authorRule = try importAuthor.value()
                let committerRule = importCommitterSame ? authorRule : try importCommitter.value()
                resolved = .explicit(author: authorRule, committer: committerRule)
            default:
                resolved = restore
            }
            dismiss()
            Task { await flow.changeRestore(repositoryID, to: resolved) }
        } catch {
            self.error = Redactor.clean(error.localizedDescription)
        }
    }
}
