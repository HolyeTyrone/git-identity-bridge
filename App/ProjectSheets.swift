import SwiftUI
import GitBridgeCore
import GitBridgeWorkflow

/// New or edit project: name, managed repositories to include, and new folders with their detection result.
struct ProjectSheet: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    let projectID: UUID?
    @State private var name = ""
    @State private var included: Set<UUID> = []
    @State private var folders: [FolderCheck] = []
    @State private var error: String?
    @State private var loaded = false

    struct FolderCheck: Identifiable {
        let id = UUID()
        var url: URL
        var detail: String
        var usable: Bool
    }

    private var candidates: [RepositoryRecord] {
        app.library.repositories.sorted { lhs, rhs in
            let left = app.library.memberships[lhs.id] == nil ? 0 : 1, right = app.library.memberships[rhs.id] == nil ? 0 : 1
            return left != right ? left < right : lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: projectID == nil ? "新建项目" : "编辑项目", systemImage: "square.3.layers.3d", tone: .incoming)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                TextField("项目名称", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("project-name")
                List {
                    ForEach(candidates) { repository in
                        Toggle(isOn: Binding(get: { included.contains(repository.id) }, set: { if $0 { included.insert(repository.id) } else { included.remove(repository.id) } })) {
                            HStack(spacing: 8) {
                                Text(repository.name)
                                if let other = app.library.memberships[repository.id], other != projectID,
                                   let project = app.library.projects.first(where: { $0.id == other }) {
                                    StatusCapsule(Pill(project.name, .neutral))
                                }
                            }
                        }
                        .toggleStyle(.checkbox)
                        .accessibilityIdentifier("project-include-\(repository.name)")
                    }
                    ForEach(folders) { folder in
                        HStack(spacing: 8) {
                            Image(systemName: folder.usable ? "folder.badge.plus" : "exclamationmark.triangle")
                                .foregroundStyle(folder.usable ? Color.blue : .orange)
                            Text(folder.url.lastPathComponent)
                            Spacer()
                            StatusCapsule(Pill(folder.detail, folder.usable ? .neutral : .warning))
                        }
                    }
                }
                .frame(minHeight: 220)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75))
                .dropDestination(for: URL.self) { urls, _ in check(urls.filter(\.hasDirectoryPath)); return true }
                ErrorLine(text: error)
            }
            .padding(20)
            Divider()
            HStack {
                Button("添加文件夹…") { check(AppActions.chooseFolders()) }
                    .accessibilityIdentifier("project-add-folders")
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(projectID == nil ? "创建" : "保存") { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || app.tasks.isBusy)
                    .accessibilityIdentifier("project-save")
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            .background(.bar)
        }
        .frame(width: 560)
        .onAppear(perform: load)
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        if let projectID, let project = app.library.projects.first(where: { $0.id == projectID }) {
            name = project.name
            included = Set(app.library.repositories(in: .project(projectID)).map(\.id))
        }
    }

    private func check(_ urls: [URL]) {
        let engine = app.engine
        Task {
            for url in urls where !folders.contains(where: { $0.url == url }) {
                do {
                    let record = try await engine.inspector.locate(url.path)
                    let inspection = try await engine.inspector.inspect(record, includeHistory: false)
                    let detail = inspection.issues.isEmpty ? Presentation.branch(inspection.snapshot.branch ?? "分离 HEAD") : "\(inspection.issues.count) 个未提交"
                    folders.append(FolderCheck(url: url, detail: detail, usable: true))
                } catch {
                    folders.append(FolderCheck(url: url, detail: "不是 Git 仓库", usable: false))
                }
            }
        }
    }

    private func save() {
        let urls = folders.filter(\.usable).map(\.url), title = name.trimmingCharacters(in: .whitespaces)
        let existing = app.library.projects.first { $0.id == projectID }, members = included
        Task {
            let ok = await app.tasks.perform(projectID == nil ? "新建项目" : "保存项目") {
                let added = urls.isEmpty ? [] : try await app.library.addRepositories(urls, to: nil)
                var project = existing ?? ProjectRecord(name: title)
                project.name = title
                let saved = try await app.library.saveProject(project, repositoryIDs: members.union(added.map(\.id)))
                app.selection = .project(saved.id)
                app.detailRepositoryID = nil
            }
            if ok { dismiss() } else { error = app.tasks.lastError; app.tasks.clearError() }
        }
    }
}
