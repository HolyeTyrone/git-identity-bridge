import SwiftUI
import GitBridgeCore
import GitBridgeWorkflow

struct HandoffSettingsHost: View {
    @Environment(AppState.self) private var app
    let scope: HandoffScope
    let peerID: UUID
    let thenSend: Bool
    var body: some View {
        HandoffSettingsSheet(form: HandoffSettingsForm(scope: scope, peerID: peerID, library: app.library), thenSend: thenSend)
    }
}

/// Scope × peer settings: defaults on top (copied from the peer the first time), one row per repository.
struct HandoffSettingsSheet: View {
    @Environment(AppState.self) private var app
    @Environment(IdentityPresetStore.self) private var presets
    @Environment(\.dismiss) private var dismiss
    @State private var form: HandoffSettingsForm
    let thenSend: Bool
    @State private var loaded = false
    @State private var error: String?
    @State private var migrations: [RepositoryRecord]?
    @State private var advanced: AdvancedTarget?
    @State private var identityFor: AdvancedTarget?
    @State private var checking = false
    @State private var trust: HostTrustPlan?

    struct AdvancedTarget: Identifiable { var id: UUID }

    init(form: HandoffSettingsForm, thenSend: Bool) {
        _form = State(initialValue: form)
        self.thenSend = thenSend
    }

    private var peerName: String { form.peer?.name ?? "另一台电脑" }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "交接设置", systemImage: "slider.horizontal.3", tone: .override, scopePill: "\(scopeName) → \(peerName)") {
                HStack(spacing: 5) {
                    Circle().fill(Color.purple).frame(width: 7, height: 7)
                    Text("紫色表示单独设置").font(.caption).foregroundStyle(.secondary)
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                if !loaded {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 220)
                } else if form.defaults != nil {
                    Card(tone: .subtle) { defaultsSection }
                    rowsSection
                }
                if let migrations, !migrations.isEmpty {
                    Card(tone: .warning, padding: 10) {
                        HStack(spacing: 8) {
                            ToneIconBadge(systemImage: "exclamationmark.triangle", tone: .warning, size: 24)
                            Text("下次交给 \(peerName) 需要覆盖确认：\(migrations.map(\.name).joined(separator: "、"))")
                                .font(.callout)
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("migration-notice")
                }
                ErrorLine(text: error)
            }
            .padding(20)
            Divider()
            HStack {
                Button(checking ? "检查中…" : "检查连接") { check() }
                    .disabled(form.hasUnsavedChanges || checking || !loaded)
                    .help(form.hasUnsavedChanges ? "先保存再检查" : "只读检查每个仓库的地址和认证")
                    .accessibilityIdentifier("handoff-check-connection")
                ShieldNote("私钥与密码均由系统保管")
                    .padding(.leading, 8)
                Spacer()
                if migrations?.isEmpty == false && !form.hasUnsavedChanges {
                    Button("完成") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("handoff-done")
                } else {
                    Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("保存") { save() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .disabled(!loaded || !form.canSave || app.tasks.isBusy)
                        .accessibilityIdentifier("handoff-save")
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            .background(.bar)
        }
        .frame(minWidth: 1060, minHeight: 650)
        .task { await load() }
        .sheet(item: $advanced) { target in HandoffAdvancedPanel(form: form, repositoryID: target.id) }
        .sheet(item: $identityFor) { target in LocalIdentitySheet(form: form, repositoryID: target.id) }
        .sheet(item: $trust) { plan in HostTrustSheet(plan: plan) }
    }

    private var scopeName: String {
        switch form.scope {
        case .project(let id): app.library.projects.first { $0.id == id }?.name ?? "项目"
        case .repository(let id): app.library.repositories.first { $0.id == id }?.name ?? "仓库"
        }
    }

    private var settings: Binding<HandoffSettings> {
        Binding(get: { form.defaults?.settings ?? HandoffSettings(author: Identity(name: "", email: "")) }, set: { form.defaults?.settings = $0 })
    }

    private var availablePresets: [IdentityPreset] {
        presets.merged(with: form.peer?.extraIdentities ?? [])
    }

    private var defaultsSection: some View {
        let sampleURL = form.defaults?.settings.expandURL(repositoryName: "repo")
        return Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 9) {
            GridRow {
                Text("\(peerName) 上的作者").foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    IdentityFields(identity: settings.author, identifier: "defaults-author", presets: availablePresets)
                    Toggle("提交者同作者", isOn: Binding(get: { settings.wrappedValue.committer == nil },
                                                    set: { settings.wrappedValue.committer = $0 ? nil : settings.wrappedValue.author }))
                        .fixedSize()
                }
            }
            if settings.wrappedValue.committer != nil {
                GridRow {
                    Text("提交者").foregroundStyle(.secondary)
                    IdentityFields(identity: Binding(get: { settings.wrappedValue.committer ?? settings.wrappedValue.author }, set: { settings.wrappedValue.committer = $0 }),
                                   identifier: "defaults-committer", presets: availablePresets)
                }
            }
            GridRow(alignment: .top) {
                Text("取回时还原为").foregroundStyle(.secondary).padding(.top, 4)
                RestorePicker(
                    selection: Binding(get: { settings.wrappedValue.restore }, set: { settings.wrappedValue.restore = $0 ?? .localDefault }),
                    presets: availablePresets,
                    identifier: "defaults-restore"
                )
            }
            GridRow {
                Text("地址模板").foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    if let pill = Presentation.transportPill(for: sampleURL) { StatusCapsule(pill) }
                    TextField("git@host:team/{仓库名}.git", text: Binding(get: { Presentation.displayTemplate(settings.wrappedValue.urlTemplate) },
                                                                         set: { settings.wrappedValue.urlTemplate = Presentation.storedTemplate($0) }))
                        .textFieldStyle(.roundedBorder)
                        .font(.callout.monospaced())
                        .accessibilityIdentifier("defaults-url-template")
                }
            }
            GridRow(alignment: .top) {
                Text("认证").foregroundStyle(.secondary).padding(.top, 4)
                TransportAuthPicker(
                    profile: settings.ssh,
                    url: sampleURL,
                    matchEmail: settings.wrappedValue.author.email,
                    engine: app.engine,
                    identifier: "defaults-ssh",
                    isTemplate: true
                )
            }
        }
    }

    private var rowsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text("参与").frame(width: 32, alignment: .leading)
                Text("仓库").frame(width: 120, alignment: .leading)
                Text("\(peerName) 上的地址").frame(minWidth: 220, maxWidth: .infinity, alignment: .leading)
                Text("分支").frame(width: 80, alignment: .leading)
                Text("\(peerName) 上的作者").frame(width: 108, alignment: .leading)
                Text("取回身份").frame(width: 108, alignment: .leading)
                Text("认证与连接").frame(width: 146, alignment: .leading)
                Text("").frame(width: 58)
            }
            .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Color.primary.opacity(0.035))
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(form.rows.indices, id: \.self) { index in
                        row(index)
                        if index < form.rows.count - 1 { Divider().padding(.horizontal, 12) }
                    }
                }
            }
        }
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75))
    }

    @ViewBuilder private func row(_ index: Int) -> some View {
        let row = form.rows[index], name = row.repository.name
        let effectiveSSH = row.draft.ssh ?? form.defaults?.settings.ssh ?? SSHProfile()
        let effectiveURL = form.effectiveURL(row)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Toggle("", isOn: Binding(get: { form.rows[index].draft.participates }, set: { form.rows[index].draft.participates = $0 }))
                    .labelsHidden().toggleStyle(.checkbox).frame(width: 32, alignment: .leading)
                    .accessibilityIdentifier("handoff-participate-\(name)")
                Text(name).fontWeight(.medium).lineLimit(1).frame(width: 120, alignment: .leading)
                HStack(spacing: 3) {
                    TextField(form.defaults?.settings.expandURL(repositoryName: name) ?? "地址",
                              text: Binding(get: { form.rows[index].draft.url ?? "" }, set: { form.rows[index].draft.url = $0.isEmpty ? nil : $0 }))
                        .textFieldStyle(.roundedBorder)
                        .font(.callout.monospaced())
                        .foregroundStyle(row.draft.url == nil ? Color.primary : Color.purple)
                        .accessibilityIdentifier("handoff-url-\(name)")
                    Menu {
                        Button("使用地址模板") { form.rows[index].draft.url = nil }
                        if !row.sourceRemoteURLs.isEmpty {
                            Menu("从源 remote 填入") {
                                ForEach(row.sourceRemoteURLs, id: \.self) { url in Button(Redactor.clean(url)) { form.rows[index].draft.url = url } }
                            }
                        }
                        Button("选择本机裸仓库…") {
                            if let url = AppActions.chooseFolders(title: "选择本机裸仓库", multiple: false).first { form.rows[index].draft.url = url.path }
                        }
                    } label: { Image(systemName: "chevron.down") }
                    .menuStyle(.borderlessButton).fixedSize()
                }
                .frame(minWidth: 220, maxWidth: .infinity)
                BranchChip(name: branchSummary(row)).frame(width: 80, alignment: .leading)
                Text(authorSummary(row))
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .foregroundStyle(row.draft.exportRules == nil ? Color.primary : Color.purple)
                    .background(row.draft.exportRules == nil ? Color.primary.opacity(0.055) : Color.purple.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .frame(width: 108, alignment: .leading)
                Button { advanced = AdvancedTarget(id: row.id) } label: {
                    Text(restoreSummary(row))
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .foregroundStyle(row.draft.restore == nil ? Color.primary : Color.purple)
                        .background(row.draft.restore == nil ? Color.primary.opacity(0.055) : Color.purple.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("点击打开仓库配置调整取回身份")
                .frame(width: 108, alignment: .leading)
                connection(row, url: effectiveURL, ssh: effectiveSSH, isOverridden: row.draft.ssh != nil)
                    .frame(width: 146, alignment: .leading)
                Button("配置…") { advanced = AdvancedTarget(id: row.id) }
                    .controlSize(.small)
                    .frame(width: 58)
                    .accessibilityIdentifier("handoff-advanced-\(name)")
            }
            if let problem = form.problems[row.id] {
                HStack(spacing: 8) {
                    Text(problem).font(.caption).foregroundStyle(.red)
                    if problem == "缺少本机身份" {
                        Button("设置本机身份") { identityFor = AdvancedTarget(id: row.id) }.controlSize(.small)
                    }
                }
                .padding(.leading, 44)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .opacity(row.draft.participates ? 1 : 0.52)
    }

    private func branchSummary(_ row: HandoffRow) -> String {
        guard row.draft.participates else { return "—" }
        if row.draft.branchMode == .all { return "全部" }
        if row.draft.selectedBranches.count == 1 { return Presentation.branch(row.draft.selectedBranches[0]) }
        return "\(row.draft.selectedBranches.count) 分支"
    }

    private func authorSummary(_ row: HandoffRow) -> String {
        guard let rules = row.draft.exportRules else { return form.defaults?.settings.author.name ?? "" }
        switch rules.author {
        case .unify(let identity): return identity.name
        case .mapping: return "逐个映射"
        case .preserve: return "保留"
        }
    }

    private func restoreSummary(_ row: HandoffRow) -> String {
        guard row.draft.participates else { return "—" }
        let effective = row.draft.restore ?? form.defaults?.settings.restore ?? .localDefault
        switch effective {
        case .localDefault: return row.repository.localAuthor?.name ?? "本机默认"
        case .reverseMapping: return "按映射反向"
        case .preserve: return "保留原样"
        case .identity(let identity): return identity.name.isEmpty ? "指定身份" : identity.name
        case .explicit: return "自定义规则"
        }
    }

    @ViewBuilder private func connection(_ row: HandoffRow, url: String?, ssh: SSHProfile, isOverridden: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(Presentation.authSummary(url: url, ssh: ssh))
                .font(.caption2)
                .foregroundStyle(isOverridden ? Color.purple : Color.secondary)
                .lineLimit(1)
            if let failure = form.connectionErrors[row.id] {
                StatusCapsule(Pill("连接失败", .danger)).help(failure)
                if isSSH(row) {
                    Button("核对主机指纹…") { verifyHost(row) }.controlSize(.small).buttonStyle(.link)
                }
            } else if let result = form.diagnostics[row.id] {
                StatusCapsule(Pill(result.readAccess ? "可以读取" : "无法读取", result.readAccess ? .success : .danger))
                    .help(([result.detail] + result.acceptedFingerprints).joined(separator: "\n"))
            }
        }
    }

    private func isSSH(_ row: HandoffRow) -> Bool {
        guard let url = form.effectiveURL(row), case .ssh? = try? TargetURL.parse(url) else { return false }
        return true
    }

    private func verifyHost(_ row: HandoffRow) {
        guard let peer = form.peer, let target = app.library.targets(repositoryID: row.id, peer: peer).first(where: \.enabled) else { return }
        Task {
            do { trust = try await app.engine.ssh.scanHost(target: target) }
            catch { self.error = Redactor.clean(error.localizedDescription) }
        }
    }

    private func load() async {
        do { try await form.load() } catch { self.error = Redactor.clean(error.localizedDescription) }
        loaded = true
    }

    private func check() {
        checking = true
        Task { await form.checkConnections(); checking = false }
    }

    private func save() {
        error = nil
        Task {
            let ok = await app.tasks.perform("保存交接设置") { self.migrations = try await form.save() }
            guard ok else { error = app.tasks.lastError; app.tasks.clearError(); return }
            if thenSend { app.startSend() }
            else if migrations?.isEmpty ?? true { dismiss() }
        }
    }
}

/// 「设置本机身份」 from a settings row whose restore uses the local identity.
struct LocalIdentitySheet: View {
    @Environment(AppState.self) private var app
    @Environment(IdentityPresetStore.self) private var presets
    @Environment(\.dismiss) private var dismiss
    let form: HandoffSettingsForm
    let repositoryID: UUID
    @State private var author = Identity(name: "", email: "")
    @State private var committer = Identity(name: "", email: "")
    @State private var error: String?

    private var repoName: String { form.rows.first { $0.id == repositoryID }?.repository.name ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "本机身份", systemImage: "person", tone: .incoming, scopePill: repoName)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
                    GridRow { Text("作者"); IdentityFields(identity: $author, identifier: "local-author", presets: presets.saved) }
                    GridRow { Text("提交者"); IdentityFields(identity: $committer, identifier: "local-committer", presets: presets.saved) }
                }
                ErrorLine(text: error)
            }
            .padding(20)
            Divider()
            HStack {
                ShieldNote("不修改仓库 git config")
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    Task {
                        do {
                            try author.validate(); try committer.validate()
                            try await form.setLocalIdentity(repositoryID: repositoryID, author: author, committer: committer)
                            dismiss()
                        } catch { self.error = Redactor.clean(error.localizedDescription) }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("local-identity-save")
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            .background(.bar)
        }
        .frame(width: 540)
        .onAppear {
            let inspection = app.library.inspections[repositoryID]
            author = inspection?.author ?? author
            committer = inspection?.committer ?? inspection?.author ?? committer
        }
    }
}
