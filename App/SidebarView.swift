import SwiftUI
import GitBridgeCore
import GitBridgeWorkflow

struct SidebarView: View {
    @Environment(AppState.self) private var app
    @State private var filter = ""
    @State private var hoveredTasks = false
    @State private var hoveredSettings = false

    private func matches(_ name: String) -> Bool { filter.isEmpty || name.localizedCaseInsensitiveContains(filter) }

    private var sidebarSelection: Binding<SidebarItem?> {
        Binding(get: { app.selection }, set: { value in
            if value != nil { app.welcomeDismissed = true }
            app.selection = value
        })
    }

    var body: some View {
        List(selection: sidebarSelection) {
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
                Button { app.sheet = .newProject } label: {
                    Label("新建项目", systemImage: "plus")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("sidebar-new-project")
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
                Button { app.sheet = .addPeer(then: nil) } label: {
                    Label("添加电脑", systemImage: "plus")
                        .foregroundStyle(.secondary)
                }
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
        VStack(spacing: 3) {
            Divider().padding(.bottom, 3)
            Button { app.welcomeDismissed = true; app.selection = .tasks } label: {
                HStack(spacing: 8) {
                    Label("任务与恢复", systemImage: "list.bullet")
                    Spacer()
                    let count = app.tasks.needsAttention.count
                    if count > 0 {
                        Text("\(count)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 6).padding(.vertical, 1.5)
                            .background(Color.orange.opacity(0.15), in: Capsule())
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(
                app.selection == .tasks ? Color.accentColor.opacity(0.15) : (hoveredTasks ? Color.primary.opacity(0.05) : .clear),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .onHover { hoveredTasks = $0 }
            .padding(.horizontal, 8)
            .accessibilityIdentifier("sidebar-tasks")
            .accessibilityValue("\(app.tasks.needsAttention.count)")

            SettingsLink {
                Label("设置", systemImage: "gearshape")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(hoveredSettings ? Color.primary.opacity(0.05) : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .onHover { hoveredSettings = $0 }
            .padding(.horizontal, 8)
            .accessibilityIdentifier("sidebar-settings")
        }
        .padding(.bottom, 8)
    }
}

struct ProjectSidebarRow: View {
    @Environment(AppState.self) private var app
    let project: ProjectRecord

    var body: some View {
        let scope = HandoffScope.project(project.id)
        let status = app.peerID(for: scope).flatMap { app.library.status(scope, peerID: $0) }
        HStack(spacing: 5) {
            Label(project.name, systemImage: "square.3.layers.3d")
                .lineLimit(1)
                .accessibilityIdentifier("sidebar-project-\(project.name)")
            Spacer(minLength: 4)
            if let count = status?.incomingCount, count > 0 {
                Text("↓ \(count)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.blue)
                    .padding(.horizontal, 6).padding(.vertical, 1.5)
                    .background(Color.blue.opacity(0.13), in: Capsule())
                    .accessibilityIdentifier("sidebar-badge-incoming-\(project.name)")
            }
            if let count = status?.outgoingCount, count > 0 {
                Text("↑ \(count)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6).padding(.vertical, 1.5)
                    .background(Color.orange.opacity(0.14), in: Capsule())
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
