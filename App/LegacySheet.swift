import SwiftUI
import GitBridgeCore
import GitBridgeWorkflow

/// One-time prompt after upgrading: which computer each old publish-target group belongs to. Binding never touches remotes or epochs.
struct LegacySheet: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var choices: [UUID: Choice] = [:]
    @State private var error: String?
    @State private var working = false

    enum Choice: Hashable, Sendable { case later, create, peer(UUID) }

    private var groups: [LegacyTargetGroup] { app.library.unboundGroups }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "关联旧版同步配置", systemImage: "tray.full", tone: .incoming)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                if groups.isEmpty {
                    Text("没有需要关联的旧版同步配置").foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        VStack(spacing: 8) { ForEach(groups) { row($0) } }
                    }
                    .frame(minHeight: 120, maxHeight: 380)
                }
                ErrorLine(text: error)
            }
            .padding(20)
            Divider()
            HStack {
                ShieldNote("只记录归属，不改动远端")
                Spacer()
                Button("稍后处理") { dismiss() }.keyboardShortcut(.cancelAction).disabled(working).accessibilityIdentifier("legacy-later")
                Button("关联") { save() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(working || app.tasks.isBusy)
                    .accessibilityIdentifier("legacy-save")
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            .background(.bar)
        }
        .frame(width: 720)
    }

    private func repositoryName(_ id: UUID) -> String { app.library.repositories.first { $0.id == id }?.name ?? "已移除的仓库" }

    /// `legacy-choice-<仓库名>`; a repository with several groups gets the group name appended so each picker stays addressable.
    private func identifier(_ group: LegacyTargetGroup) -> String {
        let name = repositoryName(group.repositoryID)
        return groups.filter { $0.repositoryID == group.repositoryID }.count > 1 ? "legacy-choice-\(name)-\(group.name)" : "legacy-choice-\(name)"
    }

    @ViewBuilder private func row(_ group: LegacyTargetGroup) -> some View {
        let synced = group.lastSynced.map { "上次同步 \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "尚未同步"
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(repositoryName(group.repositoryID)) · \(group.name)").font(.headline)
                Text(Redactor.clean(group.url)).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Text("\(group.branchCount) 个分支 · \(synced)").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Picker("关联到", selection: Binding(get: { choices[group.groupID] ?? .later }, set: { choices[group.groupID] = $0 })) {
                ForEach(app.library.peers) { Text($0.name).tag(Choice.peer($0.id)) }
                if !app.library.peers.isEmpty { Divider() }
                Text("用这一组新建电脑").tag(Choice.create)
                Text("暂不关联").tag(Choice.later)
            }
            .labelsHidden().fixedSize()
            .accessibilityIdentifier(identifier(group))
        }
        .padding(10)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    }

    private func save() {
        let chosen = groups.compactMap { group in choices[group.groupID].flatMap { $0 == .later ? nil : (group, $0) } }
        guard !chosen.isEmpty else { dismiss(); return }
        working = true; error = nil
        let library = app.library
        Task {
            let ok = await app.tasks.perform("关联旧版同步配置") {
                for (group, choice) in chosen {
                    switch choice {
                    case .peer(let peerID): try await library.bind(groupID: group.groupID, to: peerID)
                    case .create: _ = try await library.createPeer(from: group)
                    case .later: break
                    }
                }
            }
            working = false
            if ok { dismiss() } else { error = app.tasks.lastError; app.tasks.clearError() }
        }
    }
}
