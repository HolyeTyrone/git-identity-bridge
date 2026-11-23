import SwiftUI
import AppKit
import GitBridgeCore

struct PublishResultCard: View {
    let task: BridgeTask
    let plan: PublishPlan
    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("发布成功 · 已复查远端", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    Spacer()
                    Text("\(plan.target.name) · \(plan.target.targetBranch)").font(.caption)
                }
                if let guidance = plan.remoteRefreshGuidance {
                    HStack {
                        Text("其他电脑如需从线上强制更新本地仓库，可复制下面的命令执行。").font(.subheadline)
                            .accessibilityIdentifier("remote-refresh-hint")
                        Spacer()
                        Button("复制命令") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(guidance.command, forType: .string) }
                            .accessibilityIdentifier("copy-remote-refresh")
                    }
                    Text(guidance.explanation).font(.caption).foregroundStyle(.orange)
                    ScrollView(.horizontal) {
                        Text(guidance.command).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                            .fixedSize(horizontal: true, vertical: true)
                            .accessibilityIdentifier("remote-refresh-command").accessibilityLabel(guidance.command).padding(10)
                    }.frame(height: 86).background(Color(nsColor: .textBackgroundColor)).clipShape(RoundedRectangle(cornerRadius: 6))
                } else {
                    Text("这个目标已保存同步基线，后续可继续增量发布或拉回分析。").font(.caption).foregroundStyle(.secondary)
                }
            }.padding(6)
        }.accessibilityIdentifier("verified-publish-result")
    }
}
