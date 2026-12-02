import SwiftUI
import GitBridgeCore
import GitBridgeWorkflow

/// Automatic (system OpenSSH / agent) or a fixed key chosen from local candidates; shows fingerprints only.
struct SSHKeyPicker: View {
    @Binding var profile: SSHProfile
    let engine: BridgeEngine
    var identifier = "ssh"
    var accepted: [String] = []
    @State private var candidates: [SSHCandidate] = []
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("SSH", selection: $profile.mode) {
                Text("自动").tag(SSHProfile.Mode.automatic)
                Text("固定 key").tag(SSHProfile.Mode.fixed)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .help("自动：系统 OpenSSH 与 ssh-agent 选择 key；固定：只用选定的 key")
            .accessibilityIdentifier("\(identifier)-mode")
            if profile.mode == .fixed {
                HStack {
                    Menu(profile.publicFingerprint ?? "选择 key") {
                        ForEach(candidates) { candidate in
                            Button("\(candidate.description) · \(candidate.fingerprint)") { choose(candidate) }
                        }
                        Divider()
                        Button("选择公钥文件…") { pickPublicKey() }
                    }
                    .fixedSize()
                    .accessibilityIdentifier("\(identifier)-key")
                    if let path = profile.keyPath { Text(path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                }
            }
            if !accepted.isEmpty {
                Text("服务器最近接受：\(accepted.joined(separator: "、"))").font(.caption).foregroundStyle(.secondary)
            }
            ErrorLine(text: error)
        }
        .task(id: profile.mode) {
            if profile.mode == .fixed, candidates.isEmpty { candidates = (try? await engine.ssh.candidates()) ?? [] }
        }
    }

    private func choose(_ candidate: SSHCandidate) {
        if let path = candidate.keyPath {
            profile.keyPath = path; profile.publicFingerprint = candidate.fingerprint
            return
        }
        Task {
            do {
                let materialized = try await engine.ssh.materializeAgentPublicKey(fingerprint: candidate.fingerprint)
                profile.keyPath = materialized.keyPath; profile.publicFingerprint = materialized.fingerprint
            } catch { self.error = Redactor.clean(error.localizedDescription) }
        }
    }

    private func pickPublicKey() {
        guard let url = AppActions.chooseFile(title: "选择公钥 .pub（不会读取私钥）") else { return }
        Task {
            do {
                let candidate = try await engine.ssh.publicCandidate(path: url.path)
                profile.keyPath = candidate.keyPath ?? url.path; profile.publicFingerprint = candidate.fingerprint
            } catch { self.error = Redactor.clean(error.localizedDescription) }
        }
    }
}

/// How received commits get their identity back. Stored as a mode, not as the expanded identity.
struct RestorePicker: View {
    @Binding var selection: RestoreMode?
    var includeFollow = false
    var includeReverse = false
    var identifier: String

    private enum Choice: Hashable { case follow, localDefault, reverse, preserve, identity, explicit }

    private var choice: Binding<Choice> {
        Binding(get: {
            switch selection {
            case nil: .follow
            case .localDefault?: .localDefault
            case .reverseMapping?: .reverse
            case .preserve?: .preserve
            case .identity?: .identity
            case .explicit?: .explicit
            }
        }, set: { choice in
            switch choice {
            case .follow: selection = nil
            case .localDefault: selection = .localDefault
            case .reverse: selection = .reverseMapping
            case .preserve: selection = .preserve
            case .identity: if case .identity? = selection {} else { selection = .identity(Identity(name: "", email: "")) }
            case .explicit: break
            }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("取回时还原为", selection: choice) {
                if includeFollow { Text("跟随默认").tag(Choice.follow) }
                Text("本机默认身份").tag(Choice.localDefault)
                if includeReverse { Text("按映射反向").tag(Choice.reverse) }
                Text("保留原样").tag(Choice.preserve)
                Text("指定身份").tag(Choice.identity)
                if case .explicit? = selection { Text("单独设置（保留现有规则）").tag(Choice.explicit) }
            }
            .labelsHidden().fixedSize()
            .accessibilityIdentifier(identifier)
            if case .identity(let identity)? = selection {
                IdentityFields(identity: Binding(get: { identity }, set: { selection = .identity($0) }), identifier: "\(identifier)-identity")
            }
        }
    }
}

struct AddPeerHost: View {
    let then: HandoffScope?
    var body: some View { AddPeerSheet(then: then) }
}

struct AddPeerSheet: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    let then: HandoffScope?
    @State private var presets = IdentityPresetStore()
    @State private var name = ""
    @State private var author = Identity(name: "", email: "")
    @State private var committerSame = true
    @State private var committer = Identity(name: "", email: "")
    @State private var template = ""
    @State private var ssh = SSHProfile()
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("添加电脑").font(.title3.weight(.semibold))
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow { Text("名称"); TextField("例如：家里的 MacBook", text: $name).textFieldStyle(.roundedBorder).accessibilityIdentifier("peer-name") }
                GridRow { Text("作者"); IdentityFields(identity: $author, identifier: "peer-author", presets: presets.saved) }
                GridRow { Text(""); Toggle("提交者同作者", isOn: $committerSame).accessibilityIdentifier("peer-committer-same") }
                if !committerSame { GridRow { Text("提交者"); IdentityFields(identity: $committer, identifier: "peer-committer") } }
                GridRow {
                    Text("地址模板")
                    VStack(alignment: .leading, spacing: 4) {
                        TextField("git@host:team/{仓库名}.git", text: $template).textFieldStyle(.roundedBorder).accessibilityIdentifier("peer-url-template")
                        if let sample = sample { Text("示例：\(sample)").font(.caption).foregroundStyle(.secondary) }
                    }
                }
                GridRow { Text("SSH"); SSHKeyPicker(profile: $ssh, engine: app.engine) }
            }
            ErrorLine(text: error)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("添加") { save() }.keyboardShortcut(.defaultAction).disabled(app.tasks.isBusy).accessibilityIdentifier("peer-save")
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    private var sample: String? {
        HandoffSettings(author: author, urlTemplate: Presentation.storedTemplate(template)).expandURL(repositoryName: "示例仓库")
    }

    private func save() {
        let peer = PeerProfile(name: name.trimmingCharacters(in: .whitespaces),
                               initial: HandoffSettings(author: author, committer: committerSame ? nil : committer, restore: .localDefault,
                                                        urlTemplate: Presentation.storedTemplate(template.trimmingCharacters(in: .whitespaces)), ssh: ssh))
        do { try peer.validate() } catch { self.error = Redactor.clean(error.localizedDescription); return }
        if app.library.peers.contains(where: { $0.name == peer.name }) { error = "已有同名电脑"; return }
        Task {
            let ok = await app.tasks.perform("添加电脑") { try await app.library.savePeer(peer) }
            guard ok else { error = app.tasks.lastError; app.tasks.clearError(); return }
            if let then {
                app.setPeer(peer.id, for: then)
                app.sheet = .handoffSettings(then, peerID: peer.id, thenSend: true)
            } else {
                app.selection = .peer(peer.id)
                dismiss()
            }
        }
    }
}

struct PeerHost: View {
    let peerID: UUID
    var body: some View { PeerPage(peerID: peerID).id(peerID) }
}

/// A peer's initial values for new scopes; existing scopes change only when the user asks.
struct PeerPage: View {
    @Environment(AppState.self) private var app
    let peerID: UUID
    @State private var presets = IdentityPresetStore()
    @State private var draft: PeerProfile?
    @State private var committerSame = true
    @State private var template = ""
    @State private var usages: [HandoffScopeUsage] = []
    @State private var applyFollowing = false
    @State private var notice: String?
    @State private var error: String?
    @State private var connections: [String] = []
    @State private var trust: HostTrustPlan?

    private var saved: PeerProfile? { app.library.peers.first { $0.id == peerID } }
    private var following: [HandoffScopeUsage] { usages.filter { !$0.followingRepositoryIDs.isEmpty } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let binding = draftBinding { form(binding) }
                usageSection
                if !following.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("同时更新 \(following.count) 个范围中跟随默认的仓库", isOn: $applyFollowing).accessibilityIdentifier("peer-apply-following")
                        Text(followingNames).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let notice {
                    Label(notice, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).accessibilityIdentifier("migration-notice")
                }
                ForEach(connections, id: \.self) { Text($0).font(.callout).textSelection(.enabled) }
                ErrorLine(text: error)
                HStack {
                    Spacer()
                    Button("保存") { save() }.keyboardShortcut("s").disabled(app.tasks.isBusy || draft == nil).accessibilityIdentifier("peer-page-save")
                }
            }
            .padding(24)
            .frame(maxWidth: 760, alignment: .leading)
        }
        .navigationTitle(saved?.name ?? "电脑")
        .toolbar {
            ToolbarItem {
                Menu {
                    Button("检查全部连接") { checkAll() }
                    Button("核对主机指纹") { verifyHost() }
                    Divider()
                    Button("删除…") { delete() }.disabled(!(saved?.bindings.isEmpty ?? true))
                } label: { Image(systemName: "ellipsis.circle") }
                .accessibilityIdentifier("peer-more")
            }
        }
        .sheet(item: $trust) { plan in HostTrustSheet(plan: plan) }
        .task { await load() }
    }

    private var draftBinding: Binding<PeerProfile>? {
        guard draft != nil else { return nil }
        return Binding(get: { draft! }, set: { draft = $0 })
    }

    private func form(_ peer: Binding<PeerProfile>) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
            GridRow { Text("名称"); TextField("名称", text: peer.name).textFieldStyle(.roundedBorder).accessibilityIdentifier("peer-name") }
            GridRow { Text("默认作者"); IdentityFields(identity: peer.initial.author, identifier: "peer-author", presets: presets.saved) }
            GridRow { Text(""); Toggle("提交者同作者", isOn: $committerSame).accessibilityIdentifier("peer-committer-same") }
            if !committerSame {
                GridRow {
                    Text("提交者")
                    IdentityFields(identity: Binding(get: { peer.wrappedValue.initial.committer ?? peer.wrappedValue.initial.author },
                                                     set: { peer.wrappedValue.initial.committer = $0 }), identifier: "peer-committer")
                }
            }
            GridRow { Text("取回时还原为"); RestorePicker(selection: Binding(get: { peer.wrappedValue.initial.restore }, set: { peer.wrappedValue.initial.restore = $0 ?? .localDefault }), identifier: "peer-restore") }
            GridRow {
                Text("地址模板")
                VStack(alignment: .leading, spacing: 4) {
                    TextField("git@host:team/{仓库名}.git", text: $template).textFieldStyle(.roundedBorder).accessibilityIdentifier("peer-url-template")
                    if let sample = HandoffSettings(author: peer.wrappedValue.initial.author, urlTemplate: Presentation.storedTemplate(template)).expandURL(repositoryName: "示例仓库") {
                        Text("示例：\(sample)").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            GridRow { Text("SSH"); SSHKeyPicker(profile: peer.initial.ssh, engine: app.engine, accepted: acceptedFingerprints) }
            GridRow(alignment: .top) {
                Text("其他身份")
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(peer.wrappedValue.extraIdentities.indices, id: \.self) { index in
                        HStack {
                            IdentityFields(identity: peer.extraIdentities[index], identifier: "peer-extra-\(index)")
                            Button { peer.wrappedValue.extraIdentities.remove(at: index) } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless)
                        }
                    }
                    Button("添加身份") { peer.wrappedValue.extraIdentities.append(Identity(name: "", email: "")) }
                }
            }
        }
    }

    private var acceptedFingerprints: [String] { [] }

    private var usageSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("使用这台电脑的项目").font(.headline)
            if usages.isEmpty { Text("还没有").foregroundStyle(.secondary) }
            ForEach(usages, id: \.scope) { usage in
                Button { open(usage.scope) } label: {
                    Text("\(scopeName(usage.scope)) · \(usage.repositoryIDs.count) 个仓库")
                }
                .buttonStyle(.link)
            }
        }
    }

    private var followingNames: String {
        let ids = Set(following.flatMap(\.followingRepositoryIDs))
        return app.library.repositories.filter { ids.contains($0.id) }.map(\.name).joined(separator: "、")
    }

    private func scopeName(_ scope: HandoffScope) -> String {
        switch scope {
        case .project(let id): app.library.projects.first { $0.id == id }?.name ?? "项目"
        case .repository(let id): app.library.repositories.first { $0.id == id }?.name ?? "仓库"
        }
    }

    private func open(_ scope: HandoffScope) {
        switch scope {
        case .project(let id): app.selection = .project(id)
        case .repository(let id): app.selection = .repository(id)
        }
        app.detailRepositoryID = nil
    }

    private func load() async {
        guard let saved else { return }
        draft = saved
        committerSame = saved.initial.committer == nil
        template = Presentation.displayTemplate(saved.initial.urlTemplate)
        usages = (try? await app.engine.handoffScopes(peerID: peerID)) ?? []
    }

    private func save() {
        guard var peer = draft else { return }
        peer.initial.urlTemplate = Presentation.storedTemplate(template.trimmingCharacters(in: .whitespaces))
        if committerSame { peer.initial.committer = nil }
        peer.extraIdentities.removeAll { $0.name.isEmpty && $0.email.isEmpty }
        do { try peer.validate() } catch { self.error = Redactor.clean(error.localizedDescription); return }
        let scopes = applyFollowing ? Set(following.map(\.scope)) : []
        error = nil; notice = nil
        Task {
            let ok = await app.tasks.perform("保存电脑档案") {
                let result = try await app.library.savePeer(peer, applyTo: scopes)
                let ids = Set(result?.migrationRepositoryIDs ?? [])
                let names = app.library.repositories.filter { ids.contains($0.id) }.map(\.name)
                self.notice = names.isEmpty ? nil : "下次交给 \(peer.name) 需要覆盖确认：\(names.joined(separator: "、"))"
            }
            if !ok { error = app.tasks.lastError; app.tasks.clearError() }
            applyFollowing = false
            await load()
        }
    }

    private func primaryTargets() -> [PublishTarget] {
        guard let saved else { return [] }
        return saved.bindings.compactMap { binding in app.library.targets(repositoryID: binding.repositoryID, peer: saved).first(where: \.enabled) }
    }

    private func checkAll() {
        let targets = primaryTargets()
        Task {
            var lines: [String] = []
            for target in targets {
                let name = app.library.repositories.first { $0.id == target.repositoryID }?.name ?? target.name
                do {
                    let result = try await app.engine.diagnostic(targetID: target.id, progress: app.tasks.progressSink)
                    lines.append("\(name)：\(result.readAccess ? "可以读取" : "无法读取") \(result.acceptedFingerprints.joined(separator: " "))")
                } catch {
                    lines.append("\(name)：\(Redactor.clean(error.localizedDescription))")
                }
            }
            connections = lines.isEmpty ? ["还没有交接的仓库"] : lines
        }
    }

    private func verifyHost() {
        guard let target = primaryTargets().first(where: { if case .ssh? = try? TargetURL.parse($0.url) { true } else { false } }) else {
            connections = ["没有使用 SSH 地址的仓库"]; return
        }
        Task {
            do { trust = try await app.engine.ssh.scanHost(target: target) }
            catch { self.error = Redactor.clean(error.localizedDescription) }
        }
    }

    private func delete() {
        guard let saved, AppActions.confirm("删除「\(saved.name)」？", message: "只删除电脑档案。", button: "删除", identifier: "confirm-delete-peer") else { return }
        Task {
            await app.tasks.perform("删除电脑") { try await app.library.deletePeer(saved.id) }
            app.validateSelection()
        }
    }
}


/// First connection to an SSH host: the user compares and trusts the host key fingerprints.
struct HostTrustSheet: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    let plan: HostTrustPlan
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("核对主机指纹 · \(plan.host):\(plan.port)").font(.title3.weight(.semibold))
            ForEach(plan.fingerprints, id: \.self) { Text($0).font(.body.monospaced()).textSelection(.enabled) }
            Text("和服务器管理员提供的指纹一致时再信任。").font(.callout).foregroundStyle(.secondary)
            ErrorLine(text: error)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("信任") {
                    do { try app.engine.ssh.trustHost(plan); dismiss() } catch { self.error = Redactor.clean(error.localizedDescription) }
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("host-trust")
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}
