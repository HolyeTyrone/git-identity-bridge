import SwiftUI
import GitBridgeCore

struct CenteredPlaceholder: View {
    let title: String
    let symbol: String
    let message: String
    let identifier: String

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 16) {
                Image(systemName: symbol)
                    .font(.system(size: 42, weight: .light))
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(.title2.weight(.semibold))
                    .accessibilityIdentifier(identifier + "-title")
                Text(message)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 440)
            }
            .padding(28)
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .center)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }
}

struct PreviewEndpoint: View {
    let label: String
    let name: String
    let location: String
    let symbol: String
    let color: Color
    var originalRemotes: [RemoteInfo]? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                Image(systemName: symbol)
                    .font(.title3)
                    .foregroundStyle(color)
                    .frame(width: 34, height: 34)
                    .background(color.opacity(0.11), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(label).font(.caption).foregroundStyle(.secondary)
                    Text(name).font(.headline).lineLimit(2)
                }
            }
            Text(location)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let originalRemotes {
                if originalRemotes.isEmpty {
                    Text("没有原 remote，发布地址单独配置").font(.caption2).foregroundStyle(.secondary)
                }
                ForEach(originalRemotes) { remote in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(remote.name + " · 原地址保留").font(.caption.weight(.medium))
                        ForEach(Array(remote.fetchEffective.enumerated()), id: \.offset) { _, url in
                            Text("原 fetch：" + url).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        if remote.pushEffective != remote.fetchEffective {
                            ForEach(Array(remote.pushEffective.enumerated()), id: \.offset) { _, url in
                                Text("原 push：" + url).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(color.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(color.opacity(0.18)))
    }
}

struct RepositoryFlowPreview: View {
    let sourcePath: String
    let targetName: String
    let targetURL: String
    var isImport = false
    var isCreateBranch = false
    var sourceRemotes: [RemoteInfo]? = nil

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            if isImport {
                PreviewEndpoint(label: "从此发布目标取回", name: targetName, location: targetURL, symbol: "network", color: .purple)
            } else {
                PreviewEndpoint(
                    label: "源工作区 · 原地址保留",
                    name: URL(fileURLWithPath: sourcePath).lastPathComponent,
                    location: sourcePath,
                    symbol: "folder",
                    color: .blue,
                    originalRemotes: sourceRemotes
                )
            }
            VStack(spacing: 6) {
                Image(systemName: "arrow.right").font(.title3).foregroundStyle(.secondary)
                Text(isImport ? (isCreateBranch ? "创建分支" : "恢复身份") : "隔离发布")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .frame(width: 56)
            if isImport {
                PreviewEndpoint(
                    label: isCreateBranch ? "确认后在此工作区创建分支" : "预演后接入此工作区",
                    name: URL(fileURLWithPath: sourcePath).lastPathComponent,
                    location: sourcePath,
                    symbol: "folder",
                    color: .blue
                )
            } else {
                PreviewEndpoint(label: "发布副本使用此 URL", name: targetName, location: targetURL, symbol: "network", color: .purple)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct BranchRoutePreview: View {
    let source: String
    let destination: String
    var isImport = false
    var isCreateBranch = false

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "arrow.triangle.branch").foregroundStyle(.secondary)
            Text(isImport ? destination : source).font(.system(.subheadline, design: .monospaced).weight(.medium))
            Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary)
            Text(isImport ? source : destination).font(.system(.subheadline, design: .monospaced).weight(.medium))
            Spacer()
            Text(isImport ? (isCreateBranch ? "远端新分支 → 本机新建分支" : "远端分支 → 本机分支") : "本机分支 → 远端分支")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }
}

struct TargetAuthenticationPreview: View {
    let target: PublishTarget
    var body: some View {
        Label {
            if target.url.hasPrefix("/") || target.url.hasPrefix("file:") {
                Text("本地 bare remote · 无需认证")
            } else if target.url.hasPrefix("http") {
                Text("HTTPS · macOS Keychain 凭证")
            } else if target.ssh.mode == .fixed {
                Text("SSH 固定身份：\(target.ssh.keyPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "agent 公钥")")
            } else {
                Text("SSH · 本机 OpenSSH / ssh-agent profile")
            }
        } icon: {
            Image(systemName: "key")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}

struct PreviewMetric: View {
    let value: Int
    let label: String
    let symbol: String
    var color: Color = .blue

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: symbol).foregroundStyle(color)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(value)").font(.title3.weight(.semibold)).monospacedDigit()
                Text(label).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(color.opacity(0.14), lineWidth: 1))
    }
}

struct IdentityPreviewPanel: View {
    let rows: [IdentityChangePreview]?
    var isImport = false
    var emptyMessage = "没有需要改写的身份。"

    var body: some View {
        SubtlePanel(padding: 12) {
            VStack(alignment: .leading, spacing: 12) {
                Label(isImport ? "新增提交的身份恢复" : "姓名与邮箱如何发布", systemImage: "person.2")
                    .font(.system(size: 13.5, weight: .semibold))

                if let rows {
                    if rows.isEmpty {
                        Text(emptyMessage).font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(IdentityRole.allCases, id: \.self) { role in
                        let values = rows.filter { $0.role == role }
                        if !values.isEmpty {
                            HStack {
                                Label(
                                    role.label,
                                    systemImage: role == .coAuthor ? "person.2" : (role == .author ? "person.crop.circle" : "person.crop.circle.badge.checkmark")
                                )
                                .font(.subheadline.weight(.semibold))
                                Spacer()
                                Text(isImport ? "远端身份 → 本机导入身份" : "源历史身份 → 发布身份")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if role == .coAuthor {
                                Text(isImport
                                     ? "只处理远端新增提交的协作署名；已同步历史使用保存的映射。"
                                     : "以下为实际发布署名。已同步对象复用原映射；改写已有远端署名需历史迁移。")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(values.prefix(12)) { row in IdentityChangePreviewRow(row: row) }
                            if values.count > 12 {
                                DisclosureGroup("其余 \(values.count - 12) 项 \(role.label) 身份") {
                                    ForEach(Array(values.dropFirst(12))) { row in IdentityChangePreviewRow(row: row) }
                                }
                                .font(.caption)
                            }
                        }
                    }
                } else {
                    Label("旧版计划没有保存逐身份预览，请重新生成计划。", systemImage: "arrow.clockwise")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct IdentityChangePreviewRow: View {
    let row: IdentityChangePreview

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(row.from?.name ?? "无协作者署名").font(.subheadline.weight(.medium))
                if let email = row.from?.email, !email.isEmpty {
                    Text(email).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(spacing: 4) {
                Image(systemName: row.to == nil ? "minus.circle" : (row.changed ? "arrow.right" : "equal"))
                    .foregroundStyle(row.to == nil ? Color.orange : (row.changed ? Color.accentColor : .secondary))
                Text("\(row.commitCount) 个提交").font(.caption2).foregroundStyle(.secondary)
            }
            .frame(width: 72)

            VStack(alignment: .leading, spacing: 3) {
                if let identity = row.to {
                    Text(identity.name).font(.subheadline.weight(.medium))
                    if !identity.email.isEmpty {
                        Text(identity.email).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                    }
                } else {
                    Label("移除协作者署名", systemImage: "person.crop.circle.badge.minus")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.orange)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if !row.changed {
                Text("保留").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .textSelection(.enabled)
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityIdentifier("identity-preview-\(row.role.rawValue)-\(row.id)")
    }
}

struct FileChangesPanel: View {
    let title: String
    let changes: [FileChangePreview]?
    var emptyMessage = "没有文件内容变化。"

    var body: some View {
        SubtlePanel(padding: 12) {
            VStack(alignment: .leading, spacing: 10) {
                Label(title, systemImage: "doc.on.doc")
                    .font(.system(size: 13.5, weight: .semibold))

                if let changes {
                    if changes.isEmpty {
                        Text(emptyMessage).font(.caption).foregroundStyle(.secondary)
                    } else {
                        HStack(spacing: 14) {
                            ForEach([FileChangeKind.added, .modified, .deleted, .renamed, .copied, .typeChanged], id: \.self) { kind in
                                let count = changes.filter { $0.kind == kind }.count
                                if count > 0 {
                                    Label("\(kind.label) \(count)", systemImage: symbol(kind))
                                        .font(.caption)
                                        .foregroundStyle(color(kind))
                                }
                            }
                            Spacer()
                        }
                        ForEach(changes.prefix(8)) { change in fileRow(change) }
                        if changes.count > 8 {
                            DisclosureGroup("查看其余 \(changes.count - 8) 个文件") {
                                ScrollView {
                                    VStack(alignment: .leading, spacing: 8) {
                                        ForEach(Array(changes.dropFirst(8))) { change in fileRow(change) }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .frame(maxHeight: 230)
                            }
                            .font(.caption)
                        }
                    }
                } else {
                    Text("重新分析可查看新增、修改、删除与重命名文件。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func fileRow(_ change: FileChangePreview) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: symbol(change.kind)).foregroundStyle(color(change.kind)).frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                Text(change.path).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                if let previous = change.previousPath {
                    Text("原路径：\(previous)").font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            Spacer()
            Text(change.kind.label).font(.caption2).foregroundStyle(color(change.kind))
        }
    }

    private func symbol(_ kind: FileChangeKind) -> String {
        switch kind {
        case .added: "doc.badge.plus"
        case .deleted: "doc.badge.minus"
        case .renamed: "arrow.uturn.right"
        case .copied: "doc.on.doc"
        case .modified, .typeChanged: "pencil.line"
        }
    }

    private func color(_ kind: FileChangeKind) -> Color {
        switch kind {
        case .added, .copied: .green
        case .deleted: .red
        case .modified, .typeChanged: .orange
        case .renamed: .blue
        }
    }
}

struct RemoteCommitsPanel: View {
    let commits: [CommitPreview]?
    let total: Int

    var body: some View {
        if total > 0 {
            SubtlePanel(padding: 12) {
                VStack(alignment: .leading, spacing: 10) {
                    Label("远端新增 \(total) 个提交", systemImage: "arrow.down.circle")
                        .font(.system(size: 13.5, weight: .semibold))

                    if let commits {
                        ForEach(commits) { commit in
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: "plus.circle.fill")
                                    .foregroundStyle(.purple)
                                    .padding(.top, 2)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(commit.title).font(.subheadline.weight(.medium)).textSelection(.enabled)
                                    Text("\(commit.author.name) · \(commit.author.email)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                    ForEach(Array(Set(commit.coAuthors ?? [])).sorted { $0.display < $1.display }, id: \.self) { identity in
                                        Label("协作者：\(identity.name) · \(identity.email)", systemImage: "person.2")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                    }
                                }
                                Spacer()
                                Text(Date(timeIntervalSince1970: Double(commit.timestamp)), style: .date)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if total > commits.count {
                            Text("展示前 \(commits.count) 条新增提交，完整内容可通过 diff 查看。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text("重新分析可查看新增提交的标题与作者。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

struct SyncVisualPreview: View {
    let plan: SyncPlan

    var body: some View {
        let isCreatingBranch = plan.outcome == .createBranch
        VStack(alignment: .leading, spacing: 14) {
            RepositoryFlowPreview(
                sourcePath: plan.sourceSnapshot.path,
                targetName: plan.target.name,
                targetURL: plan.target.url,
                isImport: true,
                isCreateBranch: isCreatingBranch
            )
            BranchRoutePreview(
                source: plan.target.sourceBranch,
                destination: plan.target.targetBranch,
                isImport: true,
                isCreateBranch: isCreatingBranch
            )
            TargetAuthenticationPreview(target: plan.target)
            HStack(spacing: 10) {
                PreviewMetric(value: plan.localNewCommits, label: isCreatingBranch ? "本机同名分支提交" : "本机新增提交", symbol: "desktopcomputer", color: .blue)
                PreviewMetric(value: plan.remoteNewCommits, label: "远端新增提交", symbol: "network", color: .purple)
                PreviewMetric(value: plan.changedFiles.count, label: "预演比较的文件", symbol: "doc.on.doc", color: .orange)
            }
            RemoteCommitsPanel(commits: plan.restore.commitPreviews, total: plan.remoteNewCommits)
            FileChangesPanel(title: "远端从分叉/同步基线后新增了什么", changes: plan.remoteChanges)
            if plan.localNewCommits > 0 {
                FileChangesPanel(title: "本机从上次同步后的文件变化", changes: plan.localChanges)
            }
            IdentityPreviewPanel(rows: plan.restore.identityPreview, isImport: true, emptyMessage: "没有新增提交需要恢复身份，已知历史直接复用原映射。")
            Label("为什么恢复身份？", systemImage: "questionmark.circle").font(.subheadline.weight(.semibold))
            Text("新增提交按此目标的导入规则设置 Author、Committer，并保留、映射或移除 Co-Author 协作者署名；上方展示实际恢复结果。既有提交通过 commit map 接回原历史；远端原提交保持原样。这样其他电脑的新增内容或新分支可以与本机历史继续合并和发布。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
