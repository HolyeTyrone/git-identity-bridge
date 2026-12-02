import SwiftUI
import GitBridgeCore
import GitBridgeWorkflow

struct WelcomeView: View {
    @Environment(AppState.self) private var app
    @State private var git: GitInstallation?
    @State private var checked = false

    var body: some View {
        VStack(spacing: 24) {
            HStack(spacing: 20) {
                Image(systemName: "desktopcomputer")
                Image(systemName: "arrow.left.arrow.right").font(.system(size: 26, weight: .light))
                Image(systemName: "laptopcomputer")
            }
            .font(.system(size: 56, weight: .ultraLight))
            .foregroundStyle(.tint)
            Text("在两台电脑之间交接 Git 项目").font(.title2.weight(.semibold))
            VStack(alignment: .leading, spacing: 10) {
                Label("新建项目，放进要交接的仓库", systemImage: "1.circle")
                Label("添加另一台电脑：作者、地址和 SSH", systemImage: "2.circle")
                Label("交给它；回来时一次取回", systemImage: "3.circle")
            }
            .font(.body)
            HStack(spacing: 12) {
                Button("新建项目") { app.sheet = .newProject }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .accessibilityIdentifier("welcome-new-project")
                Button("添加电脑") { app.sheet = .addPeer(then: nil) }
                    .controlSize(.large)
                    .accessibilityIdentifier("welcome-add-peer")
            }
            gitStatus
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { git = await app.engine.gitInstallation; checked = true }
    }

    @ViewBuilder private var gitStatus: some View {
        if let git {
            Label("Git \(git.version) · \(git.executable)", systemImage: "checkmark.circle").font(.callout).foregroundStyle(.secondary)
        } else if checked {
            VStack(spacing: 6) {
                Label("没有找到可用的 Git", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                HStack {
                    Button("复制安装命令") { AppActions.copy("xcode-select --install") }.help("在终端运行 xcode-select --install 安装命令行工具")
                    SettingsLink { Text("选择 Git…") }
                }
            }
            .font(.callout)
        }
    }
}
