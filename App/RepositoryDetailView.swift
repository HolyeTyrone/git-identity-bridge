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

/// Everything about one repository: workspace hero, identities, source remotes, handoff to the current peer, history.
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
                heroCard
                ErrorLine(text: loadError)
                identityCard
                remotesCard
                if let peer { peerCard(peer) }
                historyCard
                if !groups.isEmpty { groupsCard }
            }
            .frame(maxWidth: 860, alignment: .leading)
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

    private var heroCard: some View {
        let isClean = inspection.map { $0.issues.isEmpty && $0.capabilities.isEmpty } ?? true
        return Card(tone: .hero, padding: 16) {
            HStack(spacing: 12) {
                ToneIconBadge(systemImage: "folder", tone: isClean ? .incoming : .warning, size: 36)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(repository.name).font(.title3.weight(.semibold))
                        if let inspection {
                            BranchChip(name: inspection.snapshot.branch.map(Presentation.branch) ?? "分离 HEAD")
                            if isClean {
                                StatusCapsule(Pill("工作区干净", .success), icon: "checkmark")
                            } else if !inspection.issues.isEmpty {
                                StatusCapsule(Pill("\(inspection.issues.count) 项待处理", .warning), icon: "exclamationmark.triangle")
                            }
                        }
                    }
                    HStack(spacing: 6) {
                        Text(repository.path)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        if let head = inspection?.snapshot.head {
                            Text("· HEAD \(head.prefix(10))").font(.caption.monospaced()).foregroundStyle(.tertiary)
                        }
                    }
                }
                Spacer()
                Button("在 Finder 中打开") { AppActions.open(URL(fileURLWithPath: repository.path)) }.controlSize(.small)
                Button("刷新") { Task { await load() } }.controlSize(.small).accessibilityIdentifier("detail-refresh")
            }

            if let inspection {
                if !inspection.issues.isEmpty || !inspection.capabilities.isEmpty {
                    Divider()
                    ForEach(inspection.issues) { issue in
                        Label(issue.file.map { "\(issue.reason)：\($0)" } ?? issue.reason, systemImage: "exclamationmark.triangle")
                            .font(.callout)
                            .foregroundStyle(.orange)
                    }
                    ForEach(inspection.capabilities, id: \.self) {
                        Label($0, systemImage: "nosign").font(.callout).foregroundStyle(.secondary)
                    }
                }
                DisclosureGroup("技术详情", isExpanded: $showTechnical) {
                    detailGrid([
                        ("Git 目录", repository.gitDirectory, true),
                        ("公共 Git 目录", repository.commonDirectory, true),
                        ("暂存区摘要", inspection.snapshot.indexDigest, true),
                        ("配置摘要", inspection.snapshot.configDigest, true),
                    ])
                    .font(.caption)
                    .padding(.top, 4)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
    }

    private func detailGrid(_ rows: [(String, String, Bool)]) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 6) {
            ForEach(rows, id: \.0) { label, value, monospaced in
                GridRow {
                    Text(label).foregroundStyle(.secondary).frame(minWidth: 112, alignment: .leading)
                    Text(value)
                        .font(monospaced ? .callout.monospaced() : .body)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private var localIdentityText: String {
        guard let author = repository.localAuthor else { return "未设置" }
        if let committer = repository.localCommitter, committer != author { return "\(author.display) · 提交者 \(committer.display)" }
        return author.display
    }

    private var identityCard: some View {
        Card {
            HStack {
                Label("作者身份", systemImage: "person").font(.headline)
                Spacer()
                Button("修改本机默认") { editingIdentity = true }
                    .controlSize(.small)
                    .help("取回还原为本机默认时使用此身份，不修改仓库 git config")
                    .accessibilityIdentifier("detail-local-identity-edit")
            }
            detailGrid([
                ("当前作者", inspection?.author?.display ?? "未设置", false),
                ("当前提交者", inspection?.committer?.display ?? "未设置", false),
                ("本机默认身份", localIdentityText, false),
            ])
            if let sources = inspection?.identitySources, !sources.isEmpty {
                DisclosureGroup("配置来源", isExpanded: $showSources) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(sources, id: \.self) { Text($0).font(.caption.monospaced()).textSelection(.enabled) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }

    private var remotesCard: some View {
        Card {
            HStack {
                Label("源仓库远端", systemImage: "arrow.left.arrow.right").font(.headline)
                Spacer()
                Button("修改…") { editingRemote = true }
                    .controlSize(.small)
                    .disabled(inspection == nil)
                    .help("先预览旧值与新值，确认后才写入")
                    .accessibilityIdentifier("detail-remote-edit")
            }
            let remotes = inspection?.remotes ?? []
            if remotes.isEmpty { Text("没有配置 remote").foregroundStyle(.secondary) }
            ForEach(remotes) { remote in
                VStack(alignment: .leading, spacing: 3) {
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
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }

    private func targets(_ peer: PeerProfile) -> [PublishTarget] { app.library.targets(repositoryID: repository.id, peer: peer) }

    private func peerCard(_ peer: PeerProfile) -> some View {
        Card {
            HStack {
                Label("与 \(peer.name)", systemImage: "laptopcomputer").font(.headline)
                Spacer()
                Button("交接设置…") { app.openHandoffSettings(for: scope) }.controlSize(.small)
            }
            if let status {
                ForEach(status.branches, id: \.targetID) { branch in
                    HStack(spacing: 8) {
                        BranchChip(name: "\(Presentation.branch(branch.sourceRef)) → \(Presentation.branch(branch.targetRef))")
                        StatusCapsule(pill(branch.state, peer: peer.name))
                        Spacer()
                        Text(app.library.checkpoints[branch.targetID].map { "上次同步 \($0.updated.formatted(date: .abbreviated, time: .shortened))" } ?? "尚未同步")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if !status.newRemoteBranches.isEmpty {
                    Text("\(peer.name) 新分支：\(status.newRemoteBranches.map(Presentation.branch).joined(separator: "、"))")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if !status.newLocalBranches.isEmpty {
                    Text("本机新分支：\(status.newLocalBranches.map(Presentation.branch).joined(separator: "、"))")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let error = status.connectionError { Text(Redactor.clean(error)).font(.caption).foregroundStyle(.red) }
            } else if targets(peer).isEmpty {
                Text("未设置交接").foregroundStyle(.secondary)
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
        let maxCount = max(1, (inspection?.history.map(\.count).max() ?? 1))
        return Card {
            HStack {
                Label("历史中的身份", systemImage: "list.bullet").font(.headline)
                if let inspection {
                    StatusCapsule(Pill(fullScanned ? "完整 · \(inspection.commitCount) 提交" : "最近 \(inspection.commitCount) 提交", .neutral))
                }
                Spacer()
                Button("扫描完整历史") { scan() }
                    .controlSize(.small)
                    .disabled(inspection == nil || app.tasks.isBusy)
                    .accessibilityIdentifier("detail-scan-history")
            }
            if let inspection {
                ForEach(inspection.history) { entry in
                    HStack(spacing: 10) {
                        HStack(spacing: 6) {
                            Text(entry.identity.display).font(.callout).lineLimit(1)
                            StatusCapsule(Pill(roleLabel(entry.role), entry.role == "Co-Author" ? .warning : .neutral))
                        }
                        Spacer(minLength: 8)
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.06)).frame(width: 110, height: 6)
                            Capsule()
                                .fill(entry.role == "Co-Author" ? Color.orange : Color.accentColor)
                                .frame(width: max(6, 110 * CGFloat(entry.count) / CGFloat(maxCount)), height: 6)
                        }
                        Text("\(entry.count) 次")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 60, alignment: .trailing)
                    }
                }
            }
            if let scanMessage { Text(scanMessage).foregroundStyle(.secondary).accessibilityIdentifier("detail-scan-message") }
        }
    }

    private func roleLabel(_ role: String) -> String {
        switch role {
        case "Author": "作者"
        case "Committer": "提交者"
        case "Co-Author": "协作者"
        default: role
        }
    }

    private var groupsCard: some View {
        Card {
            Text("未关联的旧版同步配置").font(.headline)
            ForEach(groups) { group in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(group.name).fontWeight(.medium)
                        Text(Redactor.clean(group.url)).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                    StatusCapsule(Pill("\(group.branchCount) 个分支", .neutral))
                    Spacer()
                    Menu("关联到电脑…") {
                        ForEach(app.library.peers) { peer in
                            Button(peer.name) { Task { await app.tasks.perform("关联同步配置") { try await app.library.bind(groupID: group.groupID, to: peer.id) } } }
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
            Button("从列表移除…") { app.confirmRemoveRepository(repository) }
        } label: {
            Label("更多", systemImage: "ellipsis.circle")
        }
        .accessibilityIdentifier("detail-more")
    }
}

/// The repository's local default identity (used when received commits are restored); git config is never touched.
struct LocalDefaultIdentitySheet: View {
    @Environment(AppState.self) private var app
    @Environment(IdentityPresetStore.self) private var presets
    @Environment(\.dismiss) private var dismiss
    let repository: RepositoryRecord
    @State private var author = Identity(name: "", email: "")
    @State private var committer = Identity(name: "", email: "")
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "本机默认身份", systemImage: "person", tone: .incoming, scopePill: repository.name)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
                    GridRow { Text("作者"); IdentityFields(identity: $author, identifier: "detail-author", presets: presets.saved) }
                    GridRow { Text("提交者"); IdentityFields(identity: $committer, identifier: "detail-committer", presets: presets.saved) }
                }
                ErrorLine(text: error)
            }
            .padding(20)
            Divider()
            HStack {
                ShieldNote("不修改仓库 git config")
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(app.tasks.isBusy)
                    .accessibilityIdentifier("detail-identity-save")
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            .background(.bar)
        }
        .frame(width: 540)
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
