import SwiftUI
import GitBridgeCore
import GitBridgeWorkflow

struct RepositoryDetailHost: View {
    @Environment(AppState.self) private var app
    let repositoryID: UUID

    var body: some View {
        if let repository = app.library.repositories.first(where: { $0.id == repositoryID }) {
            RepositoryDetailView(repository: repository).id(repositoryID)
        } else {
            ContentUnavailableView("仓库已移除", systemImage: "folder.badge.minus")
                .toolbar {
                    ToolbarItem(placement: .navigation) {
                        Button { app.detailRepositoryID = nil } label: { Label("返回", systemImage: "chevron.backward") }
                            .accessibilityIdentifier("detail-back")
                    }
                }
        }
    }
}

/// Everything about one repository: workspace, identities, source remotes, handoff to the current peer, history.
struct RepositoryDetailView: View {
    @Environment(AppState.self) private var app
    let repository: RepositoryRecord
    @State private var editingIdentity = false
    @State private var editingRemote = false
    @State private var showTechnical = false
    @State private var showSources = false
    @State private var showEffective = false
    @State private var loadError: String?
    @State private var scanMessage: String?
    @State private var fullScanned = false

    private var inspection: RepositoryInspection? { app.library.inspections[repository.id] }
    private var scope: HandoffScope { app.library.scope(of: repository.id) }
    private var peer: PeerProfile? { app.peerID(for: scope).flatMap { id in app.library.peers.first { $0.id == id } } }
    private var status: RepositoryHandoffStatus? {
        guard let peer else { return nil }
        return app.library.status(scope, peerID: peer.id)?.repositories.first { $0.repositoryID == repository.id }
    }
    private var groups: [LegacyTargetGroup] { app.library.unboundGroups.filter { $0.repositoryID == repository.id } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(repository.name).font(.title2.weight(.semibold))
                    Text(repository.path).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                }
                ErrorLine(text: loadError)
                workspaceCard
                identityCard
                remotesCard
                if let peer { peerCard(peer) }
                historyCard
                if !groups.isEmpty { groupsCard }
            }
            .padding(20)
        }
        .navigationTitle(repository.name)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button { app.detailRepositoryID = nil } label: { Label("返回", systemImage: "chevron.backward") }
                    .accessibilityIdentifier("detail-back")
            }
            ToolbarItem { moreMenu }
        }
        .task { await load() }
        .sheet(isPresented: $editingIdentity) { LocalDefaultIdentitySheet(repository: repository) }
        .sheet(isPresented: $editingRemote) { RemoteEditSheet(repositoryID: repository.id, remotes: inspection?.remotes ?? []) }
    }

    /// Read-only inspection (recent 1000 commits); runs outside the write slot.
    private func load() async {
        do { try await app.library.inspect(repository.id); loadError = nil }
        catch { loadError = Redactor.clean(error.localizedDescription) }
    }

    private func scan() {
        scanMessage = nil
        let id = repository.id
        Task {
            let ok = await app.tasks.perform("扫描完整历史") { try await app.library.inspect(id, full: true, progress: app.tasks.progressSink) }
            if ok { fullScanned = true } else { scanMessage = app.tasks.lastError }
        }
    }

    // MARK: Cards

    private var workspaceCard: some View {
        Card {
            HStack {
                Text("工作区").font(.headline)
                Spacer()
                Button("在 Finder 中打开") { AppActions.open(URL(fileURLWithPath: repository.path)) }
                Button("刷新") { Task { await load() } }.accessibilityIdentifier("detail-refresh")
            }
            if let inspection {
                LabeledContent("位置", value: repository.path)
                LabeledContent("当前分支", value: inspection.snapshot.branch.map(Presentation.branch) ?? "（分离 HEAD）")
                LabeledContent("HEAD", value: inspection.snapshot.head.map { String($0.prefix(10)) } ?? "—")
                ForEach(inspection.issues) { issue in
                    Label(issue.file.map { "\(issue.reason)：\($0)" } ?? issue.reason, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                ForEach(inspection.capabilities, id: \.self) { Label($0, systemImage: "nosign").foregroundStyle(.secondary) }
                if inspection.issues.isEmpty && inspection.capabilities.isEmpty {
                    Label("工作区干净", systemImage: "checkmark.circle").foregroundStyle(.green)
                }
                DisclosureGroup("技术详情", isExpanded: $showTechnical) {
                    VStack(alignment: .leading, spacing: 4) {
                        LabeledContent("gitDirectory", value: repository.gitDirectory)
                        LabeledContent("commonDirectory", value: repository.commonDirectory)
                        LabeledContent("index digest", value: inspection.snapshot.indexDigest)
                        LabeledContent("config digest", value: inspection.snapshot.configDigest)
                    }
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
    }

    private var localIdentityText: String {
        guard let author = repository.localAuthor else { return "未设置（使用生效的 Author）" }
        if let committer = repository.localCommitter, committer != author { return "\(author.display) · 提交者 \(committer.display)" }
        return author.display
    }

    private var identityCard: some View {
        Card {
            Text("作者身份").font(.headline)
            LabeledContent("生效的 Author", value: inspection?.author?.display ?? "未设置")
            LabeledContent("生效的 Committer", value: inspection?.committer?.display ?? "未设置")
            if let sources = inspection?.identitySources, !sources.isEmpty {
                DisclosureGroup("来源", isExpanded: $showSources) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(sources, id: \.self) { Text($0).font(.caption.monospaced()).textSelection(.enabled) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            HStack(spacing: 8) {
                Text("本机默认身份：\(localIdentityText)")
                Button("修改") { editingIdentity = true }.accessibilityIdentifier("detail-local-identity-edit")
            }
            Text("取回时「还原为本机默认」使用这个身份；不会修改仓库的 git config。").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var remotesCard: some View {
        Card {
            HStack {
                Text("源仓库远端").font(.headline)
                Spacer()
                Button("修改…") { editingRemote = true }.disabled(inspection == nil).accessibilityIdentifier("detail-remote-edit")
            }
            let remotes = inspection?.remotes ?? []
            if remotes.isEmpty { Text("没有配置 remote").foregroundStyle(.secondary) }
            ForEach(remotes) { remote in
                VStack(alignment: .leading, spacing: 2) {
                    Text(remote.name).font(.body.monospaced().weight(.semibold))
                    ForEach(remote.fetchConfigured, id: \.self) { Text("fetch  \(Redactor.clean($0))").font(.caption.monospaced()).textSelection(.enabled) }
                    ForEach(remote.pushConfigured, id: \.self) { Text("push   \(Redactor.clean($0))").font(.caption.monospaced()).textSelection(.enabled) }
                }
            }
            if !remotes.isEmpty {
                DisclosureGroup("生效地址", isExpanded: $showEffective) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(remotes) { remote in
                            ForEach(remote.fetchEffective, id: \.self) { Text("\(remote.name) fetch  \(Redactor.clean($0))").font(.caption.monospaced()) }
                            ForEach(remote.pushEffective, id: \.self) { Text("\(remote.name) push   \(Redactor.clean($0))").font(.caption.monospaced()) }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Text("修改 remote 是独立操作：先预览旧值和新值，确认后才写入。").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func targets(_ peer: PeerProfile) -> [PublishTarget] { app.library.targets(repositoryID: repository.id, peer: peer) }

    private func peerCard(_ peer: PeerProfile) -> some View {
        Card {
            Text("与 \(peer.name)").font(.headline)
            if let status {
                ForEach(status.branches, id: \.targetID) { branch in
                    HStack(spacing: 8) {
                        Text("\(Presentation.branch(branch.sourceRef)) → \(Presentation.branch(branch.targetRef))").font(.body.monospaced())
                        StatusCapsule(pill(branch.state, peer: peer.name))
                        Spacer()
                        Text(app.library.checkpoints[branch.targetID].map { "上次同步 \($0.updated.formatted(date: .abbreviated, time: .shortened))" } ?? "尚未同步")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if !status.newRemoteBranches.isEmpty {
                    Text("\(peer.name) 上的新分支：\(status.newRemoteBranches.map(Presentation.branch).joined(separator: "、"))").foregroundStyle(.secondary)
                }
                if !status.newLocalBranches.isEmpty {
                    Text("本机新分支：\(status.newLocalBranches.map(Presentation.branch).joined(separator: "、"))").foregroundStyle(.secondary)
                }
                if let error = status.connectionError { Text(Redactor.clean(error)).font(.caption).foregroundStyle(.red) }
            } else if targets(peer).isEmpty {
                HStack {
                    Text("未设置交接").foregroundStyle(.secondary)
                    Button("交接设置…") { app.openHandoffSettings(for: scope) }
                }
            } else {
                Text("尚未检查").foregroundStyle(.secondary)
            }
            ForEach(Array(Set(targets(peer).map(\.url))).sorted(), id: \.self) { url in
                Text(Redactor.clean(url)).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }

    private func pill(_ state: BranchHandoffState, peer: String) -> Pill {
        switch state {
        case .synced: Pill("已同步", .success)
        case .remoteAhead(let count): Pill("↓ \(count) 个新提交", .incoming)
        case .localAhead(let count): Pill("↑ \(count) 个待交出", .outgoing)
        case .diverged(let remote, let local): Pill("需合并 · \(peer) \(remote) / 本机 \(local)", .warning)
        case .notPublished: Pill("未交给过 \(peer)", .neutral)
        case .remoteRewritten: Pill("远端历史已变化", .danger)
        case .localRewritten: Pill("本机历史不连续", .danger)
        case .remoteDeleted: Pill("\(peer) 上已删除", .warning)
        case .localDeleted: Pill("本机已删除", .warning)
        case .error: Pill("检查失败", .danger)
        }
    }

    private var historyCard: some View {
        Card {
            HStack {
                Text("历史中的身份").font(.headline)
                Spacer()
                Button("扫描完整历史") { scan() }
                    .disabled(inspection == nil || app.tasks.isBusy)
                    .accessibilityIdentifier("detail-scan-history")
            }
            if let inspection {
                Text(fullScanned ? "完整历史 · \(inspection.commitCount) 个提交" : "最近 \(inspection.commitCount) 个提交（默认最多统计 1000 个）")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(inspection.history) { entry in
                    HStack {
                        Text(entry.identity.display)
                        Text(entry.role).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text("\(entry.count) 个提交").foregroundStyle(.secondary)
                    }
                }
            }
            if let scanMessage { Text(scanMessage).foregroundStyle(.secondary).accessibilityIdentifier("detail-scan-message") }
        }
    }

    private var groupsCard: some View {
        Card {
            Text("未归类的发布目标").font(.headline)
            ForEach(groups) { group in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(group.name)
                        Text(Redactor.clean(group.url)).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                    Text("\(group.branchCount) 个分支").foregroundStyle(.secondary)
                    Spacer()
                    Menu("归类到电脑…") {
                        ForEach(app.library.peers) { peer in
                            Button(peer.name) { Task { await app.tasks.perform("归类发布目标") { try await app.library.bind(groupID: group.groupID, to: peer.id) } } }
                        }
                        Divider()
                        Button("用这一组新建电脑") { Task { await app.tasks.perform("新建电脑") { _ = try await app.library.createPeer(from: group) } } }
                    }
                    .fixedSize()
                    .accessibilityIdentifier("detail-group-\(group.name)")
                }
            }
        }
    }

    private var moreMenu: some View {
        Menu {
            Button("扫描完整历史") { scan() }.disabled(inspection == nil || app.tasks.isBusy)
            Button("交接设置…") { app.openHandoffSettings(for: scope) }
            if let peer {
                let enabled = targets(peer).filter(\.enabled)
                Button("覆盖 \(peer.name) 上的历史…") { app.startSend(replacing: Set(enabled.map(\.id))) }.disabled(enabled.isEmpty)
            }
            Menu("移到项目") {
                ForEach(app.library.projects) { project in
                    Button(project.name) { app.move(repository.id, to: project.id) }.disabled(app.library.memberships[repository.id] == project.id)
                }
                Divider()
                Button("未分组") { app.move(repository.id, to: nil) }.disabled(app.library.memberships[repository.id] == nil)
            }
            Button("重新定位…") { app.relocate(repository) }
            Divider()
            Button("移除管理记录…") { app.confirmRemoveRepository(repository) }
        } label: {
            Label("更多", systemImage: "ellipsis.circle")
        }
        .accessibilityIdentifier("detail-more")
    }
}

/// The repository's local default identity (used when received commits are restored); git config is never touched.
struct LocalDefaultIdentitySheet: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    let repository: RepositoryRecord
    @State private var author = Identity(name: "", email: "")
    @State private var committer = Identity(name: "", email: "")
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("本机默认身份 · \(repository.name)").font(.title3.weight(.semibold))
            Text("取回时「还原为本机默认」的提交使用这个身份。").font(.callout).foregroundStyle(.secondary)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow { Text("作者"); IdentityFields(identity: $author, identifier: "detail-author") }
                GridRow { Text("提交者"); IdentityFields(identity: $committer, identifier: "detail-committer") }
            }
            ErrorLine(text: error)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") { save() }.keyboardShortcut(.defaultAction).disabled(app.tasks.isBusy).accessibilityIdentifier("detail-identity-save")
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear {
            let inspection = app.library.inspections[repository.id]
            author = repository.localAuthor ?? inspection?.author ?? author
            committer = repository.localCommitter ?? repository.localAuthor ?? inspection?.committer ?? author
        }
    }

    private func save() {
        do { try author.validate(); try committer.validate() } catch { self.error = Redactor.clean(error.localizedDescription); return }
        var draft = repository
        draft.localAuthor = author
        draft.localCommitter = committer
        let record = draft
        Task {
            if await app.tasks.perform("保存本机身份", { try await app.library.saveRepository(record) }) {
                dismiss()
            } else {
                error = app.tasks.lastError
                app.tasks.clearError()
            }
        }
    }
}
