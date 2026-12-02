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

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("交给 \(flow.peerName)").font(.title3.weight(.semibold)).padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 10)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer.padding(16)
        }
        .frame(minWidth: 860, minHeight: 640)
        .interactiveDismissDisabled(flow.phase == .running || flow.phase == .checking)
        .sheet(item: $override) { target in OverrideSheet(flow: flow, targetID: target.id) }
    }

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
                Button("重新检查") { Task { await flow.start() } }.accessibilityIdentifier("send-recheck")
            }
            .padding(24)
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
            VStack(alignment: .leading, spacing: 12) {
                ErrorLine(text: app.tasks.lastError)
                if repositoryIDs.isEmpty { Text("没有需要交出的内容").foregroundStyle(.secondary) }
                ForEach(repositoryIDs, id: \.self) { id in
                    SendRepositoryCard(flow: flow, repositoryID: id, onOverride: { override = OverrideTarget(id: $0) }, onReceive: { app.startReceive() })
                }
                let unchanged = app.library.repositories.filter { (flow.batch?.unchangedRepositoryIDs ?? []).contains($0.id) }.map(\.name)
                if !unchanged.isEmpty { Text("\(unchanged.joined(separator: "、")) 无新提交").foregroundStyle(.secondary) }
            }
            .padding(20)
        }
    }

    private var results: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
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
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction).accessibilityIdentifier("send-done")
            case .checking, .running:
                Button("取消") { app.tasks.cancel() }
            default:
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                if flow.phase == .review {
                    Button("推送到 \(flow.peerName) · \(flow.confirmCount) 个仓库") { Task { await flow.push() } }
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
    private func ids(_ list: [UUID]?) -> [PublishTarget] { (list ?? []).compactMap(target).filter { $0.repositoryID == repositoryID } }

    var body: some View {
        Card {
            Text(name).font(.headline)
            ForEach(plans, id: \.id) { plan in planRow(plan) }
            ForEach(failures, id: \.id) { failure in failureRow(failure) }
            ForEach(flow.batch?.branchFailures.filter { $0.repositoryID == repositoryID } ?? [], id: \.sourceRef) { failure in
                HStack { StatusCapsule(Presentation.failure(failure.kind)); Text(Presentation.branch(failure.sourceRef)); Text(failure.reason).font(.caption).foregroundStyle(.secondary) }
            }
            ForEach(ids(flow.batch?.localDeletedTargetIDs), id: \.id) { deleted in
                HStack {
                    Text("本机已删除 \(Presentation.branch(deleted.sourceRef))").foregroundStyle(.secondary)
                    Spacer()
                    Button("停止交接") { Task { await flow.stopHandoff(deleted.id) } }
                        .accessibilityIdentifier("send-stop-\(name)-\(Presentation.branch(deleted.sourceRef))")
                }
            }
            ForEach(ids(flow.batch?.remoteDeletedTargetIDs), id: \.id) { deleted in
                HStack {
                    Text("\(flow.peerName) 上已删除 \(Presentation.branch(deleted.targetRef))").foregroundStyle(.secondary)
                    Spacer()
                    Button("停止交接") { Task { await flow.stopHandoff(deleted.id) } }
                        .accessibilityIdentifier("send-stop-\(name)-\(Presentation.branch(deleted.sourceRef))")
                    Button("重新推送到 \(flow.peerName)…") { Task { await flow.requestReplacement(deleted.id) } }
                        .accessibilityIdentifier("send-repush-\(name)-\(Presentation.branch(deleted.sourceRef))")
                }
            }
        }
    }

    private func planRow(_ plan: PublishPlan) -> some View {
        let branch = Presentation.branch(plan.target.sourceRef)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Toggle("", isOn: Binding(get: { flow.selection.contains(plan.target.id) && flow.isSelectable(plan) },
                                         set: { if $0 { flow.selection.insert(plan.target.id) } else { flow.selection.remove(plan.target.id) } }))
                    .labelsHidden().toggleStyle(.checkbox)
                    .disabled(!flow.isSelectable(plan))
                    .accessibilityIdentifier("send-select-\(name)-\(branch)")
                StatusCapsule(Presentation.mode(plan.mode))
                Text("\(branch) → \(Presentation.branch(plan.target.targetRef))").font(.body.monospaced())
                Text("\(plan.rewrite.total) 个提交（新建 \(plan.rewrite.created) · 复用 \(plan.rewrite.reused)）").foregroundStyle(.secondary)
                Spacer()
                if plan.mode == .migration && !flow.approved.contains(plan.target.id) {
                    Button("确认覆盖…") { onOverride(plan.target.id) }.accessibilityIdentifier("send-override-\(name)-\(branch)")
                }
            }
            Text(Redactor.clean(plan.target.url)).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            ForEach(plan.rewrite.identityExamples, id: \.self) { Text($0).font(.caption) }
            if plan.rewrite.signaturesRemoved > 0 { Text("移除 \(plan.rewrite.signaturesRemoved) 个失效签名").font(.caption) }
            Text("认证：\(authentication(plan.target))").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func authentication(_ target: PublishTarget) -> String {
        switch try? TargetURL.parse(target.url) {
        case .local?: "本机 bare 仓库"
        case .https?: "HTTPS 凭证"
        case .ssh?: target.ssh.mode == .fixed ? "SSH key \(target.ssh.publicFingerprint ?? "")" : "SSH（系统 OpenSSH / agent）"
        case nil: "—"
        }
    }

    private func failureRow(_ failure: PlanningFailure) -> some View {
        let branch = target(failure.targetID).map { Presentation.branch($0.sourceRef) } ?? failure.targetName
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                StatusCapsule(Presentation.failure(failure.kind))
                Text(branch).font(.body.monospaced())
                Spacer()
                if failure.kind == .remoteAhead {
                    Button("先从 \(flow.peerName) 取回", action: onReceive).buttonStyle(.borderedProminent)
                }
                if failure.canReplaceHistory != false && [.remoteAhead, .localHistoryChanged, .remoteHistoryChanged].contains(failure.kind) {
                    Button("覆盖远端历史…") { Task { await flow.requestReplacement(failure.targetID) } }
                        .accessibilityIdentifier("send-replace-\(name)-\(branch)")
                }
                if failure.kind == .localHistoryChanged {
                    Button("查看恢复记录") { app.sheet = nil; app.selection = .tasks }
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
        Card {
            HStack {
                Image(systemName: task.state == .succeeded ? "checkmark.circle" : "exclamationmark.triangle")
                    .foregroundStyle(task.state == .succeeded ? Color.green : Color.orange)
                Text(app.library.repositories.first { $0.id == task.repositoryID }?.name ?? "")
                if let plan { Text(Presentation.branch(plan.target.targetRef)).font(.body.monospaced()) }
                Spacer()
                Text(label).foregroundStyle(.secondary)
            }
            if task.state != .succeeded { Text(task.detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            if task.state == .unknown { Button("结果待核验 · 去任务与恢复", action: openTasks) }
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

struct CommandBox: View {
    let command: String
    let identifier: String
    var body: some View {
        HStack(alignment: .top) {
            Text(command).font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            Button("复制") { AppActions.copy(command) }.accessibilityIdentifier(identifier)
        }
        .padding(8)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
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
        VStack(alignment: .leading, spacing: 12) {
            Text("覆盖 \(flow.peerName) 上的 \(branch)").font(.title3.weight(.semibold))
            if let plan {
                if let replacement = plan.historyReplacement {
                    Text("\(flow.peerName) 上会丢失 \(replacement.removedCommitCount) 个提交，新推送 \(replacement.addedCommitCount) 个提交").font(.headline)
                    if !replacement.fileChanges.isEmpty {
                        List(replacement.fileChanges) { change in
                            HStack { Text(change.kind.label).foregroundStyle(.secondary).frame(width: 60, alignment: .leading); Text(change.path) }
                        }
                        .frame(height: 170)
                    }
                    Text(plan.oldRemoteBackup != nil ? "旧远端已备份" : "旧远端没有可备份的内容").foregroundStyle(.secondary)
                } else {
                    Text("\(flow.peerName) 上的分支已删除，将重新推送 \(plan.rewrite.total) 个提交").font(.headline)
                }
                Text(Redactor.clean(plan.target.url)).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            Toggle("确认覆盖 \(branch)", isOn: $confirmed).toggleStyle(.checkbox).accessibilityIdentifier("override-confirm")
            ShieldNote("用 lease 推送：远端在此期间变化会被拒绝")
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("覆盖") { flow.approve(targetID); dismiss() }
                    .buttonStyle(.borderedProminent).tint(.red)
                    .disabled(!confirmed)
                    .accessibilityIdentifier("override-approve")
            }
        }
        .padding(20)
        .frame(width: 580)
    }
}
