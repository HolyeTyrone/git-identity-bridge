import Foundation

/// A handoff scope: a project, or one repository that belongs to no project.
public enum HandoffScope: Codable, Hashable, Sendable {
    case project(UUID)
    case repository(UUID)
    public var key: String {
        switch self {
        case .project(let id): "project:\(id.uuidString)"
        case .repository(let id): "repository:\(id.uuidString)"
        }
    }
}

/// How identities of commits received from the other computer are restored. Stored as a
/// mode, so `.localDefault` follows the repository's local identity when it changes.
public enum RestoreMode: Codable, Hashable, Sendable {
    case localDefault
    case reverseMapping
    case preserve
    case identity(Identity)
    /// Legacy classification: keep a group's existing import rules exactly as they are.
    case explicit(author: IdentityTransform, committer: IdentityTransform)
}

public enum BranchMode: String, Codable, Hashable, Sendable { case all, selected }

/// Shared by a peer's initial values and a scope's defaults.
public struct HandoffSettings: Codable, Hashable, Sendable {
    public static let repositoryNamePlaceholder = "{repoName}"
    public var author: Identity
    /// nil = same as the author.
    public var committer: Identity?
    public var restore: RestoreMode
    /// May contain `{repoName}`; empty = every repository needs its own address.
    public var urlTemplate: String
    public var ssh: SSHProfile
    public init(author: Identity, committer: Identity? = nil, restore: RestoreMode = .localDefault, urlTemplate: String = "", ssh: SSHProfile = SSHProfile()) {
        self.author = author; self.committer = committer; self.restore = restore; self.urlTemplate = urlTemplate; self.ssh = ssh
    }
    public func expandURL(repositoryName: String) -> String? {
        let template = urlTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !template.isEmpty else { return nil }
        return template.replacingOccurrences(of: Self.repositoryNamePlaceholder, with: repositoryName)
    }
    public func validate() throws {
        try author.validate(); try committer?.validate()
        if case .reverseMapping = restore { throw BridgeError.invalid("默认还原方式不能是「按映射反向」，请在单个仓库的高级设置里选择") }
        try Self.validate(restore)
        if let sample = expandURL(repositoryName: "repo") { _ = try TargetURL.parse(sample) }
        if let user = ssh.cleanHTTPSUsername {
            guard !user.hasPrefix("-"), !user.contains(where: { $0.isWhitespace || "\0\n\r".contains($0) }) else {
                throw BridgeError.invalid("HTTPS 用户名不能包含空格、控制字符或以 - 开头")
            }
        }
        if ssh.mode == .fixed, ssh.keyPath == nil { throw BridgeError.invalid("固定 SSH key 需要先选择 key") }
    }
    static func validate(_ restore: RestoreMode) throws {
        switch restore {
        case .identity(let identity): try identity.validate()
        case .explicit(let author, let committer): try author.validate(); try committer.validate()
        case .localDefault, .reverseMapping, .preserve: break
        }
    }
}

public struct HandoffBinding: Codable, Hashable, Sendable {
    /// The publish-target group (`PublishTarget.presentationID`) handed to the peer.
    public var groupID: UUID
    public var repositoryID: UUID
    public var urlFollowsDefault: Bool
    public var identityFollowsDefault: Bool
    public var sshFollowsDefault: Bool
    /// nil = follow the scope default.
    public var restore: RestoreMode?
    public var branchMode: BranchMode
    /// `refs/heads/…` on the peer that are never offered for receive.
    public var ignoredRemoteBranches: [String]
    public init(groupID: UUID, repositoryID: UUID, urlFollowsDefault: Bool = true, identityFollowsDefault: Bool = true, sshFollowsDefault: Bool = true,
                restore: RestoreMode? = nil, branchMode: BranchMode = .selected, ignoredRemoteBranches: [String] = []) {
        self.groupID = groupID; self.repositoryID = repositoryID
        self.urlFollowsDefault = urlFollowsDefault; self.identityFollowsDefault = identityFollowsDefault; self.sshFollowsDefault = sshFollowsDefault
        self.restore = restore; self.branchMode = branchMode; self.ignoredRemoteBranches = ignoredRemoteBranches
    }
    var followsAnyDefault: Bool { urlFollowsDefault || identityFollowsDefault || sshFollowsDefault || restore == nil }
}

public struct PeerProfile: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    /// Initial values for new handoff scopes; existing scopes keep their own defaults.
    public var initial: HandoffSettings
    public var extraIdentities: [Identity]
    public var bindings: [HandoffBinding]
    public init(id: UUID = UUID(), name: String, initial: HandoffSettings, extraIdentities: [Identity] = [], bindings: [HandoffBinding] = []) {
        self.id = id; self.name = name; self.initial = initial; self.extraIdentities = extraIdentities; self.bindings = bindings
    }
    public func binding(for repositoryID: UUID) -> HandoffBinding? { bindings.first { $0.repositoryID == repositoryID } }
    public func validate() throws {
        guard !name.isEmpty, name.count <= 120, !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw BridgeError.invalid("电脑名称需为 1–120 个字符，不能包含控制字符")
        }
        try initial.validate()
        for identity in extraIdentities { try identity.validate() }
        guard Set(bindings.map(\.repositoryID)).count == bindings.count, Set(bindings.map(\.groupID)).count == bindings.count else {
            throw BridgeError.invalid("「\(name)」的交接绑定重复")
        }
    }
}

public struct HandoffDefaults: Codable, Hashable, Sendable {
    public var scope: HandoffScope
    public var peerID: UUID
    public var settings: HandoffSettings
    public init(scope: HandoffScope, peerID: UUID, settings: HandoffSettings) { self.scope = scope; self.peerID = peerID; self.settings = settings }
    static func planID(scope: HandoffScope, peerID: UUID) -> UUID { Codec.derivedUUID("handoff-defaults:\(scope.key):\(peerID.uuidString)") }
}

public struct HandoffExportRules: Codable, Hashable, Sendable {
    public var author: IdentityTransform
    public var committer: IdentityTransform
    public var coAuthors: CoAuthorTransform
    public init(author: IdentityTransform, committer: IdentityTransform, coAuthors: CoAuthorTransform = .preserve) {
        self.author = author; self.committer = committer; self.coAuthors = coAuthors
    }
    public init(_ rules: IdentityRules) { self.init(author: rules.author, committer: rules.committer, coAuthors: rules.coAuthors) }
}

/// One repository's row of the handoff settings sheet. nil overrides follow the scope default.
public struct HandoffRepositoryDraft: Codable, Hashable, Sendable {
    public var repositoryID: UUID
    public var participates: Bool
    public var branchMode: BranchMode
    /// Used only when `branchMode == .selected`.
    public var selectedBranches: [String]
    /// sourceRef → targetRef, only for branches named differently on the peer.
    public var remoteBranchNames: [String: String]
    public var url: String?
    public var exportRules: HandoffExportRules?
    public var restore: RestoreMode?
    public var importCoAuthors: CoAuthorTransform
    public var ssh: SSHProfile?
    public var ignoredRemoteBranches: [String]
    public init(repositoryID: UUID, participates: Bool = true, branchMode: BranchMode = .selected, selectedBranches: [String] = [],
                remoteBranchNames: [String: String] = [:], url: String? = nil, exportRules: HandoffExportRules? = nil, restore: RestoreMode? = nil,
                importCoAuthors: CoAuthorTransform = .preserve, ssh: SSHProfile? = nil, ignoredRemoteBranches: [String] = []) {
        self.repositoryID = repositoryID; self.participates = participates; self.branchMode = branchMode; self.selectedBranches = selectedBranches
        self.remoteBranchNames = remoteBranchNames; self.url = url; self.exportRules = exportRules; self.restore = restore
        self.importCoAuthors = importCoAuthors; self.ssh = ssh; self.ignoredRemoteBranches = ignoredRemoteBranches
    }
}

extension IdentityTransform {
    /// Undo of an export mapping, used by `RestoreMode.reverseMapping`.
    func reversed() throws -> IdentityTransform {
        switch self {
        case .preserve: return .preserve
        case .unify: throw BridgeError.invalid("导出为统一身份时无法按映射反向还原，请选择本机默认或指定身份")
        case .mapping(let entries):
            guard Set(entries.map(\.to)).count == entries.count else { throw BridgeError.invalid("多个身份映射到同一个 B 身份，无法按映射反向还原") }
            return .mapping(entries.map { IdentityReplacement(from: $0.to, to: $0.from) })
        }
    }
}

enum HandoffRules {
    /// Export and import rules of one repository: the draft's overrides, else the scope defaults.
    static func make(defaults: HandoffSettings, draft: HandoffRepositoryDraft, repository: RepositoryRecord) throws -> IdentityRules {
        do {
            let export = draft.exportRules ?? HandoffExportRules(author: .unify(defaults.author), committer: .unify(defaults.committer ?? defaults.author))
            let importAuthor: IdentityTransform, importCommitter: IdentityTransform
            switch draft.restore ?? defaults.restore {
            case .localDefault:
                guard let author = repository.localAuthor, let committer = repository.localCommitter else {
                    throw BridgeError.invalid("缺少本机默认身份，取回还原依赖它；请先设置本机身份")
                }
                importAuthor = .unify(author); importCommitter = .unify(committer)
            case .reverseMapping:
                importAuthor = try export.author.reversed(); importCommitter = try export.committer.reversed()
            case .preserve:
                importAuthor = .preserve; importCommitter = .preserve
            case .identity(let identity):
                importAuthor = .unify(identity); importCommitter = .unify(identity)
            case .explicit(let author, let committer):
                importAuthor = author; importCommitter = committer
            }
            let rules = IdentityRules(author: export.author, committer: export.committer, importAuthor: importAuthor, importCommitter: importCommitter,
                                      coAuthors: export.coAuthors, importCoAuthors: draft.importCoAuthors)
            try rules.validate()
            return rules
        } catch BridgeError.invalid(let text) {
            throw BridgeError.invalid("\(repository.name)：\(text)")
        }
    }
}

public struct HandoffSaveResult: Codable, Sendable {
    public var targets: [PublishTarget]
    /// Repositories whose next send replaces history on the peer (export identity, address or branch changed).
    public var migrationRepositoryIDs: [UUID]
}

enum HandoffLanding {
    struct Result { var binding: HandoffBinding?; var targets: [PublishTarget] }

    /// The repository's group targets and binding after applying a draft. Pure: no Git, no store.
    static func make(repository: RepositoryRecord, peer: PeerProfile, defaults: HandoffSettings, draft: HandoffRepositoryDraft,
                     enabledSourceRefs: Set<String>, existing: [PublishTarget]) throws -> Result {
        let binding = peer.binding(for: repository.id)
        guard draft.participates else {
            guard let binding else { return Result(binding: nil, targets: []) }
            return Result(binding: binding, targets: existing.map { var target = $0; target.enabled = false; return target })
        }
        guard !enabledSourceRefs.isEmpty else { throw BridgeError.invalid("请为 \(repository.name) 至少选择一个分支") }
        guard let url = draft.url ?? defaults.expandURL(repositoryName: repository.name) else { throw BridgeError.invalid("请填写 \(repository.name) 在 \(peer.name) 上的地址") }
        do {
            if case .https = try TargetURL.parse(url), url.contains(where: \.isWhitespace) { throw BridgeError.invalid("HTTPS 地址不能包含空格，请单独填写") }
        } catch BridgeError.invalid(let text) {
            throw BridgeError.invalid("\(repository.name) 在 \(peer.name) 上的地址无效：\(text)")
        }
        let rules = try HandoffRules.make(defaults: defaults, draft: draft, repository: repository)
        let ssh = draft.ssh ?? defaults.ssh
        let groupID = binding?.groupID ?? UUID()
        var targets: [PublishTarget] = []
        for member in existing {
            var target = member
            target.name = peer.name; target.url = url; target.ssh = ssh; target.groupID = groupID
            // Keep the stored version so unchanged identities never look like a rule change.
            target.rules = rules; target.rules.version = member.rules.version
            if enabledSourceRefs.contains(member.sourceRef) {
                target.enabled = true
                target.targetRef = draft.remoteBranchNames[member.sourceRef] ?? member.sourceRef
            } else {
                target.enabled = false
            }
            targets.append(target)
        }
        for ref in enabledSourceRefs.sorted() where !existing.contains(where: { $0.sourceRef == ref }) {
            targets.append(PublishTarget(repositoryID: repository.id, name: peer.name, url: url, sourceRef: ref, targetRef: draft.remoteBranchNames[ref] ?? ref,
                                         rules: rules, ssh: ssh, groupID: groupID))
        }
        let landed = HandoffBinding(groupID: groupID, repositoryID: repository.id, urlFollowsDefault: draft.url == nil, identityFollowsDefault: draft.exportRules == nil,
                                    sshFollowsDefault: draft.ssh == nil, restore: draft.restore, branchMode: draft.branchMode,
                                    ignoredRemoteBranches: Array(Set(draft.ignoredRemoteBranches)).sorted())
        return Result(binding: landed, targets: targets)
    }
}

/// One scope that uses a peer, for the peer page and "also update following repositories".
public struct HandoffScopeUsage: Codable, Hashable, Sendable {
    public var scope: HandoffScope
    public var repositoryIDs: [UUID]
    public var followingRepositoryIDs: [UUID]
    public var hasStoredDefaults: Bool
}

/// A publish-target group from before 1.5.0 that no peer claims yet.
public struct LegacyTargetGroup: Codable, Hashable, Identifiable, Sendable {
    public var groupID: UUID
    public var repositoryID: UUID
    public var name: String
    public var url: String
    public var branchCount: Int
    public var enabledBranches: [String]
    public var lastSynced: Date?
    public var id: UUID { groupID }
}
