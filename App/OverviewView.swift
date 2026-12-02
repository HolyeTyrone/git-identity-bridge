import SwiftUI
import GitBridgeCore
import GitBridgeWorkflow

/// The scope overview: one table of repositories against the selected peer, two daily actions.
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
            banner
            table
            Divider()
            recentStrip
        }
        .navigationTitle(title)
        .toolbar { toolbar }
        .task(id: "\(scope.key)|\(peerID?.uuidString ?? "")") { await check() }
        .onChange(of: app.library.configurationChanged) {
            if let peerID, app.handoff.isStale(scope, peerID: peerID) { Task { await check() } }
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
        recent = await app.handoff.recent(scope, peerID: peerID)
    }

    // MARK: Toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if app.library.peers.isEmpty {
                Button("添加电脑") { app.sheet = .addPeer(then: scope) }.accessibilityIdentifier("toolbar-add-peer")
            } else {
                peerMenu
                Button(checkLabel) { Task { await check() } }
                    .disabled(app.handoff.checking.contains(scope))
                    .help("重新检查（⌘R）")
                    .accessibilityIdentifier("recheck-button")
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

    private var checkLabel: String {
        if app.handoff.checking.contains(scope) { return "检查中…" }
        return status?.checkedAt.checkedText ?? "检查"
    }

    private var peerMenu: some View {
        Menu {
            ForEach(app.library.peers) { candidate in
                Button { app.setPeer(candidate.id, for: scope) } label: {
                    if candidate.id == peerID { Label(candidate.name, systemImage: "checkmark") } else { Text(candidate.name) }
                }
            }
            Divider()
            Button("添加电脑…") { app.sheet = .addPeer(then: scope) }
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

    // MARK: Content

    @ViewBuilder private var banner: some View {
        let ids = Set(repositories.map(\.id))
        let attention = app.tasks.needsAttention.filter { ids.contains($0.repositoryID) }
        if !attention.isEmpty {
            let names = Set(attention.map(\.repositoryID)).compactMap { id in repositories.first { $0.id == id }?.name }.sorted()
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                Text("\(names.joined(separator: "、")) 有 \(attention.count) 个任务需要处理")
                Button("去处理") { app.selection = .tasks }.buttonStyle(.link)
                Spacer()
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(.orange.opacity(0.08))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("attention-banner")
        }
    }

    private var table: some View {
        Table(rows, selection: $clicked) {
            TableColumn("仓库") { row in
                Label(row.repository.name, systemImage: "folder").lineLimit(1)
                    .accessibilityIdentifier("repo-row-\(row.repository.name)")
            }
            .width(min: 140, ideal: 200)
            TableColumn("本机") { row in StatusCapsule(Presentation.local(row.status)) }
                .width(min: 90, ideal: 120)
            TableColumn(peerName) { row in
                HStack(spacing: 4) {
                    ForEach(Presentation.peer(row.status, peerName: peerName).prefix(3), id: \.self) { StatusCapsule($0) }
                }
            }
            .width(min: 180, ideal: 320)
            TableColumn("作者") { row in
                let binding = peer?.binding(for: row.repository.id)
                let target = peer.flatMap { app.library.targets(repositoryID: row.repository.id, peer: $0).first(where: \.enabled) }
                Text(Presentation.author(local: row.repository.localAuthor, target: target))
                    .lineLimit(1)
                    .foregroundStyle(binding?.identityFollowsDefault == false ? Color.purple : Color.primary)
            }
            .width(min: 120, ideal: 200)
            TableColumn("") { _ in Image(systemName: "chevron.right").foregroundStyle(.tertiary) }
                .width(16)
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            if let id = ids.first, let repository = repositories.first(where: { $0.id == id }) { RepositoryMenu(repository: repository) }
        }
    }

    private var recentStrip: some View {
        HStack(spacing: 16) {
            Text("最近交接").font(.headline)
            if recent.isEmpty { Text("还没有").foregroundStyle(.secondary) }
            ForEach(recent) { item in
                Text("\(item.date.formatted(date: .abbreviated, time: .shortened)) · \(item.incoming ? "↓ 取回" : "↑ 交出") · \(item.repositoryCount) 个仓库")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("全部") { app.selection = .tasks }.buttonStyle(.link)
        }
        .font(.callout)
        .padding(.horizontal, 14).padding(.vertical, 10)
    }
}
