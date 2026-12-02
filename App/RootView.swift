import SwiftUI
import GitBridgeCore
import GitBridgeWorkflow

struct RootView: View {
    @Environment(AppState.self) private var app

    var body: some View {
        @Bindable var app = app
        NavigationSplitView {
            SidebarView().navigationSplitViewColumnWidth(min: 210, ideal: 240)
        } detail: {
            content
        }
        .overlay(alignment: .bottomTrailing) { busyIndicator }
        .sheet(item: $app.sheet, onDismiss: { Task { await app.recheck() } }) { route in SheetHost(route: route) }
        .alert("操作未完成", isPresented: errorShown) {
            Button("好") { app.tasks.clearError() }
        } message: {
            Text(app.tasks.lastError ?? "")
        }
        .dropDestination(for: URL.self) { urls, _ in
            app.addRepositories(urls.filter(\.hasDirectoryPath), to: app.currentProjectID)
            return true
        }
        .task { if !app.ready { await app.bootstrap() } }
        .onChange(of: app.library.projects) { app.validateSelection() }
        .onChange(of: app.library.repositories) { app.validateSelection() }
        .onChange(of: app.library.peers) { app.validateSelection() }
    }

    private var errorShown: Binding<Bool> {
        Binding(get: { app.sheet == nil && app.tasks.lastError.map { $0 != "已取消" } == true }, set: { if !$0 { app.tasks.clearError() } })
    }

    @ViewBuilder private var content: some View {
        if !app.ready {
            ProgressView("正在启动…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if app.library.projects.isEmpty && app.library.peers.isEmpty {
            WelcomeView()
        } else {
            switch app.selection {
            case .project, .repository:
                if let detail = app.detailRepositoryID {
                    RepositoryDetailHost(repositoryID: detail)
                } else if let scope = app.currentScope {
                    OverviewView(scope: scope).id(scope)
                }
            case .peer(let id):
                PeerHost(peerID: id)
            case .tasks:
                TaskCenterHost()
            case nil:
                ContentUnavailableView("选择一个项目", systemImage: "square.3.layers.3d")
            }
        }
    }

    @ViewBuilder private var busyIndicator: some View {
        if app.tasks.isBusy {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(app.tasks.activeTitle ?? "").font(.callout).lineLimit(1)
                Button("取消") { app.tasks.cancel() }.accessibilityIdentifier("cancel-operation")
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(.regularMaterial, in: Capsule())
            .padding(12)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("busy-indicator")
        }
    }
}

struct SheetHost: View {
    @Environment(AppState.self) private var app
    let route: SheetRoute
    var body: some View {
        switch route {
        case .newProject: ProjectSheet(projectID: nil)
        case .editProject(let id): ProjectSheet(projectID: id)
        case .addPeer(let then): AddPeerHost(then: then)
        case .handoffSettings(let scope, let peerID, let thenSend): HandoffSettingsHost(scope: scope, peerID: peerID, thenSend: thenSend)
        case .send(let flow): SendHost(flow: flow)
        case .receive(let flow): ReceiveHost(flow: flow)
        case .legacy: LegacyHost()
        }
    }
}

// Pages that later tasks fill in.
struct RepositoryDetailHost: View {
    let repositoryID: UUID
    var body: some View { ContentUnavailableView("仓库详情", systemImage: "folder") }
}

struct PeerHost: View {
    let peerID: UUID
    var body: some View { ContentUnavailableView("电脑档案", systemImage: "laptopcomputer") }
}

struct TaskCenterHost: View {
    var body: some View { ContentUnavailableView("任务与恢复", systemImage: "list.bullet") }
}

struct AddPeerHost: View {
    let then: HandoffScope?
    var body: some View { ContentUnavailableView("添加电脑", systemImage: "laptopcomputer").frame(width: 480, height: 300) }
}

struct HandoffSettingsHost: View {
    let scope: HandoffScope
    let peerID: UUID
    let thenSend: Bool
    var body: some View { ContentUnavailableView("交接设置", systemImage: "slider.horizontal.3").frame(width: 480, height: 300) }
}

struct SendHost: View {
    let flow: SendFlow
    var body: some View { ContentUnavailableView("交出", systemImage: "arrow.up.circle").frame(width: 480, height: 300) }
}

struct ReceiveHost: View {
    let flow: ReceiveFlow
    var body: some View { ContentUnavailableView("取回", systemImage: "arrow.down.circle").frame(width: 480, height: 300) }
}

struct LegacyHost: View {
    @Environment(AppState.self) private var app
    var body: some View { Color.clear.frame(width: 1, height: 1).onAppear { app.sheet = nil } }
}
