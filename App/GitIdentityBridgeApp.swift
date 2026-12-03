import SwiftUI
import AppKit
import GitBridgeCore
import GitBridgeWorkflow

@main
struct GitIdentityBridgeApp: App {
    @State private var app: AppState?
    @State private var presets = IdentityPresetStore()
    @State private var launchError: String?
    @NSApplicationDelegateAdaptor(BridgeAppDelegate.self) private var delegate

    init() {
        do { _app = State(initialValue: AppState(engine: try AppActions.makeEngine())) }
        catch { _launchError = State(initialValue: Redactor.clean(error.localizedDescription)) }
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if let app {
                    RootView().environment(app).environment(presets).onAppear { delegate.app = app }
                } else {
                    ContentUnavailableView("无法打开应用数据", systemImage: "exclamationmark.triangle", description: Text(launchError ?? ""))
                }
            }
            .frame(minWidth: 1060, minHeight: 700)
        }
        .defaultSize(width: 1280, height: 840)
        .commands {
            CommandGroup(after: .newItem) {
                Button("新建项目…") { app?.sheet = .newProject }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                Button("添加仓库…") { app?.addRepositories(AppActions.chooseFolders(), to: app?.currentProjectID) }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                Button("重新检查") { Task { await app?.recheck() } }
                    .keyboardShortcut("r", modifiers: .command)
            }
        }

        WindowGroup("差异", for: UUID.self) { $planID in
            if let app, let planID { DiffWindow(planID: planID).environment(app) }
        }
        .defaultSize(width: 980, height: 640)

        Settings {
            if let app {
                SettingsView().environment(app).environment(presets)
            } else {
                ContentUnavailableView("无法打开应用数据", systemImage: "exclamationmark.triangle", description: Text(launchError ?? ""))
            }
        }
    }
}

@MainActor
final class BridgeAppDelegate: NSObject, NSApplicationDelegate {
    var app: AppState?

    /// A running operation is cancelled first; remote writes that already happened are verified independently.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let app, app.tasks.isBusy else { return .terminateNow }
        app.tasks.cancel()
        Task {
            await app.tasks.waitForIdle()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
