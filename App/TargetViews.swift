import SwiftUI
import GitBridgeCore

struct PublishNextStep: View {
    @EnvironmentObject var model: AppModel
    let repository: RepositoryRecord
    var targets: [PublishTarget] { model.targets.filter { $0.repositoryID == repository.id && $0.enabled } }
    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 18) {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("下一步：预览并推送", systemImage: "arrow.up.circle.fill").font(.headline)
                        Text("目标已保存 → 核对分支和身份 → 确认 Push → 查看核验结果").font(.caption).foregroundStyle(.secondary)
                        Text("空远端会在预览中显示「新建发布」，确认后创建勾选的分支。").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("预览并推送…") { model.preparePush(targetIDs: Set(targets.map(\.id))) }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        .disabled(targets.isEmpty || model.isBusy || !model.ready)
                        .accessibilityIdentifier("prepare-repository-push")
                }
                Text(targets.isEmpty ? "请先添加目标并勾选要发布的分支。" : "本次包含此工作区的 \(Set(targets.map(\.presentationID)).count) 个目标、\(targets.count) 个分支；所有勾选工作区仍会整批检查。").font(.caption).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
        }
    }
}

struct TargetGroupCard: View {
    @EnvironmentObject var model: AppModel
    let group: TargetGroup
    var target: PublishTarget { group.primary }
    var diagnostic: SSHDiagnostic? { group.members.compactMap { model.diagnostics[$0.id] }.max { $0.checked < $1.checked } }
    var authentication: String {
        if target.url.hasPrefix("http") { return "HTTPS：Keychain / credential helper" }
        if target.url.hasPrefix("/") || target.url.hasPrefix("file:") { return "本地 bare remote" }
        return target.ssh.summary
    }
    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(target.name).font(.headline)
                    Text("\(group.enabled.count) 个分支已勾选").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("编辑分支与身份…") { model.targetDraft = target }.accessibilityIdentifier("edit-target-\(group.id.uuidString)")
                }
                URLList(label: "目标 URL", values: [target.url])
                HStack(alignment: .top, spacing: 20) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("导出 Author：\(target.rules.author.summary)")
                        Text("导出 Committer：\(target.rules.committer.summary)")
                        Text("导入 Author：\(target.rules.importAuthor.summary)")
                        Text("导入 Committer：\(target.rules.importCommitter.summary)")
                        Text("导出 Co-Author：\(target.rules.coAuthors.summary)")
                        Text("导入 Co-Author：\(target.rules.importCoAuthors.summary)")
                    }.font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(authentication).font(.caption)
                        if let diagnostic {
                            Text(diagnostic.readAccess ? "读取权限已验证" : "读取权限检查未通过").font(.caption).foregroundStyle(diagnostic.readAccess ? .green : .orange)
                            if !target.url.hasPrefix("http"), !diagnostic.acceptedFingerprints.isEmpty { Text("服务器接受：" + diagnostic.acceptedFingerprints.joined(separator: ", ")).font(.caption2).foregroundStyle(.secondary) }
                            Text(diagnostic.checked.formatted()).font(.caption2).foregroundStyle(.secondary)
                        } else if !target.url.hasPrefix("/") && !target.url.hasPrefix("file:") { Text("服务器实际接受身份：尚未验证").font(.caption).foregroundStyle(.secondary) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                Divider()
                ForEach(group.members) { member in TargetBranchRow(target: member) }
                HStack {
                    Button("只读认证 / ref 检查") { model.diagnose(target) }
                    if !target.url.hasPrefix("http") && !target.url.hasPrefix("/") && !target.url.hasPrefix("file:") { Button("首次主机指纹…") { model.scanHost(target) } }
                    Spacer()
                    Button("覆盖远端历史…") {
                        let ids = Set(group.enabled.map(\.id))
                        model.preparePush(targetIDs: ids, replacementTargetIDs: ids)
                    }.disabled(group.enabled.isEmpty || !model.ready)
                        .help("本机 amend/rebase 后，可用当前选中分支重新建立发布基线。先预览覆盖范围，再明确确认。")
                        .accessibilityIdentifier("prepare-replacement-group-\(group.id.uuidString)")
                    Button("预览并推送此目标…") { model.preparePush(targetIDs: Set(group.enabled.map(\.id))) }
                        .buttonStyle(.borderedProminent).disabled(group.enabled.isEmpty || !model.ready)
                        .accessibilityIdentifier("prepare-group-\(group.id.uuidString)")
                }
            }.padding(8)
        }.disabled(model.isBusy)
    }
}

struct TargetBranchRow: View {
    @EnvironmentObject var model: AppModel
    let target: PublishTarget
    var checkpoint: SyncCheckpoint? { model.checkpoints[target.id] }
    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Toggle(isOn: Binding(get: { target.enabled }, set: { model.setEnabled(target, $0) })) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(target.sourceBranch + " → " + target.targetBranch).font(.system(.caption, design: .monospaced))
                    if let checkpoint {
                        (Text("上次同步：") + Text(checkpoint.updated, format: .dateTime.month().day().hour().minute())).font(.caption2).foregroundStyle(.secondary)
                        if model.needsPublishingMigration(target) {
                            Text("发布规则或地址已更新；先拉回，再确认历史迁移").font(.caption2).foregroundStyle(.secondary)
                        } else if checkpoint.epochID != target.epochID {
                            Text("导入规则已更新；重新拉回分析即可使用").font(.caption2).foregroundStyle(.secondary)
                        } else { Text("此分支基线已保存").font(.caption2).foregroundStyle(.secondary) }
                    } else { Text("尚未发布 · 先预览并推送").font(.caption2).foregroundStyle(.secondary) }
                }
            }.toggleStyle(.checkbox).accessibilityIdentifier("enabled-target-\(target.id.uuidString)")
            Spacer()
            Text("规则 v\(target.rules.version)").font(.caption2).foregroundStyle(.secondary)
            Button("拉回分析与预演") { model.analyze(target) }
                .disabled(checkpoint == nil).help(checkpoint == nil ? "完成此分支首次发布后可拉回" : "按当前导入身份在隔离副本恢复并预演此分支")
                .accessibilityIdentifier("analyze-\(target.id.uuidString)")
        }.padding(.vertical, 5)
    }
}
