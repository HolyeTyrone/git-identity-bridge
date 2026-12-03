import SwiftUI
import GitBridgeCore
import GitBridgeWorkflow

struct SendHost: View {
    let flow: SendFlow
    var body: some View { SendSheet(flow: flow) }
}

func shellQuote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }

/// 「交给 B」: check and rewrite in isolation, one card per repository, push after one confirmation.
struct SendSheet: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Bindable var flow: SendFlow
    @State private var override: OverrideTarget?

    struct OverrideTarget: Identifiable { var id: UUID }

    private var scopeTitle: String {
        switch flow.scope {
        case .project(let id): app.library.projects.first { $0.id == id }?.name ?? "项目"
        case .repository(let id): app.library.repositories.first { $0.id == id }?.name ?? "仓库"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "交给 \(flow.peerName)", systemImage: "arrow.up", tone: .outgoing, scopePill: scopeTitle) {
                if flow.phase == .review {
                    Button { Task { await flow.start() } } label: {
                        Label("重新检查", systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .disabled(app.tasks.isBusy)
                    .accessibilityIdentifier("send-review-recheck")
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
        .sheet(item: $override) { target in OverrideSheet(flow: flow, targetID: target.id) }
    }

    @ViewBuilder private var content: some View {
        switch flow.phase {
        case .checking:
            ProgressPanel(tasks: app.tasks, steps: ["隔离改写", "推送远端", "核对远端"], activeStep: 0)
        case .running:
            ProgressPanel(tasks: app.tasks, steps: ["隔离改写", "推送远端", "核对远端"], activeStep: 1)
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
                    .accessibilityIdentifier("send-recheck")
            }
            .padding(28)
        }
    }

    private var repositoryIDs: [UUID] {
        var ids = Set(flow.publish?.plans.map(\.target.repositoryID) ?? [])
        let targets = Dictionary(uniqueKeysWithValues: app.library.targets.map { ($0.id, $0.repositoryID) })
        for failure in flow.publish?.failures ?? [] { if let id = targets[failure.targetID] { ids.insert(id) } }
        for failure in flow.batch?.branchFailures ?? [] { ids.insert(failure.repositoryID) }
        for id in (flow.batch?.localDeletedTargetIDs ?? []) + (flow.batch?.remoteDeletedTargetIDs ?? []) { if let repository = targets[id] { ids.insert(repository) } }
        return app.library.repositories.filter { ids.contains($0.id) }.map(\.id)
    }

    private var review: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ErrorLine(text: app.tasks.lastError)
                if repositoryIDs.isEmpty {
                    ContentUnavailableView("没有需要交出的内容", systemImage: "checkmark.circle")
                        .frame(maxWidth: .infinity, minHeight: 240)
                }
                ForEach(repositoryIDs, id: \.self) { id in
                    SendRepositoryCard(flow: flow, repositoryID: id, onOverride: { override = OverrideTarget(id: $0) }, onReceive: { app.startReceive() })
                }
                let unchanged = app.library.repositories.filter { (flow.batch?.unchangedRepositoryIDs ?? []).contains($0.id) }.map(\.name)
                if !unchanged.isEmpty {
                    Label("\(unchanged.joined(separator: "、")) 无新提交", systemImage: "checkmark")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(20)
        }
    }

    private var results: some View {
        let succeeded = flow.results.filter { $0.state == .succeeded }
        let repoCount = Set(succeeded.map(\.repositoryID)).count
        let allOK = !flow.results.isEmpty && succeeded.count == flow.results.count
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Card(tone: allOK ? .success : .warning) {
                    HStack(spacing: 12) {
                        ToneIconBadge(systemImage: allOK ? "checkmark" : "exclamationmark.triangle", tone: allOK ? .success : .warning, size: 36)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(allOK ? "已交给 \(flow.peerName) · \(repoCount) 个仓库" : "交出完成 · \(succeeded.count)/\(flow.results.count) 已确认")
                                .font(.headline)
                            Text(allOK ? "远端提交核对一致，同步记录已更新" : "部分分支结果待核验或失败")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                ForEach(flow.results, id: \.id) { task in
                    SendResultCard(flow: flow, task: task) { dismiss(); app.selection = .tasks }
                }
            }
            .padding(20)
        }
    }

    private var footer: some View {
        HStack {
            ShieldNote("推送后逐个核对远端")
            Spacer()
            switch flow.phase {
            case .done:
                Button("完成") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("send-done")
            case .checking, .running:
                Button("取消") { app.tasks.cancel() }
            default:
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                if flow.phase == .review {
                    Button("交给 \(flow.peerName) · \(flow.confirmCount) 个仓库") { Task { await flow.push() } }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .disabled(flow.confirmCount == 0 || app.tasks.isBusy)
                        .accessibilityIdentifier("send-confirm")
                }
            }
        }
    }
}

struct SendRepositoryCard: View {
    @Environment(AppState.self) private var app
    @Bindable var flow: SendFlow
    let repositoryID: UUID
    let onOverride: (UUID) -> Void
    let onReceive: () -> Void

    private var name: String { app.library.repositories.first { $0.id == repositoryID }?.name ?? "" }
    private var plans: [PublishPlan] { flow.publish?.plans.filter { $0.target.repositoryID == repositoryID } ?? [] }
    private func target(_ id: UUID) -> PublishTarget? { app.library.targets.first { $0.id == id } }
    private var failures: [PlanningFailure] { flow.publish?.failures.filter { target($0.targetID)?.repositoryID == repositoryID } ?? [] }
    private var branchFailures: [SendBranchFailure] { flow.batch?.branchFailures.filter { $0.repositoryID == repositoryID } ?? [] }
    private func ids(_ list: [UUID]?) -> [PublishTarget] { (list ?? []).compactMap(target).filter { $0.repositoryID == repositoryID } }
    private var cardTone: CardTone {
        if !failures.isEmpty || !branchFailures.isEmpty { return .warning }
        if plans.contains(where: { $0.mode == .migration }) { return .danger }
        return .plain
    }

    var body: some View {
        Card(tone: cardTone) {
            HStack(spacing: 8) {
                ToneIconBadge(systemImage: "folder", tone: cardTone == .plain ? .outgoing : (cardTone == .danger ? .danger : .warning), size: 22)
                Text(name).font(.headline)
            }
            ForEach(plans, id: \.id) { plan in planRow(plan) }
            ForEach(failures, id: \.id) { failure in failureRow(failure) }
            ForEach(branchFailures, id: \.sourceRef) { failure in
                HStack(spacing: 8) {
                    StatusCapsule(Presentation.failure(failure.kind))
                    BranchChip(name: Presentation.branch(failure.sourceRef))
                    Text(failure.reason).font(.caption).foregroundStyle(.secondary)
                }
            }
            ForEach(ids(flow.batch?.localDeletedTargetIDs), id: \.id) { deleted in
                HStack {
                    Text("本机已删除 \(Presentation.branch(deleted.sourceRef))").foregroundStyle(.secondary)
                    Spacer()
                    Button("停止交接") { Task { await flow.stopHandoff(deleted.id) } }
                        .controlSize(.small)
                        .accessibilityIdentifier("send-stop-\(name)-\(Presentation.branch(deleted.sourceRef))")
                }
            }
            ForEach(ids(flow.batch?.remoteDeletedTargetIDs), id: \.id) { deleted in
                HStack {
                    Text("\(flow.peerName) 上已删除 \(Presentation.branch(deleted.targetRef))").foregroundStyle(.secondary)
                    Spacer()
                    Button("停止交接") { Task { await flow.stopHandoff(deleted.id) } }
                        .controlSize(.small)
                        .accessibilityIdentifier("send-stop-\(name)-\(Presentation.branch(deleted.sourceRef))")
                    Button("重新推送到 \(flow.peerName)…") { Task { await flow.requestReplacement(deleted.id) } }
                        .controlSize(.small)
                        .accessibilityIdentifier("send-repush-\(name)-\(Presentation.branch(deleted.sourceRef))")
                }
            }
        }
    }

    private func planRow(_ plan: PublishPlan) -> some View {
        let branch = Presentation.branch(plan.target.sourceRef)
        let route = branch == Presentation.branch(plan.target.targetRef) ? branch : "\(branch) → \(Presentation.branch(plan.target.targetRef))"
        let lines = Presentation.exportIdentityLines(plan.rewrite)
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Toggle("", isOn: Binding(get: { flow.selection.contains(plan.target.id) && flow.isSelectable(plan) },
                                         set: { if $0 { flow.selection.insert(plan.target.id) } else { flow.selection.remove(plan.target.id) } }))
                    .labelsHidden().toggleStyle(.checkbox)
                    .disabled(!flow.isSelectable(plan))
                    .accessibilityIdentifier("send-select-\(name)-\(branch)")
                StatusCapsule(Presentation.mode(plan.mode))
                BranchChip(name: route)
                Text("共 \(plan.rewrite.total) 个提交 · 本次改写 \(plan.rewrite.created) · 已复用 \(plan.rewrite.reused)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                if plan.mode == .migration && !flow.approved.contains(plan.target.id) {
                    Button("确认覆盖…") { onOverride(plan.target.id) }
                        .controlSize(.small)
                        .accessibilityIdentifier("send-override-\(name)-\(branch)")
                }
            }
            Text(Redactor.clean(plan.target.url))
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            if !lines.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(lines) { line in
                        HStack(spacing: 6) {
                            Image(systemName: line.tone == .warning ? "exclamationmark.triangle" : "person")
                                .font(.caption2)
                                .foregroundStyle(line.tone == .warning ? Color.orange : Color.secondary)
                            Text(line.text)
                                .font(.caption)
                                .foregroundStyle(line.tone == .warning ? Color.orange : Color.primary)
                        }
                        .help(line.detail)
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5))
            }
            HStack(spacing: 14) {
                Label(Presentation.authSummary(url: plan.target.url, ssh: plan.target.ssh), systemImage: "key")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if plan.rewrite.signaturesRemoved > 0 {
                    Label("移除 \(plan.rewrite.signaturesRemoved) 个失效签名", systemImage: "signature")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func failureRow(_ failure: PlanningFailure) -> some View {
        let branch = target(failure.targetID).map { Presentation.branch($0.sourceRef) } ?? failure.targetName
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                StatusCapsule(Presentation.failure(failure.kind))
                BranchChip(name: branch)
                Spacer()
                if failure.kind == .remoteAhead {
                    Button("先从 \(flow.peerName) 取回", action: onReceive)
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                }
                if failure.canReplaceHistory != false && [.remoteAhead, .localHistoryChanged, .remoteHistoryChanged].contains(failure.kind) {
                    Button("覆盖远端历史…") { Task { await flow.requestReplacement(failure.targetID) } }
                        .controlSize(.small)
                        .accessibilityIdentifier("send-replace-\(name)-\(branch)")
                }
                if failure.kind == .localHistoryChanged {
                    Button("查看恢复记录") { app.sheet = nil; app.selection = .tasks }.controlSize(.small)
                }
            }
            Text(failure.reason).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }
}

struct SendResultCard: View {
    @Environment(AppState.self) private var app
    let flow: SendFlow
    let task: BridgeTask
    let openTasks: () -> Void

    private var plan: PublishPlan? { flow.publish?.plans.first { $0.id == task.id } }

    var body: some View {
        Card(tone: task.state == .succeeded ? .plain : .warning) {
            HStack(spacing: 9) {
                Image(systemName: task.state == .succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(task.state == .succeeded ? Color.green : Color.orange)
                Text(app.library.repositories.first { $0.id == task.repositoryID }?.name ?? "").fontWeight(.medium)
                if let plan { BranchChip(name: Presentation.branch(plan.target.targetRef)) }
                Spacer()
                StatusCapsule(Pill(label, task.state == .succeeded ? .success : .warning))
            }
            if task.state != .succeeded { Text(task.detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            if task.state == .unknown { Button("去任务与恢复", action: openTasks).controlSize(.small) }
            if let plan, task.state == .succeeded {
                if plan.mode == .initial {
                    let name = app.library.repositories.first { $0.id == task.repositoryID }?.name ?? "repo"
                    CommandBox(command: "git clone -- \(shellQuote(plan.target.url)) \(shellQuote(name))", identifier: "copy-clone-\(name)")
                }
                if let guidance = plan.remoteRefreshGuidance {
                    CommandBox(command: guidance.command, identifier: "copy-refresh-\(Presentation.branch(plan.target.targetRef))")
                    Text(guidance.explanation).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var label: String {
        switch task.state {
        case .succeeded: "已确认"
        case .unknown: "结果待核验"
        case .cancelled: "已取消"
        case .failed: "失败"
        default: task.state.label
        }
    }
}

/// Per-branch confirmation of a history replacement; executes with an explicit lease.
struct OverrideSheet: View {
    @Environment(\.dismiss) private var dismiss
    let flow: SendFlow
    let targetID: UUID
    @State private var confirmed = false

    private var plan: PublishPlan? { flow.publish?.plans.first { $0.target.id == targetID } }

    var body: some View {
        let branch = plan.map { Presentation.branch($0.target.targetRef) } ?? ""
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "覆盖 \(flow.peerName) 上的 \(branch)", systemImage: "exclamationmark.triangle", tone: .danger)
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                if let plan {
                    Card(tone: .danger) {
                        HStack(alignment: .top, spacing: 11) {
                            ToneIconBadge(systemImage: "exclamationmark.triangle", tone: .danger, size: 30)
                            VStack(alignment: .leading, spacing: 5) {
                                if let replacement = plan.historyReplacement {
                                    Text("\(flow.peerName) 上会丢失 \(replacement.removedCommitCount) 个提交，新推送 \(replacement.addedCommitCount) 个提交")
                                        .font(.headline)
                                } else {
                                    Text("\(flow.peerName) 上的分支已删除，将重新推送 \(plan.rewrite.total) 个提交")
                                        .font(.headline)
                                }
                                Text(Redactor.clean(plan.target.url)).font(.caption.monospaced()).foregroundStyle(.secondary)
                                HStack(spacing: 6) {
                                    StatusCapsule(Pill(plan.oldRemoteBackup != nil ? "旧远端已备份" : "无旧远端可备份", plan.oldRemoteBackup != nil ? .success : .neutral))
                                    StatusCapsule(Pill("防误覆盖保护", .warning))
                                }
                            }
                        }
                    }
                    if let replacement = plan.historyReplacement, !replacement.fileChanges.isEmpty {
                        Card {
                            Text("变化的文件").font(.subheadline.weight(.semibold))
                            List(replacement.fileChanges) { change in
                                HStack {
                                    Text(change.kind.label).font(.caption).foregroundStyle(.secondary).frame(width: 54, alignment: .leading)
                                    Text(change.path).font(.callout.monospaced())
                                }
                            }
                            .frame(height: 160)
                        }
                    }
                }
                Toggle("确认覆盖 \(branch)", isOn: $confirmed)
                    .toggleStyle(.checkbox)
                    .fontWeight(.medium)
                    .accessibilityIdentifier("override-confirm")
            }
            .padding(20)
            Divider()
            HStack {
                ShieldNote("远端期间若变化将自动拒绝")
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("覆盖") { flow.approve(targetID); dismiss() }
                    .buttonStyle(.borderedProminent).tint(.red)
                    .disabled(!confirmed)
                    .accessibilityIdentifier("override-approve")
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            .background(.bar)
        }
        .frame(width: 600)
    }
}
