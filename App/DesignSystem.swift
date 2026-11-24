import SwiftUI
import AppKit
import GitBridgeCore

struct IdentityPreset: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var title: String
    var name: String
    var email: String
    var sshKeyPath: String?
    var sshFingerprint: String?

    init(id: UUID = UUID(), title: String, name: String, email: String, sshKeyPath: String? = nil, sshFingerprint: String? = nil) {
        self.id = id
        self.title = title
        self.name = name
        self.email = email
        self.sshKeyPath = sshKeyPath
        self.sshFingerprint = sshFingerprint
    }
}

@MainActor
final class IdentityPresetStore: ObservableObject {
    @Published private(set) var saved: [IdentityPreset] = []
    private let storageKey = "GitIdentityBridge.IdentityPresets.v1"

    init() {
        load()
    }

    func load() {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([IdentityPreset].self, from: data) else {
            saved = []
            return
        }
        saved = decoded
    }

    func savePreset(title: String, name: String, email: String, sshKeyPath: String?, sshFingerprint: String?) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !trimmedEmail.isEmpty else { return }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = cleanTitle.isEmpty ? trimmedName : cleanTitle
        if let index = saved.firstIndex(where: { $0.name == trimmedName && $0.email == trimmedEmail }) {
            saved[index].title = resolvedTitle
            saved[index].sshKeyPath = sshKeyPath
            saved[index].sshFingerprint = sshFingerprint
        } else {
            saved.insert(IdentityPreset(title: resolvedTitle, name: trimmedName, email: trimmedEmail, sshKeyPath: sshKeyPath, sshFingerprint: sshFingerprint), at: 0)
        }
        persist()
    }

    func removePreset(_ id: UUID) {
        saved.removeAll { $0.id == id }
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    func availablePresets(targets: [PublishTarget], repository: RepositoryRecord?, inspection: RepositoryInspection?) -> [IdentityPreset] {
        var result = saved
        var seen = Set(saved.map { "\($0.name.lowercased())|\($0.email.lowercased())" })

        for target in targets {
            if case .unify(let identity) = target.rules.author, !identity.name.isEmpty, !identity.email.isEmpty {
                let key = "\(identity.name.lowercased())|\(identity.email.lowercased())"
                if seen.insert(key).inserted {
                    result.append(IdentityPreset(
                        title: target.name,
                        name: identity.name,
                        email: identity.email,
                        sshKeyPath: target.ssh.mode == .fixed ? target.ssh.keyPath : nil,
                        sshFingerprint: target.ssh.mode == .fixed ? target.ssh.publicFingerprint : nil
                    ))
                }
            }
        }

        if let local = repository?.localAuthor ?? inspection?.author, !local.name.isEmpty, !local.email.isEmpty {
            let key = "\(local.name.lowercased())|\(local.email.lowercased())"
            if seen.insert(key).inserted {
                result.append(IdentityPreset(title: "本机默认身份", name: local.name, email: local.email))
            }
        }
        return Array(result.prefix(8))
    }
}

enum StatusTone {
    case positive
    case caution
    case accent
    case neutral

    var foreground: Color {
        switch self {
        case .positive: .green
        case .caution: .orange
        case .accent: .accentColor
        case .neutral: .secondary
        }
    }

    var background: Color {
        switch self {
        case .positive: Color.green.opacity(0.13)
        case .caution: Color.orange.opacity(0.14)
        case .accent: Color.accentColor.opacity(0.13)
        case .neutral: Color.primary.opacity(0.06)
        }
    }

    var border: Color {
        switch self {
        case .positive: Color.green.opacity(0.28)
        case .caution: Color.orange.opacity(0.32)
        case .accent: Color.accentColor.opacity(0.28)
        case .neutral: Color.primary.opacity(0.10)
        }
    }
}

struct StatusPill: View {
    let text: String
    var symbol: String? = nil
    var showDot: Bool = false
    var tone: StatusTone = .neutral

    var body: some View {
        HStack(spacing: 5) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 10, weight: .semibold))
            } else if showDot {
                Circle()
                    .fill(tone.foreground)
                    .frame(width: 6, height: 6)
            }
            Text(text)
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(tone.foreground)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(tone.background, in: Capsule())
        .overlay(Capsule().strokeBorder(tone.border, lineWidth: 1))
    }
}

struct SurfaceCard<Content: View>: View {
    var padding: CGFloat = 14
    var tone: StatusTone? = nil
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(tone.map { $0.background.opacity(0.65) } ?? Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(tone?.border ?? Color.primary.opacity(0.09), lineWidth: 1)
            )
    }
}

struct SubtlePanel<Content: View>: View {
    var padding: CGFloat = 10
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor).opacity(0.65))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
    }
}

struct DualTrackIdentityCard: View {
    let rules: IdentityRules

    private func modeBadge(_ transform: IdentityTransform) -> String {
        switch transform {
        case .preserve: "保留原样"
        case .unify: "统一替换"
        case .mapping(let items): "映射 \(items.count) 项"
        }
    }

    private func targetHeadline(_ author: IdentityTransform, _ committer: IdentityTransform, fallback: String) -> String {
        if author == committer {
            switch author {
            case .preserve: return "保留原提交姓名与邮箱"
            case .unify(let id): return id.display
            case .mapping(let list): return "按映射表改写 \(list.count) 组身份"
            }
        }
        return fallback
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            SubtlePanel(padding: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Label(rules.author == rules.committer ? "导出发布身份 (Author/Committer 同规)" : "导出发布身份 (Author/Committer 分设)", systemImage: "arrow.up.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 6)
                        Text(modeBadge(rules.author))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                    if rules.author == rules.committer {
                        HStack(spacing: 5) {
                            Text("源提交身份")
                                .foregroundStyle(.secondary)
                            Image(systemName: "arrow.right")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                            Text(targetHeadline(rules.author, rules.committer, fallback: ""))
                                .fontWeight(.semibold)
                                .lineLimit(1)
                        }
                        .font(.system(size: 12))
                    } else {
                        Text("Author：\(rules.author.summary)")
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                        Text("Committer：\(rules.committer.summary)")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Text("导出 Co-Author：\(rules.coAuthors.summary)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }

            SubtlePanel(padding: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Label("拉回恢复身份 (仅作用于远端新增)", systemImage: "arrow.down.left")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 6)
                        Text(modeBadge(rules.importAuthor))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.green)
                    }
                    if rules.importAuthor == rules.importCommitter {
                        HStack(spacing: 5) {
                            Text("远端新增节点")
                                .foregroundStyle(.secondary)
                            Image(systemName: "arrow.right")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                            Text(targetHeadline(rules.importAuthor, rules.importCommitter, fallback: ""))
                                .fontWeight(.semibold)
                                .lineLimit(1)
                        }
                        .font(.system(size: 12))
                    } else {
                        Text("导入 Author：\(rules.importAuthor.summary)")
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                        Text("导入 Committer：\(rules.importCommitter.summary)")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Text("导入 Co-Author：\(rules.importCoAuthors.summary) · 已知历史复用映射")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .textSelection(.enabled)
    }
}

struct SyncPipelineStrip: View {
    let repository: RepositoryRecord
    let inspection: RepositoryInspection?
    let targetGroupsCount: Int
    let enabledBranchesCount: Int
    let pendingApplyCount: Int
    let untrackedRemoteBranchCount: Int
    let latestSyncDate: Date?

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Label("源工作区 (只读保护)", systemImage: "lock.shield")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    Text(repository.sourceRef.replacingOccurrences(of: "refs/heads/", with: ""))
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    if let head = inspection?.snapshot.head {
                        Text("· " + head.prefix(7))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                Text((repository.localAuthor ?? inspection?.author)?.display ?? "待配置本机默认身份")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Image(systemName: "arrow.left.arrow.right")
                .font(.caption)
                .foregroundStyle(.tertiary)

            VStack(alignment: .leading, spacing: 3) {
                Label("隔离映射引擎", systemImage: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(targetGroupsCount == 0 ? "尚未配置发布目标" : "\(targetGroupsCount) 个目标 · \(enabledBranchesCount) 个启用分支")
                    .font(.system(size: 12, weight: .semibold))
                Text("源 commit / remote / 配置零自动改动")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Image(systemName: "arrow.left.arrow.right")
                .font(.caption)
                .foregroundStyle(.tertiary)

            VStack(alignment: .leading, spacing: 3) {
                Label("远端同步态势", systemImage: "network")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                if untrackedRemoteBranchCount > 0 {
                    Text("发现 \(untrackedRemoteBranchCount) 个远端新分支可拉回")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                } else if pendingApplyCount > 0 {
                    Text("\(pendingApplyCount) 个拉回候选待确认应用")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.green)
                } else {
                    Text(latestSyncDate == nil ? "等待首次发布建立基线" : "基线已保存 · 可增量同步")
                        .font(.system(size: 12, weight: .semibold))
                }
                if let latestSyncDate {
                    (Text("最近同步：") + Text(latestSyncDate, format: .dateTime.month().day().hour().minute()))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                } else {
                    Text("支持多分支与远端新分支拉回")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }
}
