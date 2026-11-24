import SwiftUI
import AppKit
import GitBridgeCore

struct TransformEditor: View {
    let title: String
    @Binding var draft: TransformDraft
    var identifier = "identity"
    var isImport = false
    var isCoAuthor = false

    var body: some View {
        SubtlePanel(padding: 12) {
            VStack(alignment: .leading, spacing: 10) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))

                Picker("模式", selection: $draft.mode) {
                    Text("统一身份").tag("unify")
                    Text("保留").tag("preserve")
                    Text("指定映射").tag("mapping")
                    if isCoAuthor { Text("移除协作者").tag("remove") }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityIdentifier("\(identifier)-mode")

                if draft.mode == "unify" {
                    TextField("姓名", text: $draft.name)
                        .accessibilityIdentifier("\(identifier)-name")
                    TextField("邮箱", text: $draft.email)
                        .font(.system(.body, design: .monospaced))
                        .accessibilityIdentifier("\(identifier)-email")
                    if isCoAuthor {
                        Text("只替换已有协作者署名；没有署名的提交保持原样。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if draft.mode == "mapping" {
                    Text(isImport ? "候选包含当前发布身份和已分析的远端身份；其他电脑的新身份可另加。" : "历史姓名和邮箱已列出；修改右侧的新姓名或新邮箱。未改的行保留原身份。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack {
                        TextField("批量新姓名（可留空）", text: $draft.name)
                            .accessibilityIdentifier("\(identifier)-bulk-name")
                        TextField("批量新邮箱（可留空）", text: $draft.email)
                            .font(.system(.body, design: .monospaced))
                            .accessibilityIdentifier("\(identifier)-bulk-email")
                        Button("填充所有行") { draft.fill() }
                            .disabled(draft.rows.isEmpty || (draft.name.isEmpty && draft.email.isEmpty))
                            .accessibilityIdentifier("\(identifier)-fill")
                    }
                    Text("批量栏留空时保留该列；填充后仍可逐项修改。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if draft.rows.isEmpty {
                        Text("所选分支尚未发现此角色的身份。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ForEach($draft.rows) { $row in
                        IdentityMappingRow(row: $row, identifier: identifier) {
                            draft.rows.removeAll { $0.id == row.id }
                        }
                    }
                    HStack {
                        Button("恢复所有原身份") { draft.reset() }
                            .disabled(draft.rows.isEmpty)
                        Spacer()
                        if isImport {
                            Button("添加其他远端身份") {
                                draft.rows.append(IdentityMappingDraft(source: Identity(name: "", email: ""), editableSource: true))
                            }
                        }
                    }
                    .font(.caption)
                } else if isCoAuthor && draft.mode == "remove" {
                    Label(isImport ? "移除远端新增提交中的所有 Co-Author 署名。" : "移除所选发布历史中的所有 Co-Author 署名。", systemImage: "person.crop.circle.badge.minus")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Text("Author / Committer 使用各自的规则；确认计划时会列出移除的署名。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text(isCoAuthor ? "保留提交说明中的协作者姓名与邮箱；与 Author / Committer 独立配置。" : "此角色保留对象中的原姓名、邮箱。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(minHeight: 38, alignment: .topLeading)
                }
            }
            .textFieldStyle(.roundedBorder)
        }
    }
}

struct IdentityMappingRow: View {
    @Binding var row: IdentityMappingDraft
    let identifier: String
    let remove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    if row.editableSource {
                        TextField("原姓名", text: $row.fromName)
                        TextField("原邮箱", text: $row.fromEmail)
                    } else {
                        Text(row.fromName).font(.caption.bold()).textSelection(.enabled)
                        Text(row.fromEmail).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    Text(row.count > 0 ? "\(row.count) 个提交" : "未在当前候选中出现")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: "arrow.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 7)

                VStack(spacing: 5) {
                    TextField("新姓名", text: $row.name)
                        .accessibilityIdentifier("\(identifier)-\(row.id)-name")
                    TextField("新邮箱", text: $row.email)
                        .font(.system(.body, design: .monospaced))
                        .accessibilityIdentifier("\(identifier)-\(row.id)-email")
                }
                .frame(maxWidth: .infinity)

                if row.editableSource {
                    Button(action: remove) { Image(systemName: "minus.circle") }
                        .help("移除此手动映射")
                }
            }
            Divider()
        }
        .padding(.top, 4)
    }
}

struct TargetEditor: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    let target: PublishTarget
    let members: [PublishTarget]
    @State private var name: String
    @State private var url: String
    @State private var branches: [BranchChoice]
    @State private var customBranchNames: Bool
    @State private var history: [HistoryIdentity] = []
    @State private var historyCount = 0
    @State private var scanning = true
    @State private var scanError: String?
    @State private var author: TransformDraft
    @State private var committer: TransformDraft
    @State private var syncCommitterWithAuthor: Bool
    @State private var isMirroringCommitter = false
    @State private var importAuthor: TransformDraft
    @State private var importCommitter: TransformDraft
    @State private var coAuthors: TransformDraft
    @State private var importCoAuthors: TransformDraft
    @State private var sshMode: SSHProfile.Mode
    @State private var keyPath: String
    @State private var fingerprint: String?
    @State private var systemSSH: Bool
    @State private var presetSavedFeedback = false
    @State private var error: String?

    init(target: PublishTarget, members: [PublishTarget], availableBranches: [String]) {
        self.target = target
        self.members = members
        _name = State(initialValue: target.name)
        _url = State(initialValue: target.url)
        let activeMembers = members.filter { $0.enabled || availableBranches.contains($0.sourceRef) }
        let refs = Array(Set(availableBranches + activeMembers.map(\.sourceRef))).sorted()
        _branches = State(initialValue: refs.map { ref in
            let member = members.first { $0.sourceRef == ref }
            return BranchChoice(
                sourceRef: ref,
                targetName: member?.targetBranch ?? String(ref.dropFirst("refs/heads/".count)),
                selected: member?.enabled ?? false,
                exists: availableBranches.contains(ref)
            )
        })
        _customBranchNames = State(initialValue: members.contains { $0.sourceRef != $0.targetRef })
        let authorDraft = TransformDraft(target.rules.author)
        let committerDraft = TransformDraft(target.rules.committer)
        _author = State(initialValue: authorDraft)
        _committer = State(initialValue: committerDraft)
        _syncCommitterWithAuthor = State(initialValue: target.rules.author == target.rules.committer && authorDraft.mode == "unify")
        _importAuthor = State(initialValue: TransformDraft(target.rules.importAuthor))
        _importCommitter = State(initialValue: TransformDraft(target.rules.importCommitter))
        _coAuthors = State(initialValue: TransformDraft(coAuthors: target.rules.coAuthors))
        _importCoAuthors = State(initialValue: TransformDraft(coAuthors: target.rules.importCoAuthors))
        _sshMode = State(initialValue: target.ssh.mode)
        _keyPath = State(initialValue: target.ssh.keyPath ?? "")
        _fingerprint = State(initialValue: target.ssh.publicFingerprint)
        _systemSSH = State(initialValue: target.ssh.useSystemSSH)
    }

    private var repository: RepositoryRecord? {
        model.repositories.first { $0.id == target.repositoryID }
    }

    private var inspection: RepositoryInspection? {
        model.inspections[target.repositoryID]
    }

    private var remoteURLSuggestions: [(label: String, url: String)] {
        guard let remotes = inspection?.remotes else { return [] }
        var output: [(String, String)] = []
        for remote in remotes {
            for candidate in remote.pushEffective + remote.fetchEffective where !candidate.isEmpty {
                if !output.contains(where: { $0.1 == candidate }) {
                    output.append(("\(remote.name) · \(candidate)", candidate))
                }
            }
        }
        return output
    }

    private var availablePresets: [IdentityPreset] {
        model.presetStore.availablePresets(targets: model.targets, repository: repository, inspection: inspection)
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetTitle(
                title: "发布目标与双向身份规则",
                subtitle: model.targets.contains { $0.id == target.id }
                    ? "支持常用身份一键套用与 Author/Committer 同步填充；导入规则控制拉回提交在本机恢复后的作者。"
                    : "第 1 步：填写目标地址并勾选分支，套用或配置身份后在目标页预览并确认 Push。"
            )
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Step 1: Destination & Branches
                    SurfaceCard(padding: 15) {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Label("1. 目标地址与同步分支", systemImage: "network")
                                    .font(.system(size: 13.5, weight: .semibold))
                                Spacer()
                                if !remoteURLSuggestions.isEmpty {
                                    Menu {
                                        ForEach(Array(remoteURLSuggestions.enumerated()), id: \.offset) { _, item in
                                            Button(item.label) { url = item.url }
                                        }
                                    } label: {
                                        Label("从源 Remote 填入地址", systemImage: "doc.on.doc")
                                    }
                                    .controlSize(.small)
                                    .fixedSize()
                                }
                            }

                            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 10) {
                                GridRow {
                                    Text("目标名称").foregroundStyle(.secondary)
                                    TextField("例如：企业 GitLab 交付仓", text: $name)
                                        .accessibilityIdentifier("target-name")
                                }
                                GridRow {
                                    Text("Git URL").foregroundStyle(.secondary)
                                    HStack(spacing: 8) {
                                        TextField("SSH / HTTPS / 本地绝对 bare 路径", text: $url)
                                            .font(.system(.body, design: .monospaced))
                                            .accessibilityIdentifier("target-url")
                                        Button("本地 bare…") { pickRemote() }
                                    }
                                }
                            }
                            .textFieldStyle(.roundedBorder)

                            branchSelection

                            HStack {
                                if scanning {
                                    ProgressView().controlSize(.small)
                                    Text("正在扫描勾选分支的完整历史身份…")
                                } else {
                                    Label("\(selectedRefs.count) 个分支 · \(historyCount) 个不同提交；共同祖先只计一次", systemImage: "checkmark.circle")
                                }
                                Spacer()
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("branch-history-status")

                            if let scanError {
                                Text(scanError).font(.caption).foregroundStyle(.orange)
                            }
                        }
                    }

                    // Step 2: Export Identity + One-Click Presets + Linked Committer
                    SurfaceCard(padding: 15) {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack(spacing: 12) {
                                Label("2. 导出发布身份（推送到远端时改写）", systemImage: "arrow.up.right.circle")
                                    .font(.system(size: 13.5, weight: .semibold))
                                Spacer()
                                Toggle("Committer 跟随 Author 规则", isOn: $syncCommitterWithAuthor)
                                    .toggleStyle(.checkbox)
                                    .font(.caption)
                                    .onChange(of: syncCommitterWithAuthor) { _, enabled in
                                        if enabled { mirrorAuthorToCommitter() }
                                    }
                            }

                            // One-Click Identity Presets Bar
                            HStack(spacing: 8) {
                                Text("常用身份快捷套用：")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 6) {
                                        ForEach(availablePresets) { preset in
                                            Button {
                                                applyPreset(preset)
                                            } label: {
                                                Label("\(preset.title) (\(preset.email))", systemImage: "person.crop.circle")
                                                    .font(.caption)
                                            }
                                            .controlSize(.small)
                                        }
                                    }
                                }
                                Spacer(minLength: 4)
                                if author.mode == "unify" && !author.name.isEmpty && !author.email.isEmpty {
                                    Button(presetSavedFeedback ? "已存为常用" : "存为常用预设") {
                                        model.presetStore.savePreset(
                                            title: name.isEmpty ? author.name : name,
                                            name: author.name,
                                            email: author.email,
                                            sshKeyPath: sshMode == .fixed && !keyPath.isEmpty ? keyPath : nil,
                                            sshFingerprint: sshMode == .fixed ? fingerprint : nil
                                        )
                                        presetSavedFeedback = true
                                    }
                                    .controlSize(.small)
                                }
                            }

                            HStack(alignment: .top, spacing: 12) {
                                TransformEditor(title: "导出 Author", draft: $author, identifier: "export-author")
                                TransformEditor(title: "导出 Committer", draft: $committer, identifier: "export-committer")
                            }
                        }
                    }

                    // Step 3: Import Identity + Quick Strategy Buttons
                    SurfaceCard(padding: 15) {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack(spacing: 10) {
                                Label("3. 拉回恢复身份（仅作用于远端新增提交与新分支）", systemImage: "arrow.down.left.circle")
                                    .font(.system(size: 13.5, weight: .semibold))
                                Spacer()
                                Text("快捷策略：")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Button("还原为本机默认身份") {
                                    applyLocalDefaultImport()
                                }
                                .controlSize(.small)
                                Button("仅反向还原导出身份") {
                                    applyReverseExportMapping()
                                }
                                .controlSize(.small)
                                Button("保留远端原身份") {
                                    importAuthor.mode = "preserve"
                                    importCommitter.mode = "preserve"
                                }
                                .controlSize(.small)
                            }

                            HStack(alignment: .top, spacing: 12) {
                                TransformEditor(title: "新增远端节点的导入 Author", draft: $importAuthor, identifier: "import-author", isImport: true)
                                TransformEditor(title: "新增远端节点的导入 Committer", draft: $importCommitter, identifier: "import-committer", isImport: true)
                            }
                            Text("导入规则仅处理尚未接入本机的远端新增提交或远端新分支；已同步历史直接通过 CommitMap 复用原对象。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    // Step 4: Co-Author & SSH Isolation
                    SurfaceCard(padding: 15) {
                        VStack(alignment: .leading, spacing: 12) {
                            Label("4. Co-Author 协作者署名与 SSH 认证隔离", systemImage: "person.2.badge.key")
                                .font(.system(size: 13.5, weight: .semibold))

                            HStack(alignment: .top, spacing: 12) {
                                TransformEditor(title: "导出 Co-Author 协作者", draft: $coAuthors, identifier: "export-coauthor", isCoAuthor: true)
                                TransformEditor(title: "新增远端节点的导入 Co-Author", draft: $importCoAuthors, identifier: "import-coauthor", isImport: true, isCoAuthor: true)
                            }

                            if !url.hasPrefix("http") && !url.hasPrefix("/") && !url.hasPrefix("file:") {
                                SubtlePanel(padding: 12) {
                                    VStack(alignment: .leading, spacing: 10) {
                                        Label("SSH Profile 绑定", systemImage: "key.fill")
                                            .font(.system(size: 12.5, weight: .semibold))
                                        Picker("认证", selection: $sshMode) {
                                            Text("自动：本机 OpenSSH / agent").tag(SSHProfile.Mode.automatic)
                                            Text("固定一个 key / agent 公钥").tag(SSHProfile.Mode.fixed)
                                        }
                                        .pickerStyle(.radioGroup)
                                        if sshMode == .fixed {
                                            HStack {
                                                TextField("key / 公钥路径", text: $keyPath)
                                                    .font(.system(.body, design: .monospaced))
                                                Button("选择公钥…") { pickKey() }
                                                if !model.candidates.isEmpty {
                                                    Menu("从候选绑定") {
                                                        ForEach(model.candidates) { candidate in
                                                            Button(candidate.description) { bind(candidate) }
                                                        }
                                                    }
                                                    .fixedSize()
                                                }
                                            }
                                            Text("绑定指纹：\(fingerprint ?? "选择后读取公钥指纹")")
                                                .font(.system(.caption, design: .monospaced))
                                                .textSelection(.enabled)
                                            Text("固定模式生成隔离 -F 配置，只列所选 IdentityFile；私钥正文不读取、不复制。")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                        Toggle("若源有 Git SSH 覆盖项，明确选择本程序的系统 OpenSSH profile", isOn: $systemSSH)
                                            .font(.caption)
                                    }
                                    .textFieldStyle(.roundedBorder)
                                }
                            } else {
                                Label(
                                    url.hasPrefix("http") ? "HTTPS 使用 macOS credential helper / Keychain；不绑定 SSH key" : "本地 bare target 无需网络认证",
                                    systemImage: "lock.shield"
                                )
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(20)
            }
            .accessibilityIdentifier("target-editor-scroll")

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                if let error {
                    Text(error).foregroundStyle(.red).font(.caption).accessibilityIdentifier("target-validation-error")
                }
                HStack {
                    Text("保存 \(selectedRefs.count) 个分支设置；源工作区配置与提交不会因保存规则而修改。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("取消") { dismiss() }
                    Button(model.targets.contains { $0.id == target.id } ? "保存设置" : "保存目标，继续推送") { save() }
                        .buttonStyle(.borderedProminent)
                        .disabled(selectedRefs.isEmpty || scanning || scanError != nil || model.isBusy)
                        .accessibilityIdentifier("save-target")
                }
            }
            .padding(18)
        }
        .frame(width: 1020, height: 800)
        .autocorrectionDisabled()
        .task(id: selectedRefs.joined(separator: "\0")) { await scanHistory() }
        .onChange(of: author) { _, _ in
            presetSavedFeedback = false
            if syncCommitterWithAuthor { mirrorAuthorToCommitter() }
            updateImportCandidates()
        }
        .onChange(of: committer) { _, newValue in
            if !isMirroringCommitter && syncCommitterWithAuthor && newValue != author {
                syncCommitterWithAuthor = false
            }
            updateImportCandidates()
        }
        .onChange(of: coAuthors) { _, _ in updateImportCandidates() }
    }

    private func mirrorAuthorToCommitter() {
        guard author.mode == "unify" || author.mode == "preserve" else {
            syncCommitterWithAuthor = false
            return
        }
        isMirroringCommitter = true
        committer.mode = author.mode
        committer.name = author.name
        committer.email = author.email
        DispatchQueue.main.async { isMirroringCommitter = false }
    }

    private func applyPreset(_ preset: IdentityPreset) {
        author.mode = "unify"
        author.name = preset.name
        author.email = preset.email
        if syncCommitterWithAuthor {
            mirrorAuthorToCommitter()
        }
        if let path = preset.sshKeyPath, !path.isEmpty, FileManager.default.fileExists(atPath: path) {
            keyPath = path
            fingerprint = preset.sshFingerprint
            sshMode = .fixed
        }
    }

    private func applyLocalDefaultImport() {
        let localA = repository?.localAuthor ?? inspection?.author ?? Identity(name: "", email: "")
        let localC = repository?.localCommitter ?? inspection?.committer ?? localA
        importAuthor.mode = "unify"
        importAuthor.name = localA.name
        importAuthor.email = localA.email
        importCommitter.mode = "unify"
        importCommitter.name = localC.name
        importCommitter.email = localC.email
    }

    private func applyReverseExportMapping() {
        let localA = repository?.localAuthor ?? inspection?.author ?? Identity(name: "", email: "")
        let localC = repository?.localCommitter ?? inspection?.committer ?? localA
        if author.mode == "unify", !author.name.isEmpty, !author.email.isEmpty, !localA.name.isEmpty, !localA.email.isEmpty {
            let exported = Identity(name: author.name, email: author.email)
            importAuthor.mode = "mapping"
            if let idx = importAuthor.rows.firstIndex(where: { $0.source == exported }) {
                importAuthor.rows[idx].name = localA.name
                importAuthor.rows[idx].email = localA.email
            } else {
                importAuthor.rows.append(IdentityMappingDraft(source: exported, destination: localA, editableSource: true))
            }
        }
        if committer.mode == "unify", !committer.name.isEmpty, !committer.email.isEmpty, !localC.name.isEmpty, !localC.email.isEmpty {
            let exportedC = Identity(name: committer.name, email: committer.email)
            importCommitter.mode = "mapping"
            if let idx = importCommitter.rows.firstIndex(where: { $0.source == exportedC }) {
                importCommitter.rows[idx].name = localC.name
                importCommitter.rows[idx].email = localC.email
            } else {
                importCommitter.rows.append(IdentityMappingDraft(source: exportedC, destination: localC, editableSource: true))
            }
        }
    }

    var selectedRefs: [String] { branches.filter(\.selected).map(\.sourceRef).sorted() }

    private var branchSelection: some View {
        SubtlePanel(padding: 10) {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text("勾选同步的本机分支")
                        .font(.system(size: 12, weight: .semibold))
                    Button("全部分支") {
                        for index in branches.indices { branches[index].selected = branches[index].exists }
                    }
                    .controlSize(.small)
                    .accessibilityIdentifier("select-all-branches")
                    Button("仅当前分支") {
                        let current = model.inspections[target.repositoryID]?.snapshot.branch ?? target.sourceRef
                        for index in branches.indices { branches[index].selected = branches[index].exists && branches[index].sourceRef == current }
                    }
                    .controlSize(.small)
                    .accessibilityIdentifier("select-current-branch")
                    Button("清空") {
                        for index in branches.indices { branches[index].selected = false }
                    }
                    .controlSize(.small)
                    Spacer()
                    Toggle("不同远端分支名", isOn: $customBranchNames)
                        .font(.caption)
                    Text("已选 \(selectedRefs.count) / \(branches.filter(\.exists).count)")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 7) {
                        ForEach($branches) { $branch in
                            HStack {
                                Toggle(branch.name, isOn: $branch.selected)
                                    .toggleStyle(.checkbox)
                                    .font(.system(.body, design: .monospaced))
                                    .accessibilityIdentifier("branch-\(branch.sourceRef)")
                                    .disabled(!branch.exists && !branch.selected)
                                if branch.sourceRef == model.inspections[target.repositoryID]?.snapshot.branch {
                                    StatusPill(text: "当前分支", tone: .neutral)
                                }
                                if !branch.exists {
                                    Text("本机分支已不存在，请取消选择")
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                }
                                Spacer()
                                if customBranchNames {
                                    Text("→").foregroundStyle(.secondary)
                                    TextField("远端分支名", text: $branch.targetName)
                                        .frame(width: 220)
                                        .disabled(!branch.selected)
                                        .accessibilityIdentifier("destination-\(branch.sourceRef)")
                                } else {
                                    Text("→ \(branch.name)")
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .padding(4)
                }
                .frame(height: min(160, max(44, CGFloat(branches.count) * 30)))
            }
            .textFieldStyle(.roundedBorder)
        }
    }

    func scanHistory() async {
        scanning = true; scanError = nil
        do {
            let existingRefs = selectedRefs.filter { ref in branches.first(where: { $0.sourceRef == ref })?.exists == true }
            let scan = try await model.core().scanBranchHistory(repositoryID: target.repositoryID, refs: existingRefs)
            try Task.checkCancellation()
            history = scan.history; historyCount = scan.commitCount
            author.include(candidates(role: "Author")); committer.include(candidates(role: "Committer")); coAuthors.include(candidates(role: "Co-Author"))
            updateImportCandidates(); scanning = false
        } catch {
            if !Task.isCancelled { scanning = false; scanError = error.localizedDescription }
        }
    }

    func candidates(role: String) -> [IdentityCandidate] {
        history.filter { $0.role == role }.map { IdentityCandidate(identity: $0.identity, count: $0.count) }
    }

    func updateImportCandidates() {
        func observed(_ role: IdentityRole) -> [IdentityCandidate] {
            let plans = model.syncPlans.filter { plan in members.contains { $0.id == plan.target.id } }
            let rows = plans.flatMap { $0.restore.identityPreview ?? [] }.filter { $0.role == role && $0.from != nil }
            return Dictionary(grouping: rows, by: { $0.from! }).map { IdentityCandidate(identity: $0.key, count: $0.value.reduce(0) { $0 + $1.commitCount }) }
        }
        func combined(_ projected: [IdentityCandidate], role: IdentityRole) -> [IdentityCandidate] {
            Dictionary(grouping: projected + observed(role), by: \.identity).map {
                IdentityCandidate(identity: $0.key, count: $0.value.map(\.count).max() ?? 0)
            }.sorted { $0.identity.display < $1.identity.display }
        }
        func projected(_ draft: TransformDraft, role: String) -> [IdentityCandidate] {
            let transform = (try? draft.value()) ?? .preserve
            let values = candidates(role: role).map { IdentityCandidate(identity: transform.apply($0.identity), count: $0.count) }
            return Dictionary(grouping: values, by: \.identity).map { IdentityCandidate(identity: $0.key, count: $0.value.reduce(0) { $0 + $1.count }) }
        }
        importAuthor.include(combined(projected(author, role: "Author"), role: .author))
        importCommitter.include(combined(projected(committer, role: "Committer"), role: .committer))
        let transform = (try? coAuthors.coAuthorValue()) ?? .preserve
        let projectedCoAuthors = candidates(role: "Co-Author").compactMap { candidate -> IdentityCandidate? in
            transform.apply(candidate.identity).map { IdentityCandidate(identity: $0, count: candidate.count) }
        }
        importCoAuthors.include(combined(projectedCoAuthors, role: .coAuthor))
    }

    func pickRemote() {
        let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.title = "选择本地 bare remote"
        if panel.runModal() == .OK, let chosen = panel.url { url = chosen.path }
    }

    func pickKey() {
        let panel = NSOpenPanel(); panel.title = "选择公钥 .pub（私钥不会读取）"; panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let chosen = panel.url else { return }
        Task {
            do {
                let candidate = try await model.core().ssh.publicCandidate(path: chosen.path)
                keyPath = candidate.keyPath ?? chosen.path; fingerprint = candidate.fingerprint; sshMode = .fixed
            } catch { self.error = error.localizedDescription }
        }
    }

    func bind(_ candidate: SSHCandidate) {
        if let path = candidate.keyPath { keyPath = path; fingerprint = candidate.fingerprint; sshMode = .fixed }
        else {
            Task {
                do {
                    let materialized = try await model.core().ssh.materializeAgentPublicKey(fingerprint: candidate.fingerprint)
                    keyPath = materialized.keyPath!; fingerprint = materialized.fingerprint; sshMode = .fixed
                } catch { self.error = error.localizedDescription }
            }
        }
    }

    func save() {
        error = nil
        do {
            _ = try TargetURL.parse(url)
            guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw BridgeError.invalid("请填写目标名") }
            guard !selectedRefs.isEmpty, branches.filter(\.selected).allSatisfy(\.exists) else { throw BridgeError.invalid("请至少勾选一个仍存在的本机分支") }
            let rules = IdentityRules(
                version: target.rules.version,
                author: try author.value(),
                committer: try committer.value(),
                importAuthor: try importAuthor.value(),
                importCommitter: try importCommitter.value(),
                coAuthors: try coAuthors.coAuthorValue(),
                importCoAuthors: try importCoAuthors.coAuthorValue()
            )
            let profile = SSHProfile(mode: sshMode, keyPath: keyPath.isEmpty ? nil : keyPath, publicFingerprint: fingerprint, useSystemSSH: systemSSH)
            let groupID = target.presentationID
            var updates: [PublishTarget] = [], destinationRefs: Set<String> = []
            for branch in branches {
                let existing = members.first { $0.sourceRef == branch.sourceRef }
                let wasSaved = existing.map { member in model.targets.contains { $0.id == member.id } } ?? false
                guard branch.selected || wasSaved else { continue }
                var saved = existing ?? PublishTarget(repositoryID: target.repositoryID, name: name, url: url, sourceRef: branch.sourceRef, targetRef: branch.sourceRef, rules: rules, groupID: groupID)
                saved.groupID = groupID; saved.name = name; saved.url = url; saved.enabled = branch.selected
                saved.targetRef = customBranchNames ? branch.targetRef : branch.sourceRef
                if branch.selected {
                    guard destinationRefs.insert(saved.targetRef).inserted else { throw BridgeError.invalid("两个分支不能发布到同一个远端分支名") }
                }
                saved.rules = rules; saved.rules.version = existing?.rules.version ?? rules.version; saved.ssh = profile
                updates.append(saved)
            }
            // Also update any pending unapplied remote-only branch members in this group so import identity edits apply to them too!
            for pending in members where !updates.contains(where: { $0.id == pending.id }) && model.targets.contains(where: { $0.id == pending.id }) {
                var updatedPending = pending
                updatedPending.groupID = groupID
                updatedPending.name = name
                updatedPending.url = url
                updatedPending.rules = rules
                updatedPending.rules.version = pending.rules.version
                updatedPending.ssh = profile
                updates.append(updatedPending)
            }
            let updateIDs = Set(updates.map(\.id))
            let occupied = try Set(model.targets.filter { $0.enabled && !updateIDs.contains($0.id) }.map { try TargetURL.normalized($0.url) + "#" + $0.targetRef })
            for saved in updates where saved.enabled {
                guard !occupied.contains(try TargetURL.normalized(saved.url) + "#" + saved.targetRef) else {
                    throw BridgeError.invalid("此远端分支已由另一个启用目标使用，请调整目标分支名或停用重复配置")
                }
            }
            model.saveTargetConfiguration(updates) { self.error = $0.localizedDescription }
        } catch { self.error = error.localizedDescription }
    }
}

struct RepositoryEditor: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    let repository: RepositoryRecord
    @State private var sourceRef: String
    @State private var authorName: String
    @State private var authorEmail: String
    @State private var committerName: String
    @State private var committerEmail: String
    @State private var error: String?

    init(repository: RepositoryRecord) {
        self.repository = repository
        _sourceRef = State(initialValue: repository.sourceRef)
        _authorName = State(initialValue: repository.localAuthor?.name ?? "")
        _authorEmail = State(initialValue: repository.localAuthor?.email ?? "")
        _committerName = State(initialValue: repository.localCommitter?.name ?? "")
        _committerEmail = State(initialValue: repository.localCommitter?.email ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetTitle(title: "本机分支与合并默认身份", subtitle: "保存到应用状态；源工作区的 user.name/email 与 Author/Committer 配置保持原样。")
            HStack {
                TextField("Source ref", text: $sourceRef)
                    .font(.system(.body, design: .monospaced))
                if let branches = model.inspections[repository.id]?.branches, !branches.isEmpty {
                    Menu("选择已有分支") {
                        ForEach(branches, id: \.self) { branch in Button(branch) { sourceRef = branch } }
                    }
                    .fixedSize()
                }
            }
            SurfaceCard(padding: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("本机默认 Author")
                            .font(.system(size: 12.5, weight: .semibold))
                        Spacer()
                        Button("同步到 Committer") {
                            committerName = authorName
                            committerEmail = authorEmail
                        }
                        .controlSize(.small)
                    }
                    HStack {
                        TextField("姓名", text: $authorName)
                        TextField("邮箱", text: $authorEmail).font(.system(.body, design: .monospaced))
                    }
                }
            }
            SurfaceCard(padding: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("本机默认 Committer")
                        .font(.system(size: 12.5, weight: .semibold))
                    HStack {
                        TextField("姓名", text: $committerName)
                        TextField("邮箱", text: $committerEmail).font(.system(.body, design: .monospaced))
                    }
                }
            }
            Text("新建发布目标会默认采用这些本机恢复身份；已有目标的导入规则保持各自独立设置。")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let error { Text(error).foregroundStyle(.red).font(.caption) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("保存应用默认值") {
                    do {
                        let author = Identity(name: authorName, email: authorEmail)
                        let committer = Identity(name: committerName, email: committerEmail)
                        try author.validate(); try committer.validate()
                        var saved = repository; saved.sourceRef = fullRef(sourceRef); saved.localAuthor = author; saved.localCommitter = committer
                        model.saveRepository(saved)
                    } catch { self.error = error.localizedDescription }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(24)
        .frame(width: 680)
    }
}

struct BatchRulesEditor: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var selected: Set<UUID> = []
    @State private var author = TransformDraft(.preserve)
    @State private var committer = TransformDraft(.preserve)
    @State private var syncCommitter = true
    @State private var coAuthors = TransformDraft(coAuthors: .preserve)
    @State private var applyCoAuthors = false
    @State private var template = ""
    @State private var error: String?
    @State private var scanning = false
    var groups: [TargetGroup] { model.targetGroups().filter { model.checkedIDs.contains($0.primary.repositoryID) && !$0.enabled.isEmpty } }

    var body: some View {
        VStack(spacing: 16) {
            SheetTitle(title: "批量编辑待执行规则", subtitle: "按仓库 × 目标逐项生成保存；SSH 绑定与导入身份保持各目标独立配置。")
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    SurfaceCard(padding: 14) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("选择要批量更新的目标组")
                                .font(.system(size: 13, weight: .semibold))
                            ForEach(groups) { group in
                                Toggle(isOn: Binding(get: { selected.contains(group.id) }, set: { if $0 { selected.insert(group.id) } else { selected.remove(group.id) } })) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("\(model.repositories.first { $0.id == group.primary.repositoryID }?.name ?? "") / \(group.primary.name) · \(group.enabled.count) 个分支")
                                            .fontWeight(.medium)
                                        Text(expandedURL(group.primary) + " → " + group.enabled.map(\.targetBranch).joined(separator: "、"))
                                            .font(.system(.caption, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                    }
                                }
                                .toggleStyle(.checkbox)
                            }
                            if scanning {
                                HStack { ProgressView().controlSize(.small); Text("正在读取选中目标的完整分支身份…").font(.caption) }
                            }
                        }
                    }

                    SurfaceCard(padding: 14) {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Text("批量导出身份")
                                    .font(.system(size: 13, weight: .semibold))
                                Spacer()
                                Toggle("Committer 跟随 Author", isOn: $syncCommitter)
                                    .toggleStyle(.checkbox)
                                    .font(.caption)
                            }
                            HStack(alignment: .top, spacing: 12) {
                                TransformEditor(title: "导出 Author", draft: $author, identifier: "batch-author")
                                TransformEditor(title: "导出 Committer", draft: $committer, identifier: "batch-committer")
                            }
                            Toggle("同时修改选中目标的 Co-Author 发布规则", isOn: $applyCoAuthors)
                                .accessibilityIdentifier("batch-edit-coauthors")
                            if applyCoAuthors {
                                TransformEditor(title: "导出 Co-Author 协作者", draft: $coAuthors, identifier: "batch-coauthor", isCoAuthor: true)
                            }
                            TextField("可选 URL 模板，例如 git@host:team/{repoName}.git；留空保留现有 URL", text: $template)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.body, design: .monospaced))
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: .infinity)

            if let error { Text(error).foregroundStyle(.red).font(.caption) }
            HStack {
                Text("精确命中数、OID 与签名影响将在隔离 Push 计划中展示。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("取消") { dismiss() }
                Button("保存选中目标") { save() }
                    .buttonStyle(.borderedProminent)
                    .disabled(selected.isEmpty || scanning || model.isBusy)
            }
        }
        .padding(24)
        .frame(width: 1000, height: 760)
        .autocorrectionDisabled()
        .onAppear { selected = Set(groups.map(\.id)) }
        .onChange(of: author) { _, newValue in
            if syncCommitter && (newValue.mode == "unify" || newValue.mode == "preserve") {
                committer.mode = newValue.mode
                committer.name = newValue.name
                committer.email = newValue.email
            }
        }
        .task(id: selected.map(\.uuidString).sorted().joined(separator: ",")) { await scanHistory() }
    }

    func scanHistory() async {
        scanning = true; error = nil
        do {
            let chosen = groups.filter { selected.contains($0.id) }.flatMap(\.enabled)
            var history: [HistoryIdentity] = []
            for (repositoryID, targets) in Dictionary(grouping: chosen, by: \.repositoryID) {
                let scan = try await model.core().scanBranchHistory(repositoryID: repositoryID, refs: targets.map(\.sourceRef))
                history += scan.history
            }
            try Task.checkCancellation()
            func candidates(_ role: String) -> [IdentityCandidate] {
                Dictionary(grouping: history.filter { $0.role == role }, by: \.identity)
                    .map { IdentityCandidate(identity: $0.key, count: $0.value.reduce(0) { $0 + $1.count }) }
                    .sorted { $0.identity.display < $1.identity.display }
            }
            author.include(candidates("Author")); committer.include(candidates("Committer")); coAuthors.include(candidates("Co-Author")); scanning = false
        } catch {
            if !Task.isCancelled { scanning = false; self.error = error.localizedDescription }
        }
    }

    func expandedURL(_ target: PublishTarget) -> String {
        if template.isEmpty { return target.url }
        let name = model.repositories.first { $0.id == target.repositoryID }?.name ?? ""
        let component = template.hasPrefix("http") ? name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name : name
        return template.replacingOccurrences(of: "{repoName}", with: component)
    }

    func save() {
        do {
            let authorValue = try author.value(), committerValue = try committer.value()
            var changes: [PublishTarget] = [], destinations: Set<String> = []
            for var target in model.targets where model.checkedIDs.contains(target.repositoryID) && selected.contains(target.presentationID) {
                target.url = expandedURL(target); _ = try TargetURL.parse(target.url)
                if target.enabled {
                    guard destinations.insert(try TargetURL.normalized(target.url) + "#" + target.targetRef).inserted else {
                        throw BridgeError.invalid("模板展开后有两个目标指向同一 URL/ref，请逐项调整")
                    }
                }
                target.rules.author = authorValue; target.rules.committer = committerValue
                if applyCoAuthors { target.rules.coAuthors = try coAuthors.coAuthorValue() }
                changes.append(target)
            }
            let updates = changes
            model.perform("批量保存目标规则", onFailure: { self.error = $0.localizedDescription }) {
                _ = try await model.core().saveTargets(updates)
                model.showBatchRules = false
            }
        } catch { self.error = error.localizedDescription }
    }
}

struct RemoteEditor: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    let draft: RemoteDraft
    @State private var fetch: String
    @State private var push: String

    init(draft: RemoteDraft) {
        self.draft = draft
        _fetch = State(initialValue: draft.fetch.joined(separator: "\n"))
        _push = State(initialValue: draft.push.joined(separator: "\n"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetTitle(title: "独立编辑 source remote：\(draft.name)", subtitle: "每行一个 URL；下一步展示 old/new 并复核整批工作区，再由你明确应用。")
            Text("Fetch URLs").font(.headline)
            TextEditor(text: $fetch)
                .font(.system(.body, design: .monospaced))
                .frame(height: 100)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12)))
            Text("显式 Push URLs").font(.headline)
            TextEditor(text: $push)
                .font(.system(.body, design: .monospaced))
                .frame(height: 100)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12)))
            Text("Push URLs 留空表示移除显式 pushurl，Git 将采用 fetch URL。分支、工作文件、index 和 identity 保留；此动作不会执行 push。")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("查看更新计划") {
                    model.prepareRemoteEdit(draft, fetch: fetch.split(separator: "\n").map(String.init), push: push.split(separator: "\n").map(String.init))
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(width: 800)
    }
}

func fullRef(_ value: String) -> String { value.hasPrefix("refs/") ? value : "refs/heads/" + value }

struct SheetTitle: View {
    let title: String
    let subtitle: String
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.title3.bold())
            Text(subtitle).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 22)
        .padding(.vertical, 16)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
    }
}
