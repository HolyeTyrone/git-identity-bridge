import SwiftUI
import GitBridgeCore
import GitBridgeWorkflow

/// One repository's overrides: branches, ignored peer branches, address, auth, identity and co-author rules, restore.
/// Edits go back into the settings form; nothing is saved until the form is saved.
struct HandoffAdvancedPanel: View {
    @Environment(AppState.self) private var app
    @Environment(IdentityPresetStore.self) private var presets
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
    @State private var importAuthor = TransformDraft(.preserve)
    @State private var importCommitter = TransformDraft(.preserve)
    @State private var importCommitterSame = true
    @State private var error: String?
    @State private var scanning = false
    @State private var loaded = false

    private var index: Int? { form.rows.firstIndex { $0.id == repositoryID } }
    private var row: HandoffRow? { index.map { form.rows[$0] } }
    private var peerName: String { form.peer?.name ?? "另一台电脑" }
    private var defaults: HandoffSettings? { form.defaults?.settings }
    private var availablePresets: [IdentityPreset] { presets.merged(with: form.peer?.extraIdentities ?? []) }

    private var localIdentityPreview: String? {
        guard let author = row?.repository.localAuthor else { return nil }
        return author.display
    }

    private var effectiveURL: String? {
        if urlFollows {
            return row.flatMap { defaults?.expandURL(repositoryName: $0.repository.name) }
        }
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "高级设置", systemImage: "slider.horizontal.3", tone: .override, scopePill: row?.repository.name)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    exportRules
                    restoreRules
                    Card {
                        Text("协作者署名").font(.headline)
                        TransformEditor(title: "推送时", draft: $exportCoAuthors, identifier: "export-coauthor", isCoAuthor: true)
                        TransformEditor(title: "取回时", draft: $importCoAuthors, identifier: "import-coauthor", isImport: true, isCoAuthor: true)
                    }
                    branches
                    if !ignored.isEmpty { ignoredBranches }
                    Card {
                        HStack {
                            Text("\(peerName) 上的地址").font(.headline)
                            if let pill = Presentation.transportPill(for: effectiveURL) { StatusCapsule(pill) }
                            Spacer()
                            Toggle("使用地址模板", isOn: $urlFollows)
                        }
                        if urlFollows {
                            Text(effectiveURL ?? "模板为空").font(.callout.monospaced()).foregroundStyle(.secondary)
                        } else {
                            TextField("地址", text: $url).textFieldStyle(.roundedBorder).font(.callout.monospaced()).accessibilityIdentifier("advanced-url")
                        }
                    }
                    Card {
                        HStack {
                            Text("认证").font(.headline)
                            Spacer()
                            Toggle("跟随默认", isOn: $sshFollows)
                        }
                        if !sshFollows {
                            TransportAuthPicker(
                                profile: $ssh,
                                url: effectiveURL,
                                matchEmail: exportFollows ? (defaults?.author.email ?? "") : author.email,
                                engine: app.engine,
                                identifier: "advanced-ssh"
                            )
                        } else if let defaults {
                            Text(Presentation.authSummary(url: effectiveURL, ssh: defaults.ssh))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            if loaded, let effectiveURL, case .https(let address)? = try? TargetURL.parse(effectiveURL),
                               let username = defaults.ssh.cleanHTTPSUsername {
                                HTTPSKeychainControls(url: address, username: username, engine: app.engine, identifier: "advanced-ssh")
                                    .id(address).id(username)
                            }
                        }
                    }
                }
                .padding(20)
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                ErrorLine(text: error)
                HStack {
                    Spacer()
                    Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("完成") { apply() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("advanced-done")
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            .background(.bar)
        }
        .frame(width: 780, height: 700)
        .onAppear(perform: load)
    }

    private var branches: some View {
        Card {
            HStack {
                Text("分支").font(.headline)
                Spacer()
                Picker("", selection: $branchMode) {
                    Text("全部").tag(BranchMode.all)
                    Text("选择").tag(BranchMode.selected)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .help("全部模式会自动包含以后新建的本机分支")
                .accessibilityIdentifier("advanced-branch-mode")
                if branchMode == .selected {
                    Button("仅当前分支") { if let current = row?.currentBranch { selected = [current] } }
                        .controlSize(.small)
                        .disabled(row?.currentBranch == nil)
                }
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
    }

    private var ignoredBranches: some View {
        Card {
            Text("被忽略的 \(peerName) 分支").font(.headline)
            ForEach(ignored, id: \.self) { ref in
                HStack {
                    BranchChip(name: Presentation.branch(ref))
                    Spacer()
                    Button("取消忽略") { ignored.removeAll { $0 == ref } }
                        .controlSize(.small)
                        .accessibilityIdentifier("advanced-unignore-\(Presentation.branch(ref))")
                }
            }
        }
    }

    private var exportRules: some View {
        Card {
            HStack {
                Text("推送时的作者").font(.headline)
                if exportFollows, let name = defaults?.author.name, !name.isEmpty {
                    StatusCapsule(Pill(name, .neutral))
                }
                Spacer()
                Toggle("跟随默认", isOn: $exportFollows).accessibilityIdentifier("advanced-export-follow")
            }
            if !exportFollows {
                TransformEditor(title: "Author", draft: $author, identifier: "export-author")
                Toggle("提交者同规则", isOn: $committerSameRule)
                if !committerSameRule { TransformEditor(title: "Committer", draft: $committer, identifier: "export-committer") }
                Button(scanning ? "扫描中…" : "扫描完整历史") { scan() }
                    .disabled(scanning)
                    .help("映射表默认列出最近 1000 个提交中的身份")
            }
        }
    }

    private var restoreRules: some View {
        let isExplicit: Bool = { if case .explicit? = restore { return true } else { return false } }()
        return Card {
            HStack(spacing: 8) {
                Text("取回时的身份").font(.headline)
                if restore == nil, let defaultRestore = defaults?.restore {
                    StatusCapsule(Pill(Presentation.restore(defaultRestore), .neutral))
                } else if restore != nil {
                    StatusCapsule(Pill("单独设置", .override))
                }
                Spacer()
            }
            RestorePicker(
                selection: $restore,
                includeFollow: true,
                includeReverse: true,
                includeExplicit: true,
                presets: availablePresets,
                localIdentityPreview: localIdentityPreview,
                showMissingLocalHint: true,
                identifier: "advanced-restore"
            )
            if isExplicit {
                TransformEditor(title: "取回 Author", draft: $importAuthor, identifier: "import-author", isImport: true)
                Toggle("提交者同规则", isOn: $importCommitterSame)
                if !importCommitterSame {
                    TransformEditor(title: "取回 Committer", draft: $importCommitter, identifier: "import-committer", isImport: true)
                }
            }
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
        if case .explicit(let importA, let importC)? = draft.restore {
            importAuthor = TransformDraft(importA)
            importCommitter = TransformDraft(importC)
            importCommitterSame = importA == importC
        } else {
            importAuthor = TransformDraft(.preserve)
            importCommitter = TransformDraft(.preserve)
            importCommitterSame = true
        }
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
            switch restore {
            case .identity(let identity)?:
                try identity.validate()
                draft.restore = .identity(identity)
            case .explicit?:
                let importAuthorRule = try importAuthor.value()
                let importCommitterRule = importCommitterSame ? importAuthorRule : try importCommitter.value()
                draft.restore = .explicit(author: importAuthorRule, committer: importCommitterRule)
            default:
                draft.restore = restore
            }
            form.rows[index].draft = draft
            dismiss()
        } catch {
            self.error = Redactor.clean(error.localizedDescription)
        }
    }
}
