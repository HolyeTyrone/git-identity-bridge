import SwiftUI
import GitBridgeCore
import GitBridgeWorkflow

/// One repository's overrides: branches, ignored peer branches, address, SSH, identity and co-author rules, restore.
/// Edits go back into the settings form; nothing is saved until the form is saved.
struct HandoffAdvancedPanel: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    let form: HandoffSettingsForm
    let repositoryID: UUID
    @State private var branchMode: BranchMode = .selected
    @State private var selected: Set<String> = []
    @State private var remoteNames: [String: String] = [:]
    @State private var ignored: [String] = []
    @State private var url = ""
    @State private var urlFollows = true
    @State private var sshFollows = true
    @State private var ssh = SSHProfile()
    @State private var exportFollows = true
    @State private var author = TransformDraft(.preserve)
    @State private var committer = TransformDraft(.preserve)
    @State private var committerSameRule = true
    @State private var exportCoAuthors = TransformDraft(coAuthors: .preserve)
    @State private var importCoAuthors = TransformDraft(coAuthors: .preserve)
    @State private var restore: RestoreMode?
    @State private var error: String?
    @State private var scanning = false
    @State private var loaded = false

    private var index: Int? { form.rows.firstIndex { $0.id == repositoryID } }
    private var row: HandoffRow? { index.map { form.rows[$0] } }
    private var peerName: String { form.peer?.name ?? "另一台电脑" }
    private var defaults: HandoffSettings? { form.defaults?.settings }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("高级 · \(row?.repository.name ?? "")").font(.title3.weight(.semibold))
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    branches
                    if !ignored.isEmpty { ignoredBranches }
                    GroupBox("\(peerName) 上的地址") {
                        VStack(alignment: .leading) {
                            Toggle("使用地址模板", isOn: $urlFollows)
                            if urlFollows { Text(row.flatMap { defaults?.expandURL(repositoryName: $0.repository.name) } ?? "模板为空").foregroundStyle(.secondary) }
                            else { TextField("地址", text: $url).textFieldStyle(.roundedBorder).accessibilityIdentifier("advanced-url") }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    GroupBox("SSH") {
                        VStack(alignment: .leading) {
                            Toggle("跟随默认", isOn: $sshFollows)
                            if !sshFollows { SSHKeyPicker(profile: $ssh, engine: app.engine, identifier: "advanced-ssh") }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    exportRules
                    GroupBox("协作者署名") {
                        VStack(alignment: .leading) {
                            TransformEditor(title: "推送时", draft: $exportCoAuthors, identifier: "export-coauthor", isCoAuthor: true)
                            TransformEditor(title: "取回时", draft: $importCoAuthors, identifier: "import-coauthor", isImport: true, isCoAuthor: true)
                        }
                    }
                    GroupBox("取回时还原为") {
                        RestorePicker(selection: $restore, includeFollow: true, includeReverse: true, identifier: "advanced-restore")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.trailing, 8)
            }
            ErrorLine(text: error)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("完成") { apply() }.keyboardShortcut(.defaultAction).accessibilityIdentifier("advanced-done")
            }
        }
        .padding(20)
        .frame(width: 780, height: 700)
        .onAppear(perform: load)
    }

    private var branches: some View {
        GroupBox("分支") {
            VStack(alignment: .leading, spacing: 6) {
                Picker("", selection: $branchMode) {
                    Text("全部（以后新建的本机分支也交接）").tag(BranchMode.all)
                    Text("选择").tag(BranchMode.selected)
                }
                .pickerStyle(.radioGroup).labelsHidden()
                .accessibilityIdentifier("advanced-branch-mode")
                if branchMode == .selected {
                    Button("仅当前分支") { if let current = row?.currentBranch { selected = [current] } }
                        .disabled(row?.currentBranch == nil)
                }
                ForEach(row?.localBranches ?? [], id: \.self) { ref in
                    HStack {
                        Toggle(Presentation.branch(ref), isOn: Binding(get: { branchMode == .all || selected.contains(ref) },
                                                                      set: { if $0 { selected.insert(ref) } else { selected.remove(ref) } }))
                            .toggleStyle(.checkbox)
                            .disabled(branchMode == .all)
                            .accessibilityIdentifier("advanced-branch-\(Presentation.branch(ref))")
                        Spacer()
                        TextField("\(peerName) 上的分支名", text: Binding(get: { remoteNames[ref].map(Presentation.branch) ?? "" },
                                                                         set: { remoteNames[ref] = $0.isEmpty ? nil : "refs/heads/\($0)" }))
                            .textFieldStyle(.roundedBorder).frame(width: 220)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var ignoredBranches: some View {
        GroupBox("被忽略的 \(peerName) 分支") {
            VStack(alignment: .leading) {
                ForEach(ignored, id: \.self) { ref in
                    HStack {
                        Text(Presentation.branch(ref))
                        Spacer()
                        Button("取消忽略") { ignored.removeAll { $0 == ref } }.accessibilityIdentifier("advanced-unignore-\(Presentation.branch(ref))")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var exportRules: some View {
        GroupBox("推送时的作者") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("跟随默认（统一为 \(defaults?.author.name ?? "")）", isOn: $exportFollows).accessibilityIdentifier("advanced-export-follow")
                if !exportFollows {
                    TransformEditor(title: "Author", draft: $author, identifier: "export-author")
                    Toggle("提交者同规则", isOn: $committerSameRule)
                    if !committerSameRule { TransformEditor(title: "Committer", draft: $committer, identifier: "export-committer") }
                    Button(scanning ? "扫描中…" : "扫描完整历史") { scan() }.disabled(scanning)
                        .help("映射表默认列出最近 1000 个提交中的身份")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func load() {
        guard !loaded, let row, let defaults else { return }
        loaded = true
        let draft = row.draft
        branchMode = draft.branchMode
        selected = Set(draft.selectedBranches)
        remoteNames = draft.remoteBranchNames
        ignored = draft.ignoredRemoteBranches
        urlFollows = draft.url == nil
        url = draft.url ?? form.effectiveURL(row) ?? ""
        sshFollows = draft.ssh == nil
        ssh = draft.ssh ?? defaults.ssh
        exportFollows = draft.exportRules == nil
        let export = draft.exportRules ?? HandoffExportRules(author: .unify(defaults.author), committer: .unify(defaults.committer ?? defaults.author))
        author = TransformDraft(export.author)
        committer = TransformDraft(export.committer)
        committerSameRule = export.author == export.committer
        exportCoAuthors = TransformDraft(coAuthors: export.coAuthors)
        importCoAuthors = TransformDraft(coAuthors: draft.importCoAuthors)
        restore = draft.restore
        includeCandidates()
        if app.library.inspections[repositoryID] == nil {
            Task { try? await app.library.inspect(repositoryID); includeCandidates() }
        }
    }

    private func includeCandidates() {
        let history = app.library.inspections[repositoryID]?.history ?? []
        func candidates(_ role: String) -> [IdentityCandidate] {
            history.filter { $0.role == role }.map { IdentityCandidate(identity: $0.identity, count: $0.count) }
        }
        author.include(candidates("Author"))
        committer.include(candidates("Committer"))
        exportCoAuthors.include(candidates("Co-Author"))
    }

    private func scan() {
        scanning = true
        Task {
            await app.tasks.perform("扫描完整历史") { try await app.library.inspect(repositoryID, full: true, progress: app.tasks.progressSink) }
            includeCandidates()
            scanning = false
        }
    }

    private func apply() {
        guard let index, let defaults else { return }
        do {
            var draft = form.rows[index].draft
            draft.branchMode = branchMode
            if branchMode == .selected {
                guard !selected.isEmpty else { throw BridgeError.invalid("至少选择一个分支") }
                draft.selectedBranches = selected.sorted()
            }
            draft.remoteBranchNames = remoteNames.filter { $0.value != $0.key }
            draft.ignoredRemoteBranches = ignored
            draft.url = urlFollows ? nil : url.trimmingCharacters(in: .whitespaces)
            draft.ssh = sshFollows ? nil : ssh
            let coAuthors = try exportCoAuthors.coAuthorValue()
            if exportFollows && coAuthors == .preserve {
                draft.exportRules = nil
            } else {
                let authorRule = exportFollows ? IdentityTransform.unify(defaults.author) : try author.value()
                let committerRule = exportFollows ? IdentityTransform.unify(defaults.committer ?? defaults.author) : (committerSameRule ? authorRule : try committer.value())
                draft.exportRules = HandoffExportRules(author: authorRule, committer: committerRule, coAuthors: coAuthors)
            }
            draft.importCoAuthors = try importCoAuthors.coAuthorValue()
            draft.restore = restore
            form.rows[index].draft = draft
            dismiss()
        } catch {
            self.error = Redactor.clean(error.localizedDescription)
        }
    }
}
