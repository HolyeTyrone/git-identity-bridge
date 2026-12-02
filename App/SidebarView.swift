import SwiftUI
import GitBridgeCore
import GitBridgeWorkflow

struct SidebarView: View {
    @Environment(AppState.self) private var app
    @State private var filter = ""

    private func matches(_ name: String) -> Bool { filter.isEmpty || name.localizedCaseInsensitiveContains(filter) }

    var body: some View {
        @Bindable var app = app
        List(selection: $app.selection) {
            Section("项目") {
                ForEach(app.library.projects.filter { matches($0.name) }) { project in
                    ProjectSidebarRow(project: project)
                        .tag(SidebarItem.project(project.id))
                        .contextMenu {
                            Button("编辑项目…") { app.sheet = .editProject(project.id) }
                            Button("添加仓库…") { app.addRepositories(AppActions.chooseFolders(), to: project.id) }
                            Button("新建项目…") { app.sheet = .newProject }
                            Divider()
                            Button("移除项目分组…") { app.confirmRemoveProject(project.id) }
                        }
                }
                if app.library.projects.isEmpty {
                    Button { app.sheet = .newProject } label: { Label("新建项目", systemImage: "plus") }.buttonStyle(.plain)
                }
            }
            let ungrouped = app.library.ungrouped().filter { matches($0.name) }
            if !ungrouped.isEmpty {
                Section("未分组") {
                    ForEach(ungrouped) { repository in
                        Label(repository.name, systemImage: "folder")
                            .lineLimit(1)
                            .accessibilityIdentifier("sidebar-repository-\(repository.name)")
                            .tag(SidebarItem.repository(repository.id))
                            .contextMenu { RepositoryMenu(repository: repository) }
                    }
                }
            }
            Section("另一台电脑") {
                ForEach(app.library.peers.filter { matches($0.name) }) { peer in
                    Label(peer.name, systemImage: "laptopcomputer")
                        .lineLimit(1)
                        .accessibilityIdentifier("sidebar-peer-\(peer.name)")
                        .tag(SidebarItem.peer(peer.id))
                }
                Button { app.sheet = .addPeer(then: nil) } label: { Label("添加电脑", systemImage: "plus") }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("sidebar-add-peer")
            }
        }
        .listStyle(.sidebar)
        .accessibilityIdentifier("sidebar")
        .searchable(text: $filter, placement: .sidebar, prompt: "筛选")
        .safeAreaInset(edge: .bottom) { footer }
    }

    private var footer: some View {
        VStack(spacing: 2) {
            Divider()
            Button { app.selection = .tasks } label: {
                HStack {
                    Label("任务与恢复", systemImage: "list.bullet")
                    Spacer()
                    let count = app.tasks.needsAttention.count
                    if count > 0 { Text("\(count)").foregroundStyle(.orange).monospacedDigit() }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 14).padding(.vertical, 5)
            .background(app.selection == .tasks ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .accessibilityIdentifier("sidebar-tasks")
            .accessibilityValue("\(app.tasks.needsAttention.count)")
            SettingsLink { Label("设置", systemImage: "gearshape").frame(maxWidth: .infinity, alignment: .leading) }
                .buttonStyle(.plain)
                .padding(.horizontal, 14).padding(.vertical, 5)
                .accessibilityIdentifier("sidebar-settings")
        }
        .padding(.bottom, 6)
    }
}

struct ProjectSidebarRow: View {
    @Environment(AppState.self) private var app
    let project: ProjectRecord

    var body: some View {
        let scope = HandoffScope.project(project.id)
        let status = app.peerID(for: scope).flatMap { app.library.status(scope, peerID: $0) }
        HStack(spacing: 6) {
            Label(project.name, systemImage: "square.3.layers.3d")
                .lineLimit(1)
                .accessibilityIdentifier("sidebar-project-\(project.name)")
            Spacer(minLength: 4)
            if let count = status?.incomingCount, count > 0 {
                Text("↓ \(count)").font(.caption.monospacedDigit()).foregroundStyle(.blue)
                    .accessibilityIdentifier("sidebar-badge-incoming-\(project.name)")
            }
            if let count = status?.outgoingCount, count > 0 {
                Text("↑ \(count)").font(.caption.monospacedDigit()).foregroundStyle(.orange)
                    .accessibilityIdentifier("sidebar-badge-outgoing-\(project.name)")
            }
        }
    }
}

/// Context menu of a repository (sidebar row or overview table row).
struct RepositoryMenu: View {
    @Environment(AppState.self) private var app
    let repository: RepositoryRecord

    var body: some View {
        Button("仓库详情") { app.showDetail(repository) }
        Button("在 Finder 中打开") { AppActions.open(URL(fileURLWithPath: repository.path)) }
        Button("交接设置…") { app.openHandoffSettings(for: app.library.scope(of: repository.id)) }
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
    }
}
