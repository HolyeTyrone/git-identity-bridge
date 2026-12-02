import SwiftUI
import GitBridgeCore
import GitBridgeWorkflow

extension Tone {
    var color: Color {
        switch self {
        case .neutral: .secondary
        case .incoming: .blue
        case .outgoing, .warning: .orange
        case .danger: .red
        case .success: .green
        case .override: .purple
        }
    }
}

/// Small tinted status capsule.
struct StatusCapsule: View {
    let pill: Pill
    init(_ pill: Pill) { self.pill = pill }
    var body: some View {
        Text(pill.text)
            .font(.caption)
            .lineLimit(1)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .foregroundStyle(pill.tone.color)
            .background(pill.tone.color.opacity(0.12), in: Capsule())
    }
}

/// Safety note: shield icon plus a short phrase.
struct ShieldNote: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Label(text, systemImage: "checkmark.shield").font(.callout).foregroundStyle(.secondary)
    }
}

struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) { content }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
    }
}

/// The running step of a flow: Git stage, percentage, message and cancel.
struct ProgressPanel: View {
    let tasks: TaskCenter
    var repositoryID: UUID? = nil
    var body: some View {
        let event = tasks.latestEvent(repositoryID: repositoryID)
        VStack(spacing: 10) {
            if let fraction = event?.fraction { ProgressView(value: fraction).frame(width: 320) } else { ProgressView() }
            Text(event?.stage ?? tasks.activeTitle ?? "处理中").font(.headline).accessibilityIdentifier("progress-stage")
            if let message = event?.message, !message.isEmpty {
                Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.center)
            }
            if tasks.isBusy { Button("取消") { tasks.cancel() }.accessibilityIdentifier("flow-cancel") }
        }
        .frame(maxWidth: .infinity, minHeight: 180)
        .padding(24)
    }
}

/// Whole-batch block: every unclean workspace with its reasons; skipping is explicit.
struct BlockedList: View {
    let issues: [PreflightIssue]
    let library: LibraryStore
    let onSkip: (UUID) -> Void
    let onRecheck: () -> Void

    private var groups: [(name: String, repository: RepositoryRecord?, issues: [PreflightIssue])] {
        var result: [(name: String, repository: RepositoryRecord?, issues: [PreflightIssue])] = []
        for issue in issues {
            let repository = library.repositories.first { issue.path == $0.path || issue.path.hasPrefix($0.path + "/") }
            let name = repository?.name ?? issue.path
            if let index = result.firstIndex(where: { $0.name == name }) { result[index].issues.append(issue) }
            else { result.append((name, repository, [issue])) }
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("这些仓库需要先处理", systemImage: "exclamationmark.triangle").font(.headline).foregroundStyle(.orange)
            ForEach(groups, id: \.name) { group in
                Card {
                    HStack {
                        Text(group.name).font(.headline)
                        Spacer()
                        if let repository = group.repository {
                            Button("在 Finder 中打开") { AppActions.open(URL(fileURLWithPath: repository.path)) }
                            Button("本次跳过") { onSkip(repository.id) }.accessibilityIdentifier("blocked-skip-\(repository.name)")
                        }
                    }
                    ForEach(group.issues) { issue in
                        Text(issue.file.map { "\(issue.reason)：\($0)" } ?? issue.reason).font(.callout).textSelection(.enabled)
                    }
                }
            }
            Button("重新检查", action: onRecheck).accessibilityIdentifier("blocked-recheck")
        }
    }
}

/// Name and email on one line, with an optional preset menu.
struct IdentityFields: View {
    @Binding var identity: Identity
    var identifier: String
    var presets: [IdentityPreset] = []
    var body: some View {
        HStack {
            TextField("姓名", text: $identity.name).accessibilityIdentifier("\(identifier)-name")
            TextField("邮箱", text: $identity.email).accessibilityIdentifier("\(identifier)-email")
            if !presets.isEmpty {
                Menu {
                    ForEach(presets) { preset in
                        Button("\(preset.title)（\(preset.email)）") { identity = Identity(name: preset.name, email: preset.email) }
                    }
                } label: { Image(systemName: "person.crop.circle") }
                .menuStyle(.borderlessButton).fixedSize().help("身份预设")
            }
        }
        .textFieldStyle(.roundedBorder)
    }
}

/// Inline error line used inside sheets (the window-level alert is suppressed while a sheet is open).
struct ErrorLine: View {
    let text: String?
    var body: some View {
        if let text, !text.isEmpty {
            Label(text, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.red).textSelection(.enabled)
                .accessibilityIdentifier("sheet-error")
        }
    }
}

extension View {
    @ViewBuilder func prominent(_ on: Bool) -> some View {
        if on { buttonStyle(.borderedProminent) } else { self }
    }
}

extension Date {
    var checkedText: String {
        let seconds = Int(Date().timeIntervalSince(self))
        if seconds < 60 { return "刚刚检查" }
        if seconds < 3600 { return "\(seconds / 60) 分钟前检查" }
        if seconds < 86_400 { return "\(seconds / 3600) 小时前检查" }
        return formatted(date: .abbreviated, time: .shortened) + " 检查"
    }
}
