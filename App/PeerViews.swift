import SwiftUI
import GitBridgeCore
import GitBridgeWorkflow

/// Protocol-adaptive authentication picker: SSH key selector for SSH URLs, username + macOS Keychain for HTTP/HTTPS, none for local bare.
struct TransportAuthPicker: View {
    @Binding var profile: SSHProfile
    let url: String?
    var matchEmail: String = ""
    let engine: BridgeEngine
    var identifier = "ssh"
    var accepted: [String] = []
    var isTemplate = false

    private var transport: TargetTransport? {
        guard let url, !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return try? TargetURL.parse(url.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var body: some View {
        switch transport {
        case .local?:
            StatusCapsule(Pill("本机仓库 · 免认证", .neutral))
        case .https(let raw)?:
            HTTPSCredentialPicker(
                profile: $profile,
                credentialURL: isTemplate ? nil : raw,
                isPlainHTTP: transport?.isPlainHTTP ?? false,
                engine: engine,
                identifier: identifier
            )
        case .ssh?, nil:
            SSHKeyPicker(
                profile: $profile,
                engine: engine,
                matchEmail: matchEmail,
                identifier: identifier,
                accepted: accepted
            )
        }
    }
}

/// HTTPS / HTTP authentication: system Keychain or explicit username isolated in macOS Keychain.
struct HTTPSCredentialPicker: View {
    @Binding var profile: SSHProfile
    let credentialURL: String?
    let isPlainHTTP: Bool
    let engine: BridgeEngine
    var identifier = "https"

    @State private var useExplicitAccount = false
    @State private var username = ""

    private var cleanUser: String { username.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Picker("账号凭证", selection: $useExplicitAccount) {
                    Text("系统钥匙串").tag(false)
                    Text("指定账号").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .help("系统钥匙串沿用本机 git-credential-osxkeychain；指定账号按仓库地址和用户名隔离凭证")
                .accessibilityIdentifier("\(identifier)-https-mode")
                if isPlainHTTP {
                    StatusCapsule(Pill("HTTP", .warning), icon: "exclamationmark.triangle")
                        .help("HTTP 为明文传输，仅建议用于可信内网仓库")
                }
            }

            if useExplicitAccount {
                HStack(spacing: 8) {
                    TextField("用户名", text: $username)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 170)
                        .accessibilityIdentifier("\(identifier)-https-username")
                    if let credentialURL, !cleanUser.isEmpty {
                        HTTPSKeychainControls(url: credentialURL, username: cleanUser, engine: engine, identifier: identifier)
                            .id(credentialURL).id(cleanUser)
                    }
                }
                if credentialURL == nil {
                    StatusCapsule(Pill("在具体仓库配置中管理钥匙串", .neutral), icon: "key")
                        .help("打开具体仓库的配置页即可为该仓库存取 macOS 钥匙串凭证")
                }
            }
        }
        .onAppear {
            username = profile.httpsUsername ?? ""
            useExplicitAccount = profile.cleanHTTPSUsername != nil
        }
        .onChange(of: useExplicitAccount) { _, explicit in
            profile.httpsUsername = explicit && !cleanUser.isEmpty ? cleanUser : nil
        }
        .onChange(of: username) { _, _ in
            if useExplicitAccount { profile.httpsUsername = cleanUser.isEmpty ? nil : cleanUser }
        }
    }
}

/// The URL here belongs to a concrete repository, never to a template preview.
struct HTTPSKeychainControls: View {
    let url: String
    let username: String
    let engine: BridgeEngine
    let identifier: String

    @State private var hasStoredSecret: Bool?
    @State private var showSecretEditor = false
    @State private var secretInput = ""
    @State private var error: String?
    @State private var working = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                if let hasStoredSecret {
                    StatusCapsule(
                        Pill(hasStoredSecret ? "已存钥匙串" : "未存钥匙串", hasStoredSecret ? .success : .neutral),
                        icon: hasStoredSecret ? "checkmark.shield" : "key"
                    )
                }
                Button(hasStoredSecret == true ? "更新密码…" : "存入钥匙串…") {
                    secretInput = ""; error = nil; showSecretEditor = true
                }
                .controlSize(.small)
                .disabled(working || hasStoredSecret == nil)
                .accessibilityIdentifier("\(identifier)-https-edit-secret")
                .popover(isPresented: $showSecretEditor, arrowEdge: .bottom) { keychainPopover }
                if hasStoredSecret == true {
                    Button("清除") { eraseSecret() }.controlSize(.small).disabled(working)
                }
            }
            ErrorLine(text: error)
        }
        .task {
            hasStoredSecret = (try? await engine.ssh.hasHTTPSCredential(url: url, username: username)) ?? false
        }
    }

    private var keychainPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.shield").foregroundStyle(.green)
                Text("存入 macOS 钥匙串 · \(username)").font(.headline)
            }
            Text(url).font(.caption.monospaced()).foregroundStyle(.secondary)
            SecureField("密码或 Personal Access Token", text: $secretInput)
                .textFieldStyle(.roundedBorder)
                .frame(width: 320)
                .accessibilityIdentifier("\(identifier)-https-secret")
            ErrorLine(text: error)
            HStack {
                ShieldNote("仅写入系统钥匙串")
                Spacer()
                Button("取消") { secretInput = ""; showSecretEditor = false }
                Button("存入") { storeSecret() }
                    .buttonStyle(.borderedProminent)
                    .disabled(secretInput.isEmpty || working)
                    .accessibilityIdentifier("\(identifier)-https-store")
            }
        }
        .padding(14)
    }

    private func storeSecret() {
        let secret = secretInput
        working = true; error = nil
        Task {
            defer { working = false; secretInput = "" }
            do {
                try await engine.ssh.storeHTTPSCredential(url: url, username: username, secret: secret)
                hasStoredSecret = true
                showSecretEditor = false
            } catch {
                self.error = Redactor.clean(error.localizedDescription)
            }
        }
    }

    private func eraseSecret() {
        working = true; error = nil
        Task {
            defer { working = false }
            do {
                try await engine.ssh.eraseHTTPSCredential(url: url, username: username)
                hasStoredSecret = false
            } catch {
                self.error = Redactor.clean(error.localizedDescription)
            }
        }
    }
}

/// Automatic (system OpenSSH / agent) or a fixed key chosen from deduplicated local candidates.
struct SSHKeyPicker: View {
    @Binding var profile: SSHProfile
    let engine: BridgeEngine
    var matchEmail: String = ""
    var identifier = "ssh"
    var accepted: [String] = []
    @State private var candidates: [SSHCandidate] = []
    @State private var pickerOpen = false
    @State private var error: String?

    private var selectedCandidate: SSHCandidate? {
        candidates.first { candidate in
            if let fp = profile.publicFingerprint, candidate.fingerprint == fp { return true }
            if let path = profile.keyPath, candidate.keyPath == path || candidate.publicPath == path { return true }
            return false
        }
    }

    private var buttonTitle: String {
        if let selectedCandidate { return selectedCandidate.displayName }
        if let path = profile.keyPath {
            let url = URL(fileURLWithPath: path)
            return url.pathExtension == "pub" ? url.deletingPathExtension().lastPathComponent : url.lastPathComponent
        }
        return profile.publicFingerprint ?? "选择 key"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Picker("SSH", selection: $profile.mode) {
                Text("自动").tag(SSHProfile.Mode.automatic)
                Text("固定 key").tag(SSHProfile.Mode.fixed)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .help("自动沿用系统 OpenSSH 与 ssh-agent；固定 key 生成隔离 profile，仅使用选定的一把 key")
            .accessibilityIdentifier("\(identifier)-mode")

            if profile.mode == .automatic {
                Toggle("沿用系统 Git SSH 配置", isOn: $profile.useSystemSSH)
                    .font(.caption)
                    .help("允许在自动模式下沿用全局 core.sshCommand、GIT_SSH 或 GIT_SSH_COMMAND")
                    .accessibilityIdentifier("\(identifier)-use-system-ssh")
            } else {
                HStack(spacing: 8) {
                    Button { pickerOpen.toggle() } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "key").foregroundStyle(.blue)
                            Text(buttonTitle).fontWeight(.medium)
                            if let comment = selectedCandidate?.comment {
                                Text(comment).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            if let fp = selectedCandidate?.shortFingerprint ?? profile.publicFingerprint {
                                Text(fp).font(.caption.monospaced()).foregroundStyle(.tertiary)
                            }
                            Image(systemName: "chevron.down").font(.caption2).foregroundStyle(.tertiary)
                        }
                    }
                    .popover(isPresented: $pickerOpen, arrowEdge: .bottom) {
                        SSHKeyCandidatePopover(
                            candidates: candidates,
                            selectedPath: profile.keyPath,
                            selectedFingerprint: profile.publicFingerprint,
                            matchEmail: matchEmail,
                            accepted: accepted,
                            onSelect: { candidate in
                                pickerOpen = false
                                choose(candidate)
                            },
                            onPickFile: {
                                pickerOpen = false
                                pickPublicKey()
                            }
                        )
                    }
                    .accessibilityIdentifier("\(identifier)-key")

                    if let fp = profile.publicFingerprint {
                        if accepted.contains(fp) {
                            StatusCapsule(Pill("服务器已接受", .success), icon: "checkmark")
                        } else {
                            StatusCapsule(Pill("未验证", .neutral))
                                .help("尚未通过「检查连接」验证目标服务器是否接受此公钥")
                        }
                    }
                }
            }
            if !accepted.isEmpty {
                Text("服务器最近接受：\(accepted.joined(separator: "、"))")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            ErrorLine(text: error)
        }
        .task(id: profile.mode) {
            if profile.mode == .fixed, candidates.isEmpty {
                candidates = (try? await engine.ssh.candidates()) ?? []
            }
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
        guard let url = AppActions.chooseFile(title: "选择公钥 .pub") else { return }
        Task {
            do {
                let candidate = try await engine.ssh.publicCandidate(path: url.path)
                profile.keyPath = candidate.keyPath ?? url.path; profile.publicFingerprint = candidate.fingerprint
            } catch { self.error = Redactor.clean(error.localizedDescription) }
        }
    }
}

/// Reusable structured popover listing deduplicated local & ssh-agent public keys.
struct SSHKeyCandidatePopover: View {
    let candidates: [SSHCandidate]
    var selectedPath: String?
    var selectedFingerprint: String?
    var matchEmail: String = ""
    var accepted: [String] = []
    var allowClear = false
    let onSelect: (SSHCandidate) -> Void
    var onClear: (() -> Void)? = nil
    let onPickFile: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("本机 SSH 公钥").font(.headline)
                Spacer()
                if allowClear, selectedPath != nil || selectedFingerprint != nil, let onClear {
                    Button("清除关联", action: onClear)
                        .buttonStyle(.link)
                        .font(.caption)
                }
                Button("选择公钥文件…", action: onPickFile)
                    .buttonStyle(.link)
                    .font(.caption)
            }
            .padding(.horizontal, 4)

            if candidates.isEmpty {
                Text("未检测到本地公钥或 ssh-agent 身份")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(candidates) { candidate in
                            keyRow(candidate)
                        }
                    }
                }
                .frame(maxHeight: 260)
            }
        }
        .padding(12)
        .frame(width: 440)
    }

    private func keyRow(_ candidate: SSHCandidate) -> some View {
        let isSelected = (selectedFingerprint != nil && selectedFingerprint == candidate.fingerprint)
            || (selectedPath != nil && (selectedPath == candidate.keyPath || selectedPath == candidate.publicPath))
        let isMatched = candidate.matches(email: matchEmail)
        let isAccepted = accepted.contains(candidate.fingerprint)

        return Button {
            onSelect(candidate)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "key")
                    .foregroundStyle(isSelected ? Color.blue : Color.secondary)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(candidate.displayName).font(.callout.weight(.semibold))
                        if let comment = candidate.comment {
                            Text(comment).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                        }
                        if let algo = candidate.algorithm {
                            StatusCapsule(Pill(algo, .neutral))
                        }
                        StatusCapsule(Pill(candidate.source, .incoming))
                        if isMatched {
                            StatusCapsule(Pill("匹配作者", .success))
                        }
                    }
                    HStack(spacing: 6) {
                        Text(candidate.shortFingerprint)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .help(candidate.fingerprint)
                        if isAccepted {
                            Text("· 服务器已接受").font(.caption2).foregroundStyle(.green)
                        }
                    }
                }
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark").foregroundStyle(.blue).font(.caption.weight(.bold))
                }
            }
            .padding(.horizontal, 9).padding(.vertical, 7)
            .contentShape(Rectangle())
            .background(isSelected ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

/// How received commits get their identity back. Stored as a mode, not as the expanded identity.
struct RestorePicker: View {
    @Binding var selection: RestoreMode?
    var includeFollow = false
    var includeReverse = false
    var includeExplicit = false
    var presets: [IdentityPreset] = []
    var localIdentityPreview: String? = nil
    var showMissingLocalHint = false
    var identifier: String

    private enum Choice: Hashable { case follow, localDefault, reverse, preserve, identity, explicit }

    private var isExplicit: Bool {
        if case .explicit? = selection { return true }
        return false
    }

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
            case .explicit:
                if case .explicit? = selection {} else { selection = .explicit(author: .preserve, committer: .preserve) }
            }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Picker("取回时还原为", selection: choice) {
                    if includeFollow { Text("跟随默认").tag(Choice.follow) }
                    Text("本机默认身份").tag(Choice.localDefault)
                    if includeReverse { Text("按映射反向").tag(Choice.reverse) }
                    Text("保留原样").tag(Choice.preserve)
                    Text("指定身份").tag(Choice.identity)
                    if includeExplicit || isExplicit { Text("自定义规则").tag(Choice.explicit) }
                }
                .labelsHidden().fixedSize()
                .accessibilityIdentifier(identifier)

                if selection == .localDefault {
                    if let preview = localIdentityPreview, !preview.isEmpty {
                        Text(preview)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    } else if showMissingLocalHint {
                        StatusCapsule(Pill("未设置本机身份", .warning))
                    }
                }
            }
            if case .identity(let identity)? = selection {
                IdentityFields(
                    identity: Binding(get: { identity }, set: { selection = .identity($0) }),
                    identifier: "\(identifier)-identity",
                    presets: presets
                )
            }
        }
    }
}

struct AddPeerHost: View {
    let then: HandoffScope?
    let thenSend: Bool
    var body: some View { AddPeerSheet(then: then, thenSend: thenSend) }
}

struct AddPeerSheet: View {
    @Environment(AppState.self) private var app
    @Environment(IdentityPresetStore.self) private var presets
    @Environment(\.dismiss) private var dismiss
    let then: HandoffScope?
    let thenSend: Bool
    @State private var name = ""
    @State private var author = Identity(name: "", email: "")
    @State private var committerSame = true
    @State private var committer = Identity(name: "", email: "")
    @State private var restore: RestoreMode = .localDefault
    @State private var template = ""
    @State private var ssh = SSHProfile()
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "添加电脑", systemImage: "laptopcomputer", tone: .incoming)
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
                    GridRow { Text("名称"); TextField("例如：家里的 MacBook", text: $name).textFieldStyle(.roundedBorder).accessibilityIdentifier("peer-name") }
                    GridRow { Text("交出时的作者"); IdentityFields(identity: $author, identifier: "peer-author", presets: presets.saved) }
                    GridRow { Text(""); Toggle("提交者同作者", isOn: $committerSame).accessibilityIdentifier("peer-committer-same") }
                    if !committerSame { GridRow { Text("提交者"); IdentityFields(identity: $committer, identifier: "peer-committer", presets: presets.saved) } }
                    GridRow(alignment: .top) {
                        Text("取回时还原为").padding(.top, 4)
                        RestorePicker(
                            selection: Binding(get: { restore }, set: { restore = $0 ?? .localDefault }),
                            presets: presets.saved,
                            identifier: "peer-restore"
                        )
                    }
                    GridRow {
                        Text("地址模板")
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                if let pill = Presentation.transportPill(for: sample) { StatusCapsule(pill) }
                                TextField("git@host:team/{仓库名}.git", text: $template).textFieldStyle(.roundedBorder).accessibilityIdentifier("peer-url-template")
                            }
                            if let sample { Text("示例：\(sample)").font(.caption.monospaced()).foregroundStyle(.secondary) }
                        }
                    }
                    GridRow(alignment: .top) {
                        Text("认证").padding(.top, 4)
                        TransportAuthPicker(profile: $ssh, url: sample, matchEmail: author.email, engine: app.engine, isTemplate: true)
                    }
                }
                ErrorLine(text: error)
            }
            .padding(20)
            Divider()
            HStack {
                ShieldNote("私钥与密码均由系统保管")
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("添加") { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(app.tasks.isBusy)
                    .accessibilityIdentifier("peer-save")
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            .background(.bar)
        }
        .frame(width: 620)
    }

    private var sample: String? {
        HandoffSettings(author: author, urlTemplate: Presentation.storedTemplate(template)).expandURL(repositoryName: "repo")
    }

    private func save() {
        let peer = PeerProfile(name: name.trimmingCharacters(in: .whitespaces),
                               initial: HandoffSettings(author: author, committer: committerSame ? nil : committer, restore: restore,
                                                        urlTemplate: Presentation.storedTemplate(template.trimmingCharacters(in: .whitespaces)), ssh: ssh))
        do { try peer.validate() } catch { self.error = Redactor.clean(error.localizedDescription); return }
        if app.library.peers.contains(where: { $0.name == peer.name }) { error = "已有同名电脑"; return }
        Task {
            let ok = await app.tasks.perform("添加电脑") { try await app.library.savePeer(peer) }
            guard ok else { error = app.tasks.lastError; app.tasks.clearError(); return }
            if let then {
                app.setPeer(peer.id, for: then)
                app.sheet = .handoffSettings(then, peerID: peer.id, thenSend: thenSend)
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
    @Environment(IdentityPresetStore.self) private var presets
    let peerID: UUID
    @State private var draft: PeerProfile?
    @State private var committerSame = true
    @State private var template = ""
    @State private var usages: [HandoffScopeUsage] = []
    @State private var acceptedFingerprints: [String] = []
    @State private var applyFollowing = false
    @State private var notice: String?
    @State private var error: String?
    @State private var connections: [String] = []
    @State private var trust: HostTrustPlan?

    private var saved: PeerProfile? { app.library.peers.first { $0.id == peerID } }
    private var following: [HandoffScopeUsage] { usages.filter { !$0.followingRepositoryIDs.isEmpty } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let binding = draftBinding {
                    Card { form(binding) }
                }
                Card { usageSection }
                if !following.isEmpty {
                    Card(tone: .subtle) {
                        Toggle("同时更新 \(following.count) 个项目/仓库中跟随默认的设置", isOn: $applyFollowing)
                            .accessibilityIdentifier("peer-apply-following")
                        Text(followingNames).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let notice {
                    Card(tone: .warning, padding: 12) {
                        HStack(spacing: 9) {
                            ToneIconBadge(systemImage: "exclamationmark.triangle", tone: .warning, size: 24)
                            Text(notice).font(.callout)
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("migration-notice")
                }
                if !connections.isEmpty {
                    Card(tone: .subtle) {
                        ForEach(connections, id: \.self) { Text($0).font(.callout.monospaced()).textSelection(.enabled) }
                    }
                }
                ErrorLine(text: error)
                HStack {
                    Spacer()
                    Button("保存") { save() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut("s")
                        .disabled(app.tasks.isBusy || draft == nil)
                        .accessibilityIdentifier("peer-page-save")
                }
            }
            .padding(22)
            .frame(maxWidth: 780, alignment: .leading)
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
        let sample = HandoffSettings(author: peer.wrappedValue.initial.author, urlTemplate: Presentation.storedTemplate(template)).expandURL(repositoryName: "repo")
        let allPresets = presets.merged(with: peer.wrappedValue.extraIdentities)
        return Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
            GridRow { Text("名称"); TextField("名称", text: peer.name).textFieldStyle(.roundedBorder).accessibilityIdentifier("peer-name") }
            GridRow { Text("交出默认作者"); IdentityFields(identity: peer.initial.author, identifier: "peer-author", presets: allPresets) }
            GridRow { Text(""); Toggle("提交者同作者", isOn: $committerSame).accessibilityIdentifier("peer-committer-same") }
            if !committerSame {
                GridRow {
                    Text("提交者")
                    IdentityFields(identity: Binding(get: { peer.wrappedValue.initial.committer ?? peer.wrappedValue.initial.author },
                                                     set: { peer.wrappedValue.initial.committer = $0 }), identifier: "peer-committer", presets: allPresets)
                }
            }
            GridRow(alignment: .top) {
                Text("取回时还原为").padding(.top, 4)
                RestorePicker(
                    selection: Binding(get: { peer.wrappedValue.initial.restore }, set: { peer.wrappedValue.initial.restore = $0 ?? .localDefault }),
                    presets: allPresets,
                    identifier: "peer-restore"
                )
            }
            GridRow {
                Text("地址模板")
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        if let pill = Presentation.transportPill(for: sample) { StatusCapsule(pill) }
                        TextField("git@host:team/{仓库名}.git", text: $template).textFieldStyle(.roundedBorder).accessibilityIdentifier("peer-url-template")
                    }
                    if let sample {
                        Text("示例：\(sample)").font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                }
            }
            GridRow(alignment: .top) {
                Text("认证").padding(.top, 4)
                TransportAuthPicker(profile: peer.initial.ssh, url: sample, matchEmail: peer.wrappedValue.initial.author.email,
                                    engine: app.engine, accepted: acceptedFingerprints, isTemplate: true)
            }
            GridRow(alignment: .top) {
                Text("其他身份").padding(.top, 4)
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

    private var usageSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("使用这台电脑的项目").font(.headline)
            if usages.isEmpty { Text("暂无关联项目").foregroundStyle(.secondary) }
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
        await loadAcceptedFingerprints(for: saved)
    }

    private func loadAcceptedFingerprints(for peer: PeerProfile) async {
        let targetIDs = Set(peer.bindings.flatMap { app.library.targets(repositoryID: $0.repositoryID, peer: peer).map(\.id) })
        guard !targetIDs.isEmpty else { acceptedFingerprints = []; return }
        let stored = (try? await app.engine.store.plans(SSHDiagnostic.self, kind: "ssh-diagnostic")) ?? []
        var seen: Set<String> = [], fingerprints: [String] = []
        for diagnostic in stored.filter({ targetIDs.contains($0.targetID) }).sorted(by: { $0.checked > $1.checked }) {
            for fingerprint in diagnostic.acceptedFingerprints where seen.insert(fingerprint).inserted {
                fingerprints.append(fingerprint)
            }
        }
        acceptedFingerprints = fingerprints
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
            if let saved { await loadAcceptedFingerprints(for: saved) }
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
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: "核对主机指纹", systemImage: "checkmark.shield", tone: .incoming, scopePill: "\(plan.host):\(plan.port)")
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                Card(tone: .subtle, padding: 12) {
                    ForEach(plan.fingerprints, id: \.self) {
                        Text($0).font(.callout.monospaced()).textSelection(.enabled)
                    }
                }
                ErrorLine(text: error)
            }
            .padding(20)
            Divider()
            HStack {
                ShieldNote("确认指纹一致后再信任")
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("信任") {
                    do { try app.engine.ssh.trustHost(plan); dismiss() } catch { self.error = Redactor.clean(error.localizedDescription) }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("host-trust")
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            .background(.bar)
        }
        .frame(width: 560)
    }
}
