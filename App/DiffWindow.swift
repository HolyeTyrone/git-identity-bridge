import SwiftUI
import AppKit
import GitBridgeCore
import GitBridgeWorkflow

/// Read-only syntax-highlighted diff of what a receive plan brings in: files on the left, line-numbered unified diff on the right.
struct DiffWindow: View {
    @Environment(AppState.self) private var app
    let planID: UUID
    @State private var files: [Row] = []
    @State private var selected: FileSelection? = .all
    @State private var lines: [DiffDisplayLine] = []
    @State private var truncated = false
    @State private var error: String?
    @State private var title = ""

    enum FileSelection: Hashable {
        case all
        case file(String)
    }

    struct Row: Identifiable, Hashable {
        var path: String
        var code: String
        var tone: Tone
        var id: String { path }
        var fileName: String { (path as NSString).lastPathComponent }
    }

    private static let limit = 400_000

    private var selectedFile: String? {
        if case .file(let path)? = selected { return path }
        return nil
    }

    var body: some View {
        HSplitView {
            List(selection: $selected) {
                HStack(spacing: 8) {
                    Image(systemName: "doc.on.doc").foregroundStyle(.secondary).frame(width: 20)
                    Text("全部文件")
                    Spacer()
                    Text("\(files.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                .tag(FileSelection.all)
                Divider()
                ForEach(files) { row in
                    HStack(spacing: 8) {
                        Text(row.code)
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(row.tone.color)
                            .frame(width: 19, height: 19)
                            .background(row.tone.color.opacity(0.14), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        Text(row.fileName)
                            .font(.system(size: 12, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(row.path)
                    }
                    .tag(FileSelection.file(row.path))
                }
            }
            .listStyle(.sidebar)
            .frame(minWidth: 230, idealWidth: 280, maxWidth: 420)

            diffPane
                .frame(minWidth: 500, maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle(title.isEmpty ? "差异" : "差异 · \(title)")
        .frame(minWidth: 860, minHeight: 560)
        .task { await load() }
        .task(id: selected) { await show(selectedFile) }
    }

    @ViewBuilder private var diffPane: some View {
        if let error {
            ContentUnavailableView("无法读取差异", systemImage: "exclamationmark.triangle", description: Text(error))
        } else if lines.isEmpty {
            ContentUnavailableView("没有差异", systemImage: "doc.text")
        } else {
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(lines) { line in
                        DiffLineView(line: line)
                    }
                    if truncated {
                        Text("差异过长，已截断")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(12)
                    }
                }
                .textSelection(.enabled)
                .frame(minWidth: 500, maxWidth: .infinity, alignment: .leading)
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
    }

    private func load() async {
        do {
            let plan = try await app.engine.store.plan(SyncPlan.self, id: planID)
            let repository = app.library.repositories.first { $0.id == plan.target.repositoryID }?.name ?? ""
            title = "\(repository) · \(Presentation.branch(plan.target.sourceRef))"
            if let changes = plan.remoteChanges {
                files = changes.map { change in
                    let (code, tone): (String, Tone) = switch change.kind {
                    case .added, .copied: ("A", .success)
                    case .deleted: ("D", .danger)
                    case .renamed: ("R", .override)
                    case .modified, .typeChanged: ("M", .warning)
                    }
                    return Row(path: change.path, code: code, tone: tone)
                }
            } else {
                files = plan.changedFiles.map { Row(path: $0, code: "M", tone: .warning) }
            }
        } catch {
            self.error = Redactor.clean(error.localizedDescription)
        }
    }

    private func show(_ file: String?) async {
        do {
            let raw = try await app.engine.readSyncDiff(planID: planID, file: file)
            truncated = raw.count > Self.limit
            let text = truncated ? String(raw.prefix(Self.limit)) : raw
            lines = Presentation.diffLines(text)
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = Redactor.clean(error.localizedDescription)
        }
    }
}

private struct DiffLineView: View {
    let line: DiffDisplayLine

    var body: some View {
        switch line.kind {
        case .fileHeader:
            Text(line.text)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.primary)
                .padding(.horizontal, 12).padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.05))
                .overlay(alignment: .bottom) { Divider() }
        case .hunk:
            HStack(spacing: 0) {
                gutter("…", "…", foreground: .blue)
                Text(line.text)
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.blue)
                    .padding(.horizontal, 10).padding(.vertical, 3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.blue.opacity(0.09))
        case .addition:
            HStack(spacing: 0) {
                gutter("", line.newLine.map(String.init) ?? "", foreground: .green)
                Text(line.text)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 10).padding(.vertical, 1.5)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.green.opacity(0.12))
        case .deletion:
            HStack(spacing: 0) {
                gutter(line.oldLine.map(String.init) ?? "", "", foreground: .red)
                Text(line.text)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 10).padding(.vertical, 1.5)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.11))
        case .context:
            HStack(spacing: 0) {
                gutter(line.oldLine.map(String.init) ?? "", line.newLine.map(String.init) ?? "", foreground: .secondary)
                Text(line.text)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 10).padding(.vertical, 1.5)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func gutter(_ old: String, _ new: String, foreground: Color) -> some View {
        HStack(spacing: 0) {
            Text(old).frame(width: 42, alignment: .trailing).padding(.trailing, 6)
            Divider()
            Text(new).frame(width: 42, alignment: .trailing).padding(.trailing, 6)
            Divider()
        }
        .font(.system(size: 10.5, design: .monospaced))
        .foregroundStyle(foreground.opacity(0.75))
        .background(Color.primary.opacity(0.025))
    }
}
