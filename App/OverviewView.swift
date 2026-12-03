import SwiftUI
import GitBridgeCore
import GitBridgeWorkflow

/// The scope overview: bridge posture strip, repository table against the selected peer, two daily actions.
struct OverviewView: View {
    @Environment(AppState.self) private var app
    let scope: HandoffScope
    @State private var recent: [RecentHandoff] = []
    @State private var clicked: UUID?

    struct Row: Identifiable {
        var repository: RepositoryRecord
        var status: RepositoryHandoffStatus?
        var id: UUID { repository.id }
        var pending: Bool {
            guard let status else { return false }
            return status.hasIncoming || status.hasOutgoing || !status.issues.isEmpty || status.connectionError != nil
        }
    }

    private var peerID: UUID? { app.peerID(for: scope) }
    private var peer: PeerProfile? { app.library.peers.first { $0.id == peerID } }
    private var peerName: String { peer?.name ?? "另一台电脑" }
    private var status: HandoffStatus? { peerID.flatMap { app.library.status(scope, peerID: $0) } }
    private var repositories: [RepositoryRecord] { app.library.repositories(in: scope) }
    private var title: String {
        switch scope {
        case .project(let id): app.library.projects.first { $0.id == id }?.name ?? "项目"
        case .repository(let id): app.library.repositories.first { $0.id == id }?.name ?? "仓库"
        }
    }
    private var rows: [Row] {
        repositories.map { repository in Row(repository: repository, status: status?.repositories.first { $0.repositoryID == repository.id }) }
            .sorted { $0.pending != $1.pending ? $0.pending : $0.repository.name.localizedStandardCompare($1.repository.name) == .orderedAscending }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                banner
                if let peer { bridgeStrip(peer) }
                tableContainer
            }
            .padding(.horizontal, 18).padding(.vertical, 14)
            Divider()
            recentStrip
        }
        .navigationTitle(title)
        .toolbar { toolbar }
        .task(id: "\(scope.key)|\(peerID?.uuidString ?? "")") { await check() }
        .onChange(of: app.library.configurationChanged) {
            if let peerID, app.handoff.isStale(scope, peerID: peerID) { Task { await check() } }
        }
        .onChange(of: status?.checkedAt) {
            Task { await refreshRecent() }
        }
        .onChange(of: clicked) {
            guard let id = clicked, let repository = repositories.first(where: { $0.id == id }) else { return }
            clicked = nil
            app.showDetail(repository)
        }
    }

    private func check() async {
        guard let peerID else { return }
        await app.handoff.check(scope, peerID: peerID)
        await refreshRecent()
    }

    private func refreshRecent() async {
        guard let peerID else { recent = []; return }
        recent = await app.handoff.recent(scope, peerID: peerID)
    }

    private var isCheckingCurrent: Bool {
        guard let peerID else { return false }
        return app.handoff.isChecking(scope, peerID: peerID)
    }

    // MARK: Toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if app.library.peers.isEmpty {
                Button("添加电脑") { app.sheet = .addPeer(then: scope, thenSend: true) }.accessibilityIdentifier("toolbar-add-peer")
            } else {
                peerMenu
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Button(checkLabel(at: context.date)) { Task { await check() } }
                        .disabled(isCheckingCurrent)
                        .help("重新检查")
                        .accessibilityIdentifier("recheck-button")
                }
                Button { app.openHandoffSettings(for: scope) } label: { Image(systemName: "slider.horizontal.3") }
                    .help("交接设置")
                    .accessibilityIdentifier("handoff-settings-button")
                let incoming = status?.incomingCount ?? 0, outgoing = status?.outgoingCount ?? 0
                Button("交给 \(peerName)") { app.startSend() }
                    .prominent(incoming == 0 && outgoing > 0)
                    .disabled(app.tasks.isBusy)
                    .accessibilityIdentifier("send-button")
                Button(incoming > 0 ? "从 \(peerName) 取回 · \(incoming)" : "从 \(peerName) 取回") { app.startReceive() }
                    .prominent(incoming > 0)
                    .disabled(app.tasks.isBusy)
                    .accessibilityIdentifier("receive-button")
            }
            moreMenu
        }
    }

    private func checkLabel(at now: Date) -> String {
        if isCheckingCurrent { return "检查中…" }
        return status?.checkedAt.checkedText(relativeTo: now) ?? "检查状态"
    }

    private var peerMenu: some View {
        Menu {
            ForEach(app.library.peers) { candidate in
                Button { app.setPeer(candidate.id, for: scope) } label: {
                    if candidate.id == peerID { Label(candidate.name, systemImage: "checkmark") } else { Text(candidate.name) }
                }
            }
            Divider()
            Button("添加电脑…") { app.sheet = .addPeer(then: scope, thenSend: false) }
        } label: {
            Label(peerName, systemImage: "laptopcomputer")
        }
        .help("交接对象")
        .accessibilityIdentifier("peer-picker")
    }

    private var moreMenu: some View {
        Menu {
            Button("重新检查") { Task { await check() } }
            Button("添加仓库…") { app.addRepositories(AppActions.chooseFolders(), to: app.currentProjectID) }
            if case .project(let id) = scope { Button("编辑项目…") { app.sheet = .editProject(id) } }
            Button("在 Finder 中打开全部仓库") { for repository in repositories { AppActions.open(URL(fileURLWithPath: repository.path)) } }
            Button("交接设置…") { app.openHandoffSettings(for: scope) }
            Button("交接记录") { app.selection = .tasks }
            if case .project(let id) = scope {
                Divider()
                Button("移除项目分组…") { app.confirmRemoveProject(id) }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityIdentifier("overview-more")
    }

    // MARK: Bridge Posture Strip

    private func bridgeStrip(_ peer: PeerProfile) -> some View {
        let incoming = status?.incomingCount ?? 0
        let outgoing = status?.outgoingCount ?? 0
        let dirtyCount = rows.filter { !($0.status?.issues.isEmpty ?? true) }.count
        let cleanCount = max(0, rows.count - dirtyCount)
        let synced = status != nil && incoming == 0 && outgoing == 0 && rows.allSatisfy { $0.status?.connectionError == nil && $0.status?.groupID != nil }
        let sampleTarget = repositories.compactMap { app.library.targets(repositoryID: $0.id, peer: peer).first(where: \.enabled) }.first
        let authText = sampleTarget.map { Presentation.authSummary(url: $0.url, ssh: $0.ssh) } ?? "未设置交接"
        let hasConnectionError = rows.contains { $0.status?.connectionError != nil }

        return HStack(spacing: 16) {
            HStack(spacing: 11) {
                ToneIconBadge(systemImage: "desktopcomputer", tone: .neutral, size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("本机工作区").font(.callout.weight(.semibold))
                        StatusCapsule(Pill("\(repositories.count) 个仓库", .neutral))
                    }
                    Text(dirtyCount > 0 ? "\(cleanCount) 个干净 · \(dirtyCount) 个待处理" : "全部干净")
                        .font(.caption)
                        .foregroundStyle(dirtyCount > 0 ? Color.orange : Color.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 7) {
                Rectangle()
                    .fill(incoming > 0 ? Color.blue : (synced ? Color.green : Color.primary.opacity(0.14)))
                    .frame(width: 20, height: 1.5)
                if isCheckingCurrent {
                    ProgressView().controlSize(.small)
                    Text("检查中…").font(.caption).foregroundStyle(.secondary)
                } else if incoming > 0 || outgoing > 0 {
                    if incoming > 0 { StatusCapsule(Pill("\(incoming) 待取回", .incoming), icon: "arrow.down") }
                    if outgoing > 0 { StatusCapsule(Pill("\(outgoing) 待交出", .outgoing), icon: "arrow.up") }
                } else if synced {
                    StatusCapsule(Pill("已双向同步", .success), icon: "checkmark")
                } else {
                    StatusCapsule(Pill("待配置", .neutral))
                }
                Rectangle()
                    .fill(outgoing > 0 ? Color.orange : (synced ? Color.green : Color.primary.opacity(0.14)))
                    .frame(width: 20, height: 1.5)
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75))

            HStack(spacing: 11) {
                VStack(alignment: .trailing, spacing: 2) {
                    HStack(spacing: 6) {
                        StatusDot(color: hasConnectionError ? .red : (sampleTarget != nil ? .green : .secondary))
                        Text(peer.name).font(.callout.weight(.semibold))
                    }
                    HStack(spacing: 6) {
                        Text(authText).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                        Button("设置") { app.openHandoffSettings(for: scope) }.buttonStyle(.link).font(.caption)
                    }
                }
                ToneIconBadge(systemImage: "laptopcomputer", tone: .incoming, size: 34)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 15).padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: synced
                            ? [Color.green.opacity(0.06), Color(nsColor: .controlBackgroundColor), Color.blue.opacity(0.04)]
                            : [Color.blue.opacity(0.055), Color(nsColor: .controlBackgroundColor), Color.orange.opacity(0.045)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75)
        )
        .shadow(color: Color.black.opacity(0.04), radius: 2, y: 1)
    }

    // MARK: Content

    @ViewBuilder private var banner: some View {
        let ids = Set(repositories.map(\.id))
        let attention = app.tasks.needsAttention.filter { ids.contains($0.repositoryID) }
        if !attention.isEmpty {
            let names = Set(attention.map(\.repositoryID)).compactMap { id in repositories.first { $0.id == id }?.name }.sorted()
            Card(tone: .warning, padding: 10) {
                HStack(spacing: 9) {
                    ToneIconBadge(systemImage: "exclamationmark.triangle", tone: .warning, size: 24)
                    Text("\(names.joined(separator: "、")) 有 \(attention.count) 个任务需要处理")
                        .font(.callout)
                    Spacer()
                    Button("去处理") { app.selection = .tasks }.controlSize(.small)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("attention-banner")
        }
    }

    private var tableContainer: some View {
        Table(rows, selection: $clicked) {
            TableColumn("仓库") { row in
                let dirty = !(row.status?.issues.isEmpty ?? true)
                HStack(spacing: 8) {
                    ToneIconBadge(systemImage: "folder", tone: dirty ? .warning : .incoming, size: 22)
                    Text(row.repository.name).font(.body.weight(.medium)).lineLimit(1)
                }
                .accessibilityIdentifier("repo-row-\(row.repository.name)")
            }
            .width(min: 150, ideal: 210)

            TableColumn("本机") { row in
                localCell(row.status)
            }
            .width(min: 130, ideal: 175)

            TableColumn(peerName) { row in
                HStack(spacing: 5) {
                    ForEach(Presentation.peer(row.status, peerName: peerName).prefix(3), id: \.self) { pill in
                        StatusCapsule(pill, icon: peerPillIcon(pill))
                    }
                }
            }
            .width(min: 180, ideal: 310)

            TableColumn("作者") { row in
                let binding = peer?.binding(for: row.repository.id)
                let target = peer.flatMap { app.library.targets(repositoryID: row.repository.id, peer: $0).first(where: \.enabled) }
                let parts = Presentation.authorParts(local: row.repository.localAuthor, target: target)
                IdentityPairChip(local: parts.local, peer: parts.peer, isOverride: binding?.identityFollowsDefault == false)
            }
            .width(min: 140, ideal: 210)

            TableColumn("") { _ in Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary) }
                .width(16)
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            if let id = ids.first, let repository = repositories.first(where: { $0.id == id }) { RepositoryMenu(repository: repository) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75)
        )
    }

    @ViewBuilder private func localCell(_ status: RepositoryHandoffStatus?) -> some View {
        if let status {
            HStack(spacing: 6) {
                BranchChip(name: status.currentBranch.map(Presentation.branch) ?? "分离 HEAD")
                if status.issues.isEmpty {
                    StatusDot(color: .green).help("工作区干净")
                } else {
                    StatusDot(color: .orange)
                    StatusCapsule(Presentation.local(status))
                }
            }
        } else {
            Text("—").foregroundStyle(.secondary)
        }
    }

    private func peerPillIcon(_ pill: Pill) -> String? {
        if pill.text == "已同步" { return "checkmark" }
        if pill.text.hasPrefix("需合并") { return "arrow.triangle.merge" }
        if pill.text == "连接失败" { return "exclamationmark.triangle" }
        return nil
    }

    private var recentStrip: some View {
        HStack(spacing: 10) {
            Text("最近交接").font(.callout.weight(.semibold))
            if recent.isEmpty {
                Text("暂无交接记录").foregroundStyle(.secondary)
            } else {
                ForEach(recent) { item in
                    HStack(spacing: 5) {
                        Image(systemName: item.incoming ? "arrow.down.circle.fill" : "arrow.up.circle.fill")
                            .foregroundStyle(item.incoming ? Color.blue : Color.orange)
                            .font(.caption)
                        Text("\(item.date.formatted(date: .abbreviated, time: .shortened)) · \(item.incoming ? "取回" : "交出") \(item.repositoryCount) 个仓库")
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 9).padding(.vertical, 3.5)
                    .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
                }
            }
            Spacer()
            Button("全部") { app.selection = .tasks }.buttonStyle(.link)
        }
        .font(.callout)
        .padding(.horizontal, 18).padding(.vertical, 10)
        .background(.bar)
    }
}
