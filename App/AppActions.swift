import AppKit
import GitBridgeCore
import GitBridgeWorkflow

/// AppKit side effects: engine creation, panels, Finder, pasteboard, confirmations.
@MainActor
enum AppActions {
    static var helpers: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers") }
    /// Set by UI tests and the demo; restoring a backup must not persist `DataRoot` while it is set.
    static var dataRootOverride: String? { ProcessInfo.processInfo.environment["GIB_DATA_ROOT"] }
    static var dataRoot: String {
        dataRootOverride ?? UserDefaults.standard.string(forKey: "DataRoot")
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/GitIdentityBridge").path
    }
    static var gitPath: String {
        ProcessInfo.processInfo.environment["GIB_GIT_PATH"] ?? UserDefaults.standard.string(forKey: "GitExecutable") ?? "/usr/bin/git"
    }

    static func makeEngine(root: String? = nil, git: String? = nil) throws -> BridgeEngine {
        try BridgeEngine(root: URL(fileURLWithPath: root ?? dataRoot), gitExecutable: git ?? gitPath,
                         sshHelper: helpers.appendingPathComponent("GitBridgeSSH").path,
                         askpassHelper: helpers.appendingPathComponent("GitBridgeAskpass").path)
    }

    static func chooseFolders(title: String = "选择 Git 文件夹", multiple: Bool = true) -> [URL] {
        let panel = NSOpenPanel()
        panel.title = title; panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.allowsMultipleSelection = multiple
        return panel.runModal() == .OK ? panel.urls : []
    }

    static func chooseFile(title: String) -> URL? {
        let panel = NSOpenPanel()
        panel.title = title; panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func chooseSaveLocation(title: String, name: String) -> URL? {
        let panel = NSSavePanel()
        panel.title = title; panel.nameFieldStringValue = name
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func open(_ url: URL) { NSWorkspace.shared.open(url) }
    static func reveal(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    static func confirm(_ title: String, message: String, button: String, identifier: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title; alert.informativeText = message
        let confirm = alert.addButton(withTitle: button)
        confirm.hasDestructiveAction = true
        confirm.setAccessibilityIdentifier(identifier)
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }
}

/// Shared write actions started from menus; each runs in the task center's write slot.
@MainActor
extension AppState {
    var currentProjectID: UUID? {
        if case .project(let id)? = currentScope { return id }
        return nil
    }

    func addRepositories(_ urls: [URL], to projectID: UUID?) {
        guard !urls.isEmpty else { return }
        Task {
            let ok = await tasks.perform("添加仓库") { _ = try await self.library.addRepositories(urls, to: projectID) }
            if ok { welcomeDismissed = true }
            validateSelection()
        }
    }

    func move(_ repositoryID: UUID, to projectID: UUID?) {
        Task {
            await tasks.perform("移动仓库") { try await self.library.move([repositoryID], to: projectID) }
            validateSelection()
        }
    }

    func relocate(_ repository: RepositoryRecord) {
        guard let url = AppActions.chooseFolders(title: "重新定位 \(repository.name)", multiple: false).first else { return }
        Task { await tasks.perform("重新定位") { try await self.library.relocate(repository.id, to: url) } }
    }

    func confirmRemoveRepository(_ repository: RepositoryRecord) {
        guard AppActions.confirm("移除「\(repository.name)」的管理记录？", message: "仓库文件夹和远端都不会改动。",
                                 button: "移除", identifier: "confirm-remove-repository") else { return }
        Task {
            await tasks.perform("移除管理记录") { try await self.library.removeRepository(repository.id) }
            validateSelection()
        }
    }

    func confirmRemoveProject(_ projectID: UUID) {
        let name = library.projects.first { $0.id == projectID }?.name ?? ""
        guard AppActions.confirm("移除项目分组「\(name)」？", message: "仓库会移到未分组，交接配置不变。",
                                 button: "移除分组", identifier: "confirm-remove-project") else { return }
        Task {
            await tasks.perform("移除项目分组") { try await self.library.removeProject(projectID) }
            validateSelection()
        }
    }

    func openHandoffSettings(for scope: HandoffScope) {
        guard let peerID = peerID(for: scope) else { sheet = .addPeer(then: scope, thenSend: false); return }
        sheet = .handoffSettings(scope, peerID: peerID, thenSend: false)
    }

    func showDetail(_ repository: RepositoryRecord) {
        if library.memberships[repository.id] == nil { selection = .repository(repository.id) }
        detailRepositoryID = repository.id
    }
}
