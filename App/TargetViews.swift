import SwiftUI
import GitBridgeCore

struct PublishNextStep: View {
    @EnvironmentObject var model: AppModel
    let repository: RepositoryRecord
    var targets: [PublishTarget] { model.targets.filter { $0.repositoryID == repository.id && $0.enabled } }

    var body: some View {
        SurfaceCard(padding: 14, tone: targets.isEmpty ? .neutral : .accent) {
            HStack(alignment: .center, spacing: 16) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(targets.isEmpty ? Color.secondary : Color.accentColor)

                VStack(alignment: .leading, spacing: 4) {
                    Text("下一步：预览并推送")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text(targets.isEmpty
                         ? "添加发布目标并勾选要同步的本机分支，保存后在此核对身份与分支范围。"
                         : "已就绪 \(Set(targets.map(\.presentationID)).count) 个目标、\(targets.count) 个启用分支；空远端将显示「新建发布」，确认后才写入远端。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button("预览并推送…") { model.preparePush(targetIDs: Set(targets.map(\.id))) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .disabled(targets.isEmpty || model.isBusy || !model.ready)
                    .accessibilityIdentifier("prepare-repository-push")
            }
        }
    }
}

struct TargetGroupCard: View {
    @EnvironmentObject var model: AppModel
    let group: TargetGroup
    var target: PublishTarget { group.primary }
    var diagnostic: SSHDiagnostic? { group.members.compactMap { model.diagnostics[$0.id] }.max { $0.checked < $1.checked } }
    var discovery: RemoteBranchDiscovery? { model.remoteDiscoveries[group.id] }
    var hasConfirmedBaseline: Bool { group.members.contains { model.checkpoints[$0.id] != nil } }

    private var authBadge: (text: String, symbol: String, tone: StatusTone) {
        if target.url.hasPrefix("/") || target.url.hasPrefix("file:") {
            return ("本地 Bare Remote", "internaldrive", .neutral)
        }
        if target.url.hasPrefix("http") {
            return ("HTTPS · Keychain 凭证", "lock", .neutral)
        }
        let modeText: String
        if target.ssh.mode == .fixed {
            let keyName = target.ssh.keyPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Agent 公钥"
            modeText = "固定 Key: \(keyName)"
        } else {
            modeText = "自动 OpenSSH Profile"
        }
        if let diagnostic {
            return diagnostic.readAccess
                ? ("\(modeText) · 已验证", "key.fill", .positive)
                : ("\(modeText) · 诊断未通过", "exclamationmark.triangle.fill", .caution)
        }
        return ("\(modeText) · 待验证", "key", .neutral)
    }

    var visibleMembers: [PublishTarget] {
        group.members.filter { member in
            member.enabled || model.checkpoints[member.id] != nil
        }
    }

    var body: some View {
        SurfaceCard(padding: 15) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) {
                            Text(target.name)
                                .font(.system(size: 14.5, weight: .semibold))
                            StatusPill(text: "\(group.enabled.count) 个分支已勾选", tone: group.enabled.isEmpty ? .neutral : .accent)
                            let badge = authBadge
                            StatusPill(text: badge.text, symbol: badge.symbol, tone: badge.tone)
                        }
                        Text(target.url)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .lineLimit(2)
                        if let diagnostic, !target.url.hasPrefix("http"), !diagnostic.acceptedFingerprints.isEmpty {
                            Text("服务器接受指纹：" + diagnostic.acceptedFingerprints.joined(separator: ", "))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    Spacer()
                    Button("配置规则…") { model.targetDraft = target }
                        .accessibilityIdentifier("edit-target-\(group.id.uuidString)")
                }

                DualTrackIdentityCard(rules: target.rules)

                VStack(alignment: .leading, spacing: 6) {
                    ForEach(visibleMembers.isEmpty ? group.members : visibleMembers) { member in
                        TargetBranchRow(target: member)
                    }
                }

                if let discovery {
                    RemoteDiscoverySummaryBox(donor: target, discovery: discovery)
                }

                Divider()

                HStack(spacing: 8) {
                    if hasConfirmedBaseline {
                        Button {
                            model.discoverRemoteBranches(for: target)
                        } label: {
                            Label("扫描远端新分支", systemImage: "arrow.triangle.branch")
                        }
                        .help("检查其他电脑推送到此远端仓库的新建分支，并在隔离副本中恢复预演")
                        .accessibilityIdentifier("discover-branches-\(group.id.uuidString)")
                    }

                    Menu {
                        Button("只读认证 / ref 检查") { model.diagnose(target) }
                        if !target.url.hasPrefix("http") && !target.url.hasPrefix("/") && !target.url.hasPrefix("file:") {
                            Button("核对首次 SSH 主机指纹…") { model.scanHost(target) }
                        }
                    } label: {
                        Label("连接诊断", systemImage: "stethoscope")
                    }
                    .fixedSize()

                    Button("覆盖远端历史…") {
                        let ids = Set(group.enabled.map(\.id))
                        model.preparePush(targetIDs: ids, replacementTargetIDs: ids)
                    }
                    .disabled(group.enabled.isEmpty || !model.ready)
                    .help("本机 amend/rebase 后，可用当前选中分支重新建立发布基线。先预览覆盖范围，再明确确认。")
                    .accessibilityIdentifier("prepare-replacement-group-\(group.id.uuidString)")

                    Spacer()

                    Button("预览并推送此目标…") {
                        model.preparePush(targetIDs: Set(group.enabled.map(\.id)))
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(group.enabled.isEmpty || !model.ready)
                    .accessibilityIdentifier("prepare-group-\(group.id.uuidString)")
                }
            }
        }
        .disabled(model.isBusy)
    }
}

struct RemoteDiscoverySummaryBox: View {
    @EnvironmentObject var model: AppModel
    let donor: PublishTarget
    let discovery: RemoteBranchDiscovery

    var body: some View {
        SubtlePanel(padding: 10) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(
                        discovery.untrackedItems.isEmpty
                            ? "远端共 \(discovery.items.count) 个分支，均已纳入同步管理"
                            : "发现 \(discovery.untrackedItems.count) 个远端未纳管新分支",
                        systemImage: discovery.untrackedItems.isEmpty ? "checkmark.circle.fill" : "arrow.down.forward.circle.fill"
                    )
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(discovery.untrackedItems.isEmpty ? Color.green : Color.accentColor)

                    Spacer()
                    Text(discovery.checkedAt, format: .dateTime.hour().minute().second())
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if !discovery.untrackedItems.isEmpty {
                    Text("其他电脑新建并推送的分支可按当前目标的导入身份恢复，确认应用后将在源工作区创建对应本地分支。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    ForEach(discovery.untrackedItems) { item in
                        HStack(spacing: 10) {
                            HStack(spacing: 5) {
                                Text(item.remoteBranch)
                                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                Image(systemName: "arrow.right")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Text(item.suggestedLocalBranch)
                                    .font(.system(size: 11.5, design: .monospaced))
                            }
                            StatusPill(
                                text: item.localBranchExists ? "本机已有同名分支" : "拉回后创建本机分支",
                                tone: item.localBranchExists ? .caution : .accent
                            )
                            Spacer()
                            Button("拉回并预演新分支") {
                                model.analyzeDiscoveredBranch(donor: donor, remoteRef: item.remoteRef, localRef: item.suggestedLocalRef)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(!discovery.hasConfirmedBaseline)
                            .accessibilityIdentifier("pull-remote-branch-\(item.remoteBranch)")
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
    }
}

struct TargetBranchRow: View {
    @EnvironmentObject var model: AppModel
    let target: PublishTarget
    var checkpoint: SyncCheckpoint? { model.checkpoints[target.id] }
    var canAnalyzeViaSibling: Bool {
        guard checkpoint == nil else { return true }
        return model.targets.contains {
            $0.repositoryID == target.repositoryID &&
            $0.presentationID == target.presentationID &&
            model.checkpoints[$0.id] != nil
        }
    }

    var body: some View {
        SubtlePanel(padding: 8) {
            HStack(alignment: .center, spacing: 12) {
                Toggle(isOn: Binding(get: { target.enabled }, set: { model.setEnabled(target, $0) })) {
                    HStack(spacing: 8) {
                        Text(target.sourceBranch + " → " + target.targetBranch)
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        if let checkpoint {
                            if model.needsPublishingMigration(target) {
                                StatusPill(text: "规则已更新 · 需迁移", tone: .caution)
                            } else if checkpoint.epochID != target.epochID {
                                StatusPill(text: "导入规则已更新", tone: .accent)
                            } else {
                                StatusPill(text: "基线已对齐", showDot: true, tone: .positive)
                            }
                        } else {
                            StatusPill(text: "尚未发布", tone: .neutral)
                        }
                    }
                }
                .toggleStyle(.checkbox)
                .accessibilityIdentifier("enabled-target-\(target.id.uuidString)")

                Spacer()

                if let checkpoint {
                    (Text("上次同步 ") + Text(checkpoint.updated, format: .dateTime.month().day().hour().minute()))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Text("v\(target.rules.version)")
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)

                Button("拉回分析") { model.analyze(target) }
                    .controlSize(.small)
                    .disabled(checkpoint == nil && !canAnalyzeViaSibling)
                    .help(checkpoint == nil ? "完成首次发布后可拉回此分支" : "按当前导入身份在隔离副本恢复并预演此分支")
                    .accessibilityIdentifier("analyze-\(target.id.uuidString)")
            }
        }
    }
}
