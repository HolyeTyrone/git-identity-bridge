import SwiftUI
import GitBridgeCore
import AppKit

struct PublishReview: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    let batch: PublishBatch
    @State private var migrations: Set<UUID> = []

    var canExecute: Bool {
        !batch.plans.isEmpty && batch.plans.allSatisfy { plan in
            (plan.mode != .migration || migrations.contains(plan.target.id)) &&
            [.prepared, .failed, .cancelled].contains(model.tasks.first { $0.id == plan.id }?.state ?? .prepared)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetTitle(
                title: "第 2 步：发布预览 · \(Set(batch.plans.map { $0.target.presentationID }).count) 个目标 / \(batch.plans.count) 个分支",
                subtitle: "所有历史改写已在隔离对象库完成校验；确认发布目标、分支路线与身份映射后执行 Push。"
            )
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(batch.failures) { failure in
                        SurfaceCard(padding: 14, tone: .caution) {
                            VStack(alignment: .leading, spacing: 10) {
                                Label(failure.targetName + " · 计划未就绪", systemImage: "exclamationmark.triangle.fill")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(.orange)
                                Text(failure.reason)
                                    .font(.callout)
                                    .foregroundStyle(.orange)
                                if failure.canReplaceHistory == true {
                                    Button("用当前本机历史覆盖远端…") {
                                        model.publishBatch = nil
                                        model.preparePush(targetIDs: [failure.targetID], replacementTargetIDs: [failure.targetID])
                                    }
                                    .disabled(model.isBusy || !model.ready)
                                    .accessibilityIdentifier("replace-failed-target-\(failure.targetID.uuidString)")
                                    Text("下一步仅生成覆盖预览。确认前可查看 URL、分支、身份和远端将失去的历史；旧映射与恢复信息保留。")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }

                    ForEach(batch.plans) { plan in
                        SurfaceCard(padding: 16) {
                            VStack(alignment: .leading, spacing: 14) {
                                HStack {
                                    Text(plan.target.displayName)
                                        .font(.system(size: 15, weight: .semibold))
                                    Spacer()
                                    StatusPill(
                                        text: modeLabel(plan.mode),
                                        symbol: plan.mode == .initial ? "plus.circle.fill" : (plan.mode == .migration ? "exclamationmark.triangle.fill" : "arrow.up.circle.fill"),
                                        tone: plan.mode == .migration ? .caution : .positive
                                    )
                                }

                                RepositoryFlowPreview(
                                    sourcePath: plan.snapshot.path,
                                    targetName: plan.target.name,
                                    targetURL: plan.target.url,
                                    sourceRemotes: plan.sourceRemotes
                                )
                                BranchRoutePreview(source: plan.target.sourceBranch, destination: plan.target.targetBranch)
                                TargetAuthenticationPreview(target: plan.target)

                                if plan.mode == .initial {
                                    Text("远端尚无此分支，确认后创建 \(plan.target.targetBranch) 并发布勾选分支的历史。")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }

                                HStack(spacing: 10) {
                                    PreviewMetric(value: plan.rewrite.total, label: "选中历史提交", symbol: "arrow.triangle.branch")
                                    PreviewMetric(value: plan.rewrite.identityChanges, label: "本次身份改写", symbol: "person.crop.circle", color: .purple)
                                    PreviewMetric(value: plan.rewrite.reused, label: "复用已发布提交", symbol: "checkmark.circle", color: .green)
                                }

                                if let replacement = plan.historyReplacement {
                                    VStack(alignment: .leading, spacing: 10) {
                                        Label("用当前本机历史覆盖远端", systemImage: "arrow.triangle.2.circlepath")
                                            .font(.headline)
                                            .foregroundStyle(.orange)
                                        HStack(spacing: 10) {
                                            PreviewMetric(value: replacement.remoteCommitCount, label: "远端现有提交", symbol: "externaldrive")
                                            PreviewMetric(value: replacement.removedCommitCount, label: "替换后不再可达", symbol: "minus.circle", color: .orange)
                                            PreviewMetric(value: replacement.addedCommitCount, label: "当前历史发布提交", symbol: "arrow.up.circle", color: .blue)
                                        }
                                        Text("仅替换此目标分支。远端独有提交及文件可能被移除，请核对下方变化。覆盖核验成功后建立新同步基线，旧映射和本次旧基线仍保留在恢复记录中。")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    .accessibilityIdentifier("history-replacement-preview")

                                    if plan.expectedRemote != nil {
                                        FileChangesPanel(
                                            title: "远端文件将如何变化",
                                            changes: replacement.fileChanges,
                                            emptyMessage: "文件内容相同，提交历史仍按上方范围替换。"
                                        )
                                    }
                                }

                                IdentityPreviewPanel(rows: plan.rewrite.identityPreview)

                                Label("源工作区的 remote、身份配置和历史保持原样", systemImage: "checkmark.shield")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)

                                if plan.rewrite.signaturesRemoved > 0 {
                                    Label("发布副本中移除 \(plan.rewrite.signaturesRemoved) 个已失效的签名 header", systemImage: "signature")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                }

                                if plan.mode == .migration {
                                    SurfaceCard(padding: 12, tone: .caution) {
                                        VStack(alignment: .leading, spacing: 8) {
                                            Text(plan.expectedRemote == nil
                                                 ? "远端尚无此分支，将以当前本机历史创建新基线。执行前远端发生变化时会被拒绝。"
                                                 : "此操作将替换目标分支已有历史，旧历史已自动保存恢复 bundle。远端发生并发变化时，Explicit Lease 会安全拒绝。")
                                                .font(.caption)
                                                .foregroundStyle(.orange)
                                            Toggle("我已核对这个目标，确认替换既有历史", isOn: Binding(
                                                get: { migrations.contains(plan.target.id) },
                                                set: { if $0 { migrations.insert(plan.target.id) } else { migrations.remove(plan.target.id) } }
                                            ))
                                            .font(.system(size: 12.5, weight: .semibold))
                                            .accessibilityIdentifier("approve-migration")
                                        }
                                    }
                                }

                                DisclosureGroup("技术详情 · OID、规则与认证") {
                                    VStack(alignment: .leading, spacing: 9) {
                                        URLList(label: "旧 → 新 OID", values: [(plan.expectedRemote ?? "（新建 ref）") + " → " + plan.rewrite.head])
                                        Text("epoch \(plan.target.epochID.uuidString) · 规则 v\(plan.target.rules.version)").font(.caption)
                                        Text("Author：\(plan.target.rules.author.summary)\nCommitter：\(plan.target.rules.committer.summary)\nCo-Author：\(plan.target.rules.coAuthors.summary)").font(.caption)
                                        Text("SSH / 认证：\(plan.target.ssh.summary)").font(.caption)
                                        ForEach(plan.authentication.display, id: \.self) { Text($0).font(.system(.caption2, design: .monospaced)) }
                                        if let backup = plan.oldRemoteBackup {
                                            Text("旧远端 bundle：\(model.rootPath)/\(backup)").font(.caption).textSelection(.enabled)
                                        }
                                    }
                                    .padding(.top, 8)
                                    .textSelection(.enabled)
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("publish-technical-" + plan.id.uuidString)
                            }
                        }
                    }
                }
                .padding(20)
            }
            .accessibilityIdentifier("publish-preview-scroll")

            Divider()

            HStack {
                Button("重新生成计划") {
                    model.publishBatch = nil
                    model.preparePush(
                        targetIDs: Set(batch.plans.map { $0.target.id } + batch.failures.map(\.targetID)),
                        replacementTargetIDs: Set(batch.replacementTargetIDs ?? [])
                    )
                }
                .disabled(model.isBusy)

                Spacer()
                Button("取消") { dismiss() }
                Button("确认 Push · \(batch.plans.count) 个分支") { model.executePush(batch, migrations: migrations) }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isBusy || !canExecute)
                    .accessibilityIdentifier("execute-push")
            }
            .padding(18)
        }
        .frame(width: 1000, height: 790)
    }

    func modeLabel(_ mode: PublishMode) -> String {
        switch mode {
        case .initial: "新建发布"
        case .incremental: "正常增量"
        case .migration: "历史替换 · 明确 lease"
        }
    }
}

struct ApplyReview: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    let plan: SyncPlan

    var body: some View {
        let isCreatingBranch = plan.outcome == .createBranch
        VStack(spacing: 0) {
            SheetTitle(
                title: isCreatingBranch ? "创建本机新分支 · \(plan.target.sourceBranch)" : "接入远端新增内容 · \(plan.outcome.label)",
                subtitle: model.isSyncPlanCurrent(plan)
                    ? (isCreatingBranch
                       ? "确认后将在源工作区创建本地分支 \(plan.target.sourceBranch) 并建立同步基线；当前检出分支与工作文件保持不变。"
                       : "确认后会更新下面的本机分支与工作文件；结果已在隔离副本中预演。")
                    : "此预演已过期或已经应用，请返回拉回与合并，按当前导入身份重新分析。"
            )
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if !model.isSyncPlanCurrent(plan) {
                        SurfaceCard(padding: 10, tone: .caution) {
                            Label("当前设置或同步基线与此预演不同，不能应用旧结果。", systemImage: "arrow.clockwise")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }

                    SyncVisualPreview(plan: plan)

                    FileChangesPanel(
                        title: isCreatingBranch
                            ? "新分支相对于分叉基线包含的文件变化 · \(plan.applicationChanges?.count ?? plan.changedFiles.count)"
                            : "确认后本机将修改的文件 · \(plan.applicationChanges?.count ?? plan.changedFiles.count)",
                        changes: plan.applicationChanges
                    )

                    if plan.outcome == .mergeReady {
                        SurfaceCard(padding: 12) {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("本次合并提交的本机身份")
                                    .font(.system(size: 12.5, weight: .semibold))
                                Text("Author：\(plan.mergeAuthor.name) · \(plan.mergeAuthor.email)")
                                Text("Committer：\(plan.mergeCommitter.name) · \(plan.mergeCommitter.email)")
                            }
                            .font(.caption)
                        }
                    }

                    Label("先保存恢复快照，再受控更新源仓库引用", systemImage: "externaldrive.badge.checkmark")
                        .font(.caption)
                    Label("原 remote 与身份配置保留，应用后可直接继续双向增量同步", systemImage: "checkmark.shield")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    DisclosureGroup("技术详情 · 基线、核验与备份") {
                        VStack(alignment: .leading, spacing: 9) {
                            URLList(label: "当前检出分支", values: [plan.sourceSnapshot.branch ?? "detached HEAD"])
                            URLList(label: "目标本机分支", values: [plan.target.sourceRef])
                            URLList(label: "基线 → 候选", values: [(plan.sourceSnapshot.selectedOID ?? plan.checkpoint.canonicalAnchor) + " → " + (plan.candidateHead ?? "无候选")])
                            URLList(label: "观察远端", values: [plan.target.targetRef + " @ " + plan.remoteHead])
                            Text("应用前复核选中工作区、branch、HEAD、index、config 与远端 ref；保存外部 bundle、index 与 refs 快照。")
                                .font(.caption)
                            Text("备份位置：\(model.rootPath)/checkpoints/<apply-task-id>/")
                                .font(.caption)
                                .textSelection(.enabled)
                            Text(plan.diffStat)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                        }
                        .padding(.top, 8)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("apply-technical")
                }
                .padding(22)
            }
            Divider()
            HStack {
                Button("查看 diff") { model.viewDiff(plan) }
                Spacer()
                Button("取消") { dismiss() }
                Button(isCreatingBranch ? "备份并在源仓库创建分支" : "备份并应用到源文件夹") { model.apply(plan) }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("execute-apply")
                    .disabled(!model.isSyncPlanCurrent(plan) || model.tasks.first { $0.id == plan.id }?.state != .prepared)
            }
            .padding(18)
            .disabled(model.isBusy)
        }
        .frame(width: 1000, height: 790)
    }
}

struct RemoteReview: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    let plan: RemoteEditPlan

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetTitle(title: "Source remote 更新计划 · \(plan.remoteName)", subtitle: "这是独立配置动作；只更新 local remote 的 URL 数组，不执行 push。")
            SurfaceCard(padding: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    URLList(label: "旧 fetch", values: plan.oldFetchURLs)
                    URLList(label: "新 fetch", values: plan.newFetchURLs)
                    Divider()
                    URLList(label: "旧 pushurl", values: plan.oldPushURLs)
                    URLList(label: "新 pushurl", values: plan.newPushURLs, empty: "删除显式 pushurl，采用 fetch URL")
                }
            }
            Text("工作文件、index、HEAD、identity 和其他 remote 配置在执行后核验。若 I/O 失败，计划保留 old/new 数组并进入恢复状态。")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("应用这些源 remote URL 更新") { model.applyRemote(plan) }
                    .buttonStyle(.borderedProminent)
            }
            .disabled(model.isBusy)
        }
        .padding(24)
        .frame(width: 850)
    }
}

struct HostTrustReview: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    let plan: HostTrustPlan

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetTitle(title: "确认 SSH 主机公钥", subtitle: "\(plan.host):\(plan.port) · ssh-keyscan 返回的候选，需要与可信来源的指纹核对。")
            SurfaceCard(padding: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(plan.fingerprints, id: \.self) {
                        Text($0)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
            }
            Text("确认后保存到应用自己的 known_hosts。连接继续使用正常 StrictHostKeyChecking，同时保留系统 known_hosts；本机 ~/.ssh/config 不修改。")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("已核对，信任这些主机公钥") { model.trustHost(plan) }
                    .buttonStyle(.borderedProminent)
            }
            .disabled(model.isBusy)
        }
        .padding(24)
        .frame(width: 850)
    }
}

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var showStorageManagement = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetTitle(title: "设置、映射备份与恢复", subtitle: "macOS 14+ arm64 · 本地状态 · 无 telemetry")
            SurfaceCard(padding: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    Label("Git 与 OpenSSH", systemImage: "terminal")
                        .font(.system(size: 13, weight: .semibold))
                    HStack {
                        Text(model.gitPath)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                        Spacer()
                        Button("选择 Git…") { model.pickGit() }
                    }
                    if let installation = model.gitInstallation {
                        Text(installation.version + " · 命令能力已通过本地临时仓库检测")
                            .font(.caption)
                            .foregroundStyle(.green)
                        Text(installation.verifiedFeatures.joined(separator: " · "))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Text("Git 基线 2.39+；当前应用使用本机 Git。OpenSSH 使用 /usr/bin/ssh。加密凭证优先由 Keychain / ssh-agent 使用。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            SurfaceCard(padding: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    Label("状态与对象目录", systemImage: "externaldrive")
                        .font(.system(size: 13, weight: .semibold))
                    Text(model.rootPath)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                    Text("备份含 SQLite、版本化规则、各目标 commit map / checkpoint、独立 Git 对象库、恢复 bundle 和脱敏日志。私钥仅保存引用，不复制。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("创建完整备份…") { model.exportBackup() }
                        Button("校验并恢复备份…") { model.importBackup() }
                        Spacer()
                        Button("打开状态目录") { NSWorkspace.shared.open(URL(fileURLWithPath: model.rootPath)) }
                    }
                    Text("恢复到新状态目录并切换应用；原状态目录保留。源工作区与真实远端不会因恢复而改变。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            SurfaceCard(padding: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    Label("空间与备份管理", systemImage: "internaldrive")
                        .font(.system(size: 13, weight: .semibold))
                    Text("查看仓库与目标占用、保留最近的成功应用备份、手动固定恢复点，并预览清理或压缩范围。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("打开空间与备份管理…") { showStorageManagement = true }
                        .accessibilityIdentifier("open-storage-management")
                    Text("自动清理默认关闭；所有 map、checkpoint 和历史版本保留。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            if model.isBusy {
                HStack { ProgressView().controlSize(.small); Text(model.activeTitle).font(.caption) }
            }
            HStack {
                Text("本地无上传服务，所有 Git 对象与日志仅保存在本机。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("完成") { dismiss() }
            }
        }
        .padding(24)
        .frame(width: 850)
        .disabled(model.isBusy)
        .sheet(isPresented: $showStorageManagement) { StorageManagementView().environmentObject(model) }
    }
}

struct DiffView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    let text: String

    var body: some View {
        VStack(spacing: 0) {
            SheetTitle(title: "隔离候选 diff", subtitle: "相对于计划基线；使用 Git 内置 diff，禁用 external diff 与 textconv。")
            ScrollView([.horizontal, .vertical]) {
                Text(text.isEmpty ? "没有文件内容差异" : text)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
            }
            .background(Color(nsColor: .textBackgroundColor))
            HStack {
                Spacer()
                Button("关闭") { model.diffText = nil; dismiss() }
            }
            .padding(18)
        }
        .frame(width: 1000, height: 700)
    }
}
