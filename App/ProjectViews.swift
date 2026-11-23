import SwiftUI
import GitBridgeCore

struct ProjectDraft: Identifiable {
    var project: ProjectRecord
    var repositoryIDs: Set<UUID>
    var isNew: Bool
    var id: UUID { project.id }
}

extension AppModel {
    var focusedProject: ProjectRecord? {
        guard let repository = focused, let projectID = projectMemberships[repository.id] else { return nil }
        return projects.first { $0.id == projectID }
    }

    func projectRepositories(_ projectID: UUID?) -> [RepositoryRecord] {
        repositories.filter { projectMemberships[$0.id] == projectID }
    }

    func newProject(repositoryIDs: Set<UUID>? = nil) {
        projectDraft = ProjectDraft(project: ProjectRecord(name: ""), repositoryIDs: repositoryIDs ?? checkedIDs, isNew: true)
    }

    func editProject(_ project: ProjectRecord) {
        projectDraft = ProjectDraft(project: project, repositoryIDs: Set(projectRepositories(project.id).map(\.id)), isNew: false)
    }

    func saveProjectConfiguration(_ project: ProjectRecord, repositoryIDs: Set<UUID>) async throws {
        guard ready, !isBusy else { throw BridgeError.invalid("请等待当前任务完成") }
        isBusy = true; activeTitle = "保存项目分组"
        defer { isBusy = false; activeTitle = "就绪" }
        _ = try await core().saveProject(project, repositoryIDs: repositoryIDs)
        await refresh()
    }

    func moveRepositories(_ repositoryIDs: Set<UUID>, to projectID: UUID?) {
        perform("更新项目归属") { try await self.core().assignRepositories(repositoryIDs, to: projectID) }
    }

    func setProjectExpanded(_ project: ProjectRecord, expanded: Bool) {
        guard !isBusy else { return }
        if let index = projects.firstIndex(where: { $0.id == project.id }) { projects[index].isExpanded = expanded }
        perform("保存侧栏状态") { try await self.core().setProjectExpanded(project.id, expanded: expanded) }
    }

    func removeProject(_ project: ProjectRecord) {
        projectToRemove = nil
        perform("移除项目分组") { try await self.core().removeProject(project.id) }
    }
}

struct RepositorySidebar: View {
    @EnvironmentObject var model: AppModel
    @State private var ungroupedExpanded = true

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("项目与仓库", systemImage: "folder.badge.gearshape").font(.headline)
                Spacer()
                Text("\(model.checkedIDs.count) 已选").font(.caption).foregroundStyle(.secondary)
            }.padding(16)
            List(selection: $model.selectedID) {
                ForEach(model.projects) { project in
                    let repositories = model.projectRepositories(project.id)
                    DisclosureGroup(isExpanded: Binding(get: { model.projects.first { $0.id == project.id }?.isExpanded ?? true }, set: { model.setProjectExpanded(project, expanded: $0) })) {
                        ForEach(repositories) { repository in RepositorySidebarRow(repository: repository).tag(repository.id) }
                        if repositories.isEmpty {
                            Button("添加项目仓库…") { model.pickRepositories(projectID: project.id) }
                                .font(.caption).disabled(model.isBusy || !model.ready)
                        }
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "folder.fill").foregroundStyle(.tint)
                            Text(project.name).font(.headline).lineLimit(1)
                            Spacer()
                            Text("\(repositories.count)").font(.caption).foregroundStyle(.secondary)
                            Menu { ProjectMenuActions(project: project) } label: { Image(systemName: "ellipsis") }
                            .menuStyle(.borderlessButton).fixedSize().disabled(model.isBusy || !model.ready)
                            .accessibilityLabel("管理项目 \(project.name)")
                            .accessibilityIdentifier("project-menu-" + project.id.uuidString)
                        }
                    }
                    .contextMenu { ProjectMenuActions(project: project) }
                }
                let ungrouped = model.projectRepositories(nil)
                if !ungrouped.isEmpty {
                    DisclosureGroup(isExpanded: $ungroupedExpanded) {
                        ForEach(ungrouped) { repository in RepositorySidebarRow(repository: repository).tag(repository.id) }
                    } label: {
                        HStack { Label("未分组", systemImage: "tray"); Spacer(); Text("\(ungrouped.count)").font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }.listStyle(.sidebar).accessibilityIdentifier("repository-list")
            Divider()
            VStack(spacing: 10) {
                Button { model.newProject() } label: { Label("新建项目…", systemImage: "folder.badge.plus") }
                    .frame(maxWidth: .infinity).accessibilityIdentifier("add-project")
                if !model.projects.isEmpty {
                    Menu {
                        ForEach(model.projects) { project in
                            Button(project.name) { model.editProject(project) }
                        }
                    } label: { Label("编辑项目与仓库…", systemImage: "folder.badge.gearshape") }
                        .frame(maxWidth: .infinity).accessibilityIdentifier("manage-projects")
                }
                Button { model.pickRepositories(projectID: model.focusedProject?.id) } label: { Label("添加 Git 文件夹", systemImage: "plus") }
                    .frame(maxWidth: .infinity).accessibilityIdentifier("add-repository")
                HStack {
                    Button("全选") { model.checkedIDs = Set(model.repositories.map(\.id)) }
                    Spacer(); Button("清除") { model.checkedIDs.removeAll() }
                }.font(.caption)
                Text("项目分组与仓库文件分别保存").font(.caption2).foregroundStyle(.secondary)
            }.padding(14).disabled(model.isBusy || !model.ready)
        }.navigationSplitViewColumnWidth(min: 240, ideal: 290, max: 390)
    }
}

struct ProjectMenuActions: View {
    @EnvironmentObject var model: AppModel
    let project: ProjectRecord

    var body: some View {
        let repositories = model.projectRepositories(project.id)
        Button("编辑项目与仓库…") { model.editProject(project) }
        Button("添加 Git 文件夹…") { model.pickRepositories(projectID: project.id) }
        Divider()
        Button("选择项目全部仓库") { model.checkedIDs.formUnion(repositories.map(\.id)) }
        Button("取消选择项目仓库") { model.checkedIDs.subtract(repositories.map(\.id)) }
        Divider()
        Button("移除项目分组…") { model.projectToRemove = project }
    }
}

struct RepositorySidebarRow: View {
    @EnvironmentObject var model: AppModel
    let repository: RepositoryRecord

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Toggle("选择 \(repository.name)", isOn: Binding(get: { model.checkedIDs.contains(repository.id) }, set: { selected in
                if selected { model.checkedIDs.insert(repository.id) } else { model.checkedIDs.remove(repository.id) }
            })).labelsHidden().toggleStyle(.checkbox).disabled(model.isBusy)
                .accessibilityIdentifier("select-repository-" + repository.id.uuidString)
            VStack(alignment: .leading, spacing: 5) {
                Text(repository.name).font(.headline).lineLimit(1)
                Text(repository.sourceRef.replacingOccurrences(of: "refs/heads/", with: "")).font(.caption).foregroundStyle(.secondary)
                if let inspection = model.inspections[repository.id] {
                    HStack(spacing: 4) {
                        Circle().fill(inspection.isExecutable ? Color.green : Color.orange).frame(width: 6, height: 6)
                        Text(inspection.isExecutable ? "工作区干净" : "\(inspection.issues.count) 项状态 / \(inspection.capabilities.count) 项限制")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
        }.padding(.vertical, 6)
        .contextMenu {
            Menu("移动到项目") {
                Button("未分组") { model.moveRepositories([repository.id], to: nil) }
                ForEach(model.projects) { project in Button(project.name) { model.moveRepositories([repository.id], to: project.id) } }
                Divider()
                Button("新建项目…") { model.newProject(repositoryIDs: [repository.id]) }
            }
        }
    }
}

struct ProjectEditor: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    let draft: ProjectDraft
    @State private var name: String
    @State private var selected: Set<UUID>
    @State private var error: String?

    init(draft: ProjectDraft) {
        self.draft = draft
        _name = State(initialValue: draft.project.name)
        _selected = State(initialValue: draft.repositoryIDs)
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetTitle(title: draft.isNew ? "新建项目" : "编辑项目与仓库", subtitle: "把多个 Git 仓库归到同一项目，侧栏可展开查看与选择。")
            VStack(alignment: .leading, spacing: 16) {
                TextField("项目名", text: $name).textFieldStyle(.roundedBorder).accessibilityIdentifier("project-name")
                HStack {
                    Text("项目仓库 · 已选 \(selected.count)").font(.headline)
                    Spacer()
                    Button("全部仓库") { selected = Set(model.repositories.map(\.id)) }.accessibilityIdentifier("project-select-all")
                    Button("清空") { selected.removeAll() }
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(model.repositories) { repository in
                            Toggle(isOn: Binding(get: { selected.contains(repository.id) }, set: { if $0 { selected.insert(repository.id) } else { selected.remove(repository.id) } })) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(repository.name).font(.headline)
                                    Text(repository.path).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                    if let projectID = model.projectMemberships[repository.id], projectID != draft.project.id,
                                       let project = model.projects.first(where: { $0.id == projectID }) {
                                        Text("目前属于「\(project.name)」，保存后移动到此项目").font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                            }.toggleStyle(.checkbox).accessibilityIdentifier("project-member-" + repository.id.uuidString)
                        }
                        if model.repositories.isEmpty { Text("可先创建空项目，再从项目菜单添加 Git 文件夹。").foregroundStyle(.secondary) }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(2)
                }
                Text("每个仓库属于一个项目或未分组。归属变化保留目标、身份规则与同步记录。").font(.caption).foregroundStyle(.secondary)
            }.padding(22)
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                if let error { Text(error).foregroundStyle(.red).font(.caption).accessibilityIdentifier("project-error") }
                HStack {
                    if !draft.isNew {
                        Button("移除项目分组…") { dismiss(); model.projectToRemove = draft.project }
                    }
                    Spacer(); Button("取消") { dismiss() }
                    Button("保存项目") {
                        Task {
                            do {
                                var project = draft.project; project.name = name
                                try await model.saveProjectConfiguration(project, repositoryIDs: selected)
                                dismiss()
                            } catch { self.error = error.localizedDescription }
                        }
                    }.buttonStyle(.borderedProminent).disabled(model.isBusy || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("save-project")
                }
            }.padding(18)
        }.frame(width: 620, height: 560).autocorrectionDisabled()
    }
}
