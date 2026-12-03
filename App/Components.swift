import SwiftUI
import AppKit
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

enum CardTone {
    case plain, subtle, hero, success, warning, danger

    var fill: Color {
        switch self {
        case .plain: Color(nsColor: .controlBackgroundColor)
        case .subtle: Color.primary.opacity(0.03)
        case .hero: Color(nsColor: .controlBackgroundColor)
        case .success: Color.green.opacity(0.06)
        case .warning: Color.orange.opacity(0.065)
        case .danger: Color.red.opacity(0.06)
        }
    }

    var border: Color {
        switch self {
        case .plain: Color.primary.opacity(0.09)
        case .subtle: Color.primary.opacity(0.07)
        case .hero: Color.primary.opacity(0.13)
        case .success: Color.green.opacity(0.28)
        case .warning: Color.orange.opacity(0.30)
        case .danger: Color.red.opacity(0.28)
        }
    }

    var hasShadow: Bool {
        self == .plain || self == .hero
    }
}

/// Small tinted status capsule.
struct StatusCapsule: View {
    let pill: Pill
    var icon: String? = nil
    init(_ pill: Pill, icon: String? = nil) { self.pill = pill; self.icon = icon }
    var body: some View {
        HStack(spacing: 4) {
            if let icon { Image(systemName: icon).font(.system(size: 10, weight: .semibold)) }
            Text(pill.text)
        }
        .font(.caption.weight(.medium))
        .lineLimit(1)
        .padding(.horizontal, 8).padding(.vertical, 2.5)
        .foregroundStyle(pill.tone.color)
        .background(pill.tone.color.opacity(0.12), in: Capsule())
    }
}

/// Compact rounded-square macOS icon tile used in cards and sheet headers (never a left accent bar).
struct ToneIconBadge: View {
    let systemImage: String
    let tone: Tone
    var size: CGFloat = 30

    var body: some View {
        let radius = max(6, size * 0.27)
        Image(systemName: systemImage)
            .font(.system(size: size * 0.46, weight: .medium))
            .foregroundStyle(tone == .neutral ? Color.primary : tone.color)
            .frame(width: size, height: size)
            .background(
                (tone == .neutral ? Color(nsColor: .controlBackgroundColor) : tone.color.opacity(0.13)),
                in: RoundedRectangle(cornerRadius: radius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(tone == .neutral ? Color.primary.opacity(0.10) : tone.color.opacity(0.26), lineWidth: 0.75)
            )
    }
}

/// Monospaced branch chip with linear git branch symbol.
struct BranchChip: View {
    let name: String
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            Text(name)
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .lineLimit(1)
        }
        .padding(.horizontal, 7).padding(.vertical, 2.5)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
    }
}

/// Subtle semantic indicator dot with soft outer halo.
struct StatusDot: View {
    let color: Color
    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 7, height: 7)
            .padding(2.5)
            .background(color.opacity(0.18), in: Circle())
    }
}

/// Two-part identity chip (local → peer), highlighting per-repository overrides in purple.
struct IdentityPairChip: View {
    let local: String
    let peer: String?
    var isOverride: Bool = false

    var body: some View {
        HStack(spacing: 5) {
            tag(local, highlighted: false)
            if let peer {
                Image(systemName: "arrow.right")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
                tag(peer, highlighted: isOverride)
            }
        }
        .lineLimit(1)
    }

    private func tag(_ text: String, highlighted: Bool) -> some View {
        Text(text)
            .font(.system(size: 11.5, weight: .medium))
            .lineLimit(1)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .foregroundStyle(highlighted ? Color.purple : Color.primary)
            .background(highlighted ? Color.purple.opacity(0.12) : Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(highlighted ? Color.purple.opacity(0.28) : Color.clear, lineWidth: 0.75)
            )
    }
}

/// Safety note: shield icon plus a short phrase.
struct ShieldNote: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "checkmark.shield")
                .foregroundStyle(.green)
            Text(text)
                .foregroundStyle(.secondary)
        }
        .font(.callout)
    }
}

/// Native macOS rounded card with full-perimeter hairline border and optional uniform semantic wash.
struct Card<Content: View>: View {
    var tone: CardTone = .plain
    var padding: CGFloat = 14
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 9) { content }
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(tone.fill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(tone.border, lineWidth: 0.75)
            )
            .shadow(color: tone.hasShadow ? Color.black.opacity(0.045) : .clear, radius: tone == .hero ? 4 : 2, y: 1)
    }
}

/// Unified macOS sheet header with icon badge, title, optional scope pill and trailing controls.
struct SheetHeader<Trailing: View>: View {
    let title: String
    let systemImage: String
    let tone: Tone
    var scopePill: String? = nil
    @ViewBuilder var trailing: Trailing

    init(title: String, systemImage: String, tone: Tone, scopePill: String? = nil, @ViewBuilder trailing: () -> Trailing = { EmptyView() }) {
        self.title = title; self.systemImage = systemImage; self.tone = tone; self.scopePill = scopePill; self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 10) {
            ToneIconBadge(systemImage: systemImage, tone: tone, size: 30)
            Text(title).font(.title3.weight(.semibold))
            if let scopePill, !scopePill.isEmpty {
                StatusCapsule(Pill(scopePill, .neutral))
            }
            Spacer()
            trailing
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
        .background(.bar)
    }
}

/// Horizontal 3-step flow indicator for checking and execution states.
struct FlowStepper: View {
    let steps: [String]
    let current: Int

    var body: some View {
        HStack(spacing: 8) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, label in
                HStack(spacing: 6) {
                    ZStack {
                        Circle()
                            .fill(index < current ? Color.green.opacity(0.15) : (index == current ? Color.accentColor : Color.primary.opacity(0.08)))
                            .frame(width: 20, height: 20)
                        if index < current {
                            Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.green)
                        } else {
                            Text("\(index + 1)").font(.caption2.weight(.semibold))
                                .foregroundStyle(index == current ? Color.white : Color.secondary)
                        }
                    }
                    Text(label)
                        .font(.caption.weight(index == current ? .semibold : .regular))
                        .foregroundStyle(index < current ? Color.green : (index == current ? Color.primary : Color.secondary))
                }
                if index < steps.count - 1 {
                    Rectangle()
                        .fill(index < current ? Color.green.opacity(0.5) : Color.primary.opacity(0.12))
                        .frame(width: 28, height: 1.5)
                }
            }
        }
    }
}

/// The running step of a flow: stepper, Git stage, percentage, message and cancel.
struct ProgressPanel: View {
    let tasks: TaskCenter
    var repositoryID: UUID? = nil
    var steps: [String] = []
    var activeStep: Int = 0

    var body: some View {
        let event = tasks.latestEvent(repositoryID: repositoryID)
        VStack(spacing: 18) {
            if !steps.isEmpty { FlowStepper(steps: steps, current: activeStep) }
            Card(padding: 18) {
                HStack {
                    Text(event?.stage ?? tasks.activeTitle ?? "处理中")
                        .font(.headline)
                        .accessibilityIdentifier("progress-stage")
                    Spacer()
                    if let fraction = event?.fraction {
                        Text("\(Int(fraction * 100))%")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                if let fraction = event?.fraction {
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                }
                if let message = event?.message, !message.isEmpty {
                    Text(message)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                if tasks.isBusy {
                    HStack {
                        Spacer()
                        Button("取消") { tasks.cancel() }.accessibilityIdentifier("flow-cancel")
                    }
                    .padding(.top, 2)
                }
            }
            .frame(maxWidth: 460)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .padding(28)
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
            Card(tone: .warning) {
                HStack(spacing: 10) {
                    ToneIconBadge(systemImage: "exclamationmark.triangle", tone: .warning, size: 28)
                    Text("这些仓库需要先处理").font(.headline)
                    Spacer()
                    Button("重新检查", action: onRecheck).accessibilityIdentifier("blocked-recheck")
                }
            }
            ForEach(groups, id: \.name) { group in
                Card {
                    HStack(spacing: 9) {
                        ToneIconBadge(systemImage: "folder", tone: .warning, size: 24)
                        Text(group.name).font(.headline)
                        StatusCapsule(Pill("\(group.issues.count) 项待处理", .warning))
                        Spacer()
                        if let repository = group.repository {
                            Button("在 Finder 中打开") { AppActions.open(URL(fileURLWithPath: repository.path)) }
                                .controlSize(.small)
                            Button("本次跳过") { onSkip(repository.id) }
                                .controlSize(.small)
                                .accessibilityIdentifier("blocked-skip-\(repository.name)")
                        }
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(group.issues) { issue in
                            Text(issue.file.map { "\(issue.reason)：\($0)" } ?? issue.reason)
                                .font(.callout.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
            }
        }
    }
}

/// Monospaced command block with instant "已复制" copy feedback.
struct CommandBox: View {
    let command: String
    let identifier: String
    @State private var copied = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text(command)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                AppActions.copy(command)
                copied = true
                Task {
                    try? await Task.sleep(for: .milliseconds(1500))
                    copied = false
                }
            } label: {
                if copied {
                    Label("已复制", systemImage: "checkmark")
                        .foregroundStyle(.green)
                } else {
                    Text("复制")
                }
            }
            .controlSize(.small)
            .accessibilityIdentifier(identifier)
        }
        .padding(.horizontal, 11).padding(.vertical, 9)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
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
                        Button("\(preset.title) · \(preset.email)") { identity = Identity(name: preset.name, email: preset.email) }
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
    var checkedText: String { checkedText(relativeTo: Date()) }

    func checkedText(relativeTo now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(self)))
        if seconds < 60 { return "刚刚检查" }
        if seconds < 3600 { return "\(seconds / 60) 分钟前检查" }
        if seconds < 86_400 { return "\(seconds / 3600) 小时前检查" }
        return formatted(date: .abbreviated, time: .shortened) + " 检查"
    }
}
