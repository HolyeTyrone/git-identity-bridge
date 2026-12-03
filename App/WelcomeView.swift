import SwiftUI
import GitBridgeCore
import GitBridgeWorkflow

struct WelcomeView: View {
    @Environment(AppState.self) private var app
    @State private var git: GitInstallation?
    @State private var checked = false

    var body: some View {
        ZStack {
            Circle()
                .fill(RadialGradient(colors: [Color.accentColor.opacity(0.14), .clear], center: .center, startRadius: 10, endRadius: 210))
                .frame(width: 420, height: 220)
                .offset(y: -120)
                .allowsHitTesting(false)

            VStack(spacing: 24) {
                HStack(spacing: 16) {
                    ToneIconBadge(systemImage: "desktopcomputer", tone: .neutral, size: 64)
                    HStack(spacing: 6) {
                        Rectangle().fill(Color.blue.opacity(0.5)).frame(width: 24, height: 1.5)
                        Image(systemName: "arrow.left.arrow.right")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(.tint)
                        Rectangle().fill(Color.orange.opacity(0.5)).frame(width: 24, height: 1.5)
                    }
                    ToneIconBadge(systemImage: "laptopcomputer", tone: .incoming, size: 64)
                }

                Text("在两台电脑之间交接 Git 项目")
                    .font(.title2.weight(.semibold))

                HStack(spacing: 14) {
                    stepCard(number: "1", title: "新建项目", icon: "square.3.layers.3d")
                    stepCard(number: "2", title: "添加电脑", icon: "laptopcomputer")
                    stepCard(number: "3", title: "交出与取回", icon: "arrow.left.arrow.right")
                }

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
            .padding(32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { git = await app.engine.gitInstallation; checked = true }
    }

    private func stepCard(number: String, title: String, icon: String) -> some View {
        Card(padding: 14) {
            HStack(spacing: 8) {
                Text(number)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.tint)
                    .frame(width: 22, height: 22)
                    .background(Color.accentColor.opacity(0.13), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                Image(systemName: icon).foregroundStyle(.secondary)
            }
            Text(title).font(.headline)
        }
        .frame(width: 196)
    }

    @ViewBuilder private var gitStatus: some View {
        if let git {
            StatusCapsule(Pill("Git \(git.version) · \(git.executable)", .success), icon: "checkmark")
        } else if checked {
            VStack(spacing: 8) {
                StatusCapsule(Pill("未找到可用的 Git", .warning), icon: "exclamationmark.triangle")
                HStack {
                    Button("复制安装命令") { AppActions.copy("xcode-select --install") }
                        .help("在终端运行 xcode-select --install 安装命令行工具")
                    SettingsLink { Text("选择 Git…") }
                }
            }
            .font(.callout)
        }
    }
}
