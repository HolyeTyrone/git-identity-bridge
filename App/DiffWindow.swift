import SwiftUI
import GitBridgeCore
import GitBridgeWorkflow

/// Read-only diff of what a receive plan brings in: files on the left, the monospaced diff on the right.
struct DiffWindow: View {
    @Environment(AppState.self) private var app
    let planID: UUID
    @State private var files: [Row] = []
    @State private var selected: String?
    @State private var diff = ""
    @State private var error: String?
    @State private var title = ""

    struct Row: Identifiable, Hashable {
        var path: String
        var label: String
        var id: String { path }
    }

    private static let limit = 400_000

    var body: some View {
        HSplitView {
            List(files, selection: $selected) { row in
                HStack(spacing: 8) {
                    Text(row.label).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
                    Text(row.path).lineLimit(1).truncationMode(.middle)
                }
                .tag(row.path)
            }
            .frame(minWidth: 220, idealWidth: 280, maxWidth: 420)
            ScrollView([.vertical, .horizontal]) {
                Text(error ?? (diff.isEmpty ? "没有差异" : diff))
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(12)
            }
            .frame(minWidth: 480)
        }
        .navigationTitle(title.isEmpty ? "差异" : "差异 · \(title)")
        .frame(minWidth: 820, minHeight: 520)
        .task { await load() }
        .task(id: selected) { await show(selected) }
    }

    private func load() async {
        do {
            let plan = try await app.engine.store.plan(SyncPlan.self, id: planID)
            let repository = app.library.repositories.first { $0.id == plan.target.repositoryID }?.name ?? ""
            title = "\(repository) \(Presentation.branch(plan.target.sourceRef))"
            files = plan.remoteChanges.map { $0.map { Row(path: $0.path, label: $0.kind.label) } } ?? plan.changedFiles.map { Row(path: $0, label: "") }
        } catch {
            self.error = Redactor.clean(error.localizedDescription)
        }
    }

    private func show(_ file: String?) async {
        do {
            let text = try await app.engine.readSyncDiff(planID: planID, file: file)
            diff = text.count > Self.limit ? String(text.prefix(Self.limit)) + "\n…（差异过长，已截断）" : text
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = Redactor.clean(error.localizedDescription)
        }
    }
}
