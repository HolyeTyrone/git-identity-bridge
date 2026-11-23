import SwiftUI
import AppKit

@main
struct GitIdentityBridgeApp: App {
    @StateObject private var model = AppModel()
    @NSApplicationDelegateAdaptor(BridgeAppDelegate.self) private var delegate
    var body: some Scene {
        WindowGroup {
            WorkspaceView().environmentObject(model)
                .frame(minWidth: 1060, minHeight: 700)
                .task { delegate.model = model; await model.bootstrap() }
        }
        .defaultSize(width: 1280, height: 840)
        .commands {
            CommandGroup(after: .newItem) {
                Button("添加 Git 文件夹…") { model.pickRepositories() }.keyboardShortcut("o", modifiers: [.command, .shift]).disabled(model.isBusy)
                Button("检查选中工作区") { model.checkSelected() }.keyboardShortcut("r", modifiers: [.command]).disabled(model.isBusy)
            }
            CommandGroup(replacing: .appSettings) { Button("设置与恢复…") { model.showSettings = true }.keyboardShortcut(",") }
        }
    }
}

@MainActor
final class BridgeAppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.isBusy else { return .terminateNow }
        model.cancel()
        Task { await model.waitForIdle(); sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
