import Foundation
import CryptoKit

public enum BridgeError: Error, LocalizedError, Sendable {
    case invalid(String)
    case git(String, Int32)
    case blocked([PreflightIssue])
    case stale(String)
    case mapping(String)
    case ambiguousReceiveBaseline([ReceiveBaseline])
    case unsupported(String)
    case cancelled
    case timeout
    case persistence(String)

    public var errorDescription: String? {
        switch self {
        case .invalid(let text), .stale(let text), .mapping(let text), .unsupported(let text), .persistence(let text): text
        case .git(let text, let code): "Git 退出 \(code)：\(Redactor.clean(text))"
        case .blocked(let issues): issues.map { "\($0.path)：\($0.reason)" }.joined(separator: "\n")
        case .ambiguousReceiveBaseline: "远端新分支的同步记录有映射歧义，请先选择本机基线"
        case .cancelled: "任务已取消；远端写入仍需核验"
        case .timeout: "进程超时；远端写入仍需核验"
        }
    }
}

public enum Codec {
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
    public static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T { try JSONDecoder().decode(type, from: data) }
    public static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    public static func fingerprint<T: Encodable>(_ value: T) throws -> String { digest(try encode(value)) }
    /// Name-based UUID (SHA-256, version 5 layout) for plan rows keyed by other ids.
    static func derivedUUID(_ text: String) -> UUID {
        var b = Array(SHA256.hash(data: Data(text.utf8)).prefix(16))
        b[6] = (b[6] & 0x0F) | 0x50
        b[8] = (b[8] & 0x3F) | 0x80
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }
}

public struct Identity: Codable, Hashable, Sendable {
    public var name: String
    public var email: String
    public init(name: String, email: String) { self.name = name; self.email = email }
    public var display: String { "\(name) <\(email)>" }
    public func validate() throws {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty, !email.isEmpty,
              !name.contains(where: { "\0\r\n<>".contains($0) }),
              !email.contains(where: { $0.isWhitespace || "\0<>".contains($0) }) else {
            throw BridgeError.invalid("姓名/邮箱不能为空或含换行、NUL、尖括号；邮箱不能含空白")
        }
    }
}

public struct IdentityReplacement: Codable, Hashable, Sendable {
    public var from: Identity
    public var to: Identity
    public init(from: Identity, to: Identity) { self.from = from; self.to = to }
}

public enum IdentityTransform: Codable, Hashable, Sendable {
    case preserve
    case unify(Identity)
    case mapping([IdentityReplacement])
    public func apply(_ original: Identity) -> Identity {
        switch self {
        case .preserve: original
        case .unify(let identity): identity
        case .mapping(let replacements): replacements.first { $0.from == original }?.to ?? original
        }
    }
    public func validate() throws {
        switch self {
        case .preserve: break
        case .unify(let identity): try identity.validate()
        case .mapping(let replacements):
            guard Set(replacements.map(\.from)).count == replacements.count else { throw BridgeError.invalid("同一个原身份有重复映射") }
            for replacement in replacements { try replacement.from.validate(); try replacement.to.validate() }
        }
    }
    public var summary: String {
        switch self {
        case .preserve: "保留原身份"
        case .unify(let identity): "统一为 \(identity.display)"
        case .mapping(let entries): "指定映射 \(entries.count) 项"
        }
    }
}

public struct IdentityRules: Codable, Hashable, Sendable {
    public var version: Int
    public var author: IdentityTransform
    public var committer: IdentityTransform
    public var importAuthor: IdentityTransform
    public var importCommitter: IdentityTransform
    public var coAuthors: CoAuthorTransform
    public var importCoAuthors: CoAuthorTransform
    public init(version: Int = 1, author: IdentityTransform, committer: IdentityTransform, importAuthor: IdentityTransform, importCommitter: IdentityTransform, coAuthors: CoAuthorTransform = .preserve, importCoAuthors: CoAuthorTransform = .preserve) {
        self.version = version; self.author = author; self.committer = committer
        self.importAuthor = importAuthor; self.importCommitter = importCommitter
        self.coAuthors = coAuthors; self.importCoAuthors = importCoAuthors
    }
    private enum CodingKeys: String, CodingKey {
        case version, author, committer, importAuthor, importCommitter, coAuthors, importCoAuthors
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        author = try values.decode(IdentityTransform.self, forKey: .author)
        committer = try values.decode(IdentityTransform.self, forKey: .committer)
        importAuthor = try values.decode(IdentityTransform.self, forKey: .importAuthor)
        importCommitter = try values.decode(IdentityTransform.self, forKey: .importCommitter)
        coAuthors = try values.decodeIfPresent(CoAuthorTransform.self, forKey: .coAuthors) ?? .preserve
        importCoAuthors = try values.decodeIfPresent(CoAuthorTransform.self, forKey: .importCoAuthors) ?? .preserve
    }
    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(version, forKey: .version)
        try values.encode(author, forKey: .author); try values.encode(committer, forKey: .committer)
        try values.encode(importAuthor, forKey: .importAuthor); try values.encode(importCommitter, forKey: .importCommitter)
        // Omitting default fields keeps legacy target/plan fingerprints stable.
        if coAuthors != .preserve { try values.encode(coAuthors, forKey: .coAuthors) }
        if importCoAuthors != .preserve { try values.encode(importCoAuthors, forKey: .importCoAuthors) }
    }
    public func validate() throws {
        guard version > 0 else { throw BridgeError.invalid("规则版本必须大于 0") }
        try author.validate(); try committer.validate(); try importAuthor.validate(); try importCommitter.validate()
        try coAuthors.validate(); try importCoAuthors.validate()
    }
    public func hasSameExportIdentity(as other: IdentityRules) -> Bool {
        author == other.author && committer == other.committer && coAuthors == other.coAuthors
    }
    public func hasSameImportIdentity(as other: IdentityRules) -> Bool {
        importAuthor == other.importAuthor && importCommitter == other.importCommitter && importCoAuthors == other.importCoAuthors
    }
}

public struct RepositoryRecord: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var path: String
    public var gitDirectory: String
    public var commonDirectory: String
    public var sourceRef: String
    public var bookmark: Data?
    public var localAuthor: Identity?
    public var localCommitter: Identity?
    public var name: String { URL(fileURLWithPath: path).lastPathComponent }
    public init(id: UUID = UUID(), path: String, gitDirectory: String, commonDirectory: String, sourceRef: String, bookmark: Data? = nil, localAuthor: Identity? = nil, localCommitter: Identity? = nil) {
        self.id = id; self.path = path; self.gitDirectory = gitDirectory; self.commonDirectory = commonDirectory
        self.sourceRef = sourceRef; self.bookmark = bookmark; self.localAuthor = localAuthor; self.localCommitter = localCommitter
    }
}

public struct SSHProfile: Codable, Hashable, Sendable {
    public enum Mode: String, Codable, Sendable { case automatic, fixed }
    public var mode: Mode
    public var keyPath: String?
    public var publicFingerprint: String?
    public var useSystemSSH: Bool
    public var httpsUsername: String?
    public init(mode: Mode = .automatic, keyPath: String? = nil, publicFingerprint: String? = nil, useSystemSSH: Bool = false, httpsUsername: String? = nil) {
        self.mode = mode; self.keyPath = keyPath; self.publicFingerprint = publicFingerprint; self.useSystemSSH = useSystemSSH; self.httpsUsername = httpsUsername
    }
    public var cleanHTTPSUsername: String? {
        let trimmed = httpsUsername?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
    public var summary: String { mode == .automatic ? "系统 OpenSSH / agent" : "固定身份：\(publicFingerprint ?? keyPath ?? "未选择")" }
}

public struct PublishTarget: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var repositoryID: UUID
    public var name: String
    public var url: String
    public var sourceRef: String
    public var targetRef: String
    public var enabled: Bool
    public var rules: IdentityRules
    public var ssh: SSHProfile
    public var epochID: UUID
    /// Presentation grouping only. Maps, epochs and checkpoints remain per id/ref.
    /// Optional for compatibility with target/plan JSON created before grouping.
    public var groupID: UUID?
    public init(id: UUID = UUID(), repositoryID: UUID, name: String, url: String, sourceRef: String = "refs/heads/main", targetRef: String = "refs/heads/main", enabled: Bool = true, rules: IdentityRules, ssh: SSHProfile = SSHProfile(), epochID: UUID = UUID(), groupID: UUID? = nil) {
        self.id = id; self.repositoryID = repositoryID; self.name = name; self.url = url
        self.sourceRef = sourceRef; self.targetRef = targetRef; self.enabled = enabled
        self.rules = rules; self.ssh = ssh; self.epochID = epochID; self.groupID = groupID
    }
    public var presentationID: UUID { groupID ?? id }
    public var sourceBranch: String { String(sourceRef.dropFirst("refs/heads/".count)) }
    public var targetBranch: String { String(targetRef.dropFirst("refs/heads/".count)) }
    public var displayName: String { "\(name) · \(sourceBranch)" }
    public var semanticFingerprint: String { get throws { try Codec.fingerprint(self) } }
}

public struct MappingEpoch: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var targetID: UUID
    public var repositoryID: UUID
    public var url: String
    public var sourceRef: String
    public var targetRef: String
    public var rules: IdentityRules
    public var created: Date
    public init(target: PublishTarget) {
        id = target.epochID; targetID = target.id; repositoryID = target.repositoryID; url = target.url
        sourceRef = target.sourceRef; targetRef = target.targetRef; rules = target.rules; created = Date()
    }
}

public struct CommitMapping: Codable, Hashable, Sendable {
    public var epochID: UUID
    public var canonical: String
    public var published: String
    public var tree: String
    public var canonicalParents: [String]
    public var publishedParents: [String]
    public var direction: String
    public var provenance: String
}

public struct SyncCheckpoint: Codable, Hashable, Sendable {
    public var targetID: UUID
    public var epochID: UUID
    public var canonicalAnchor: String
    public var remoteHead: String
    public var localHeadAtSync: String
    public var tree: String
    public var updated: Date
    public var operation: String
}

public struct PreflightIssue: Codable, Hashable, Sendable, Identifiable {
    public var path: String
    public var reason: String
    public var file: String?
    public var id: String { path + reason + (file ?? "") }
    public init(path: String, reason: String, file: String? = nil) { self.path = path; self.reason = reason; self.file = file }
}

public struct SourceSnapshot: Codable, Hashable, Sendable {
    public var repositoryID: UUID
    public var path: String
    public var commonDirectory: String
    public var branch: String?
    public var head: String?
    public var selectedRef: String
    public var selectedOID: String?
    public var indexDigest: String
    public var configDigest: String
}

public struct RemoteInfo: Codable, Hashable, Sendable, Identifiable {
    public var name: String
    public var fetchConfigured: [String]
    public var pushConfigured: [String]
    public var fetchEffective: [String]
    public var pushEffective: [String]
    public var id: String { name }
}

public struct HistoryIdentity: Hashable, Sendable, Identifiable {
    public var identity: Identity
    public var role: String
    public var count: Int
    public var firstTimestamp: Int64
    public var lastTimestamp: Int64
    public var sampleOID: String
    public var id: String { role + identity.display }
}

public struct BranchHistoryScan: Sendable {
    public var refs: [String]
    public var heads: [String: String]
    public var history: [HistoryIdentity]
    public var commitCount: Int
}

public struct RepositoryInspection: Sendable {
    public var repository: RepositoryRecord
    public var snapshot: SourceSnapshot
    public var issues: [PreflightIssue]
    public var capabilities: [String]
    public var remotes: [RemoteInfo]
    public var author: Identity?
    public var committer: Identity?
    public var identitySources: [String]
    public var branches: [String]
    public var history: [HistoryIdentity]
    public var commitCount: Int
    public var isExecutable: Bool { issues.isEmpty && capabilities.isEmpty && snapshot.selectedOID != nil }
}

public struct RewriteSummary: Codable, Sendable {
    public var head: String
    public var total: Int
    public var created: Int
    public var reused: Int
    public var identityChanges: Int
    public var signaturesRemoved: Int
    public var identityExamples: [String]
    public var identityPreview: [IdentityChangePreview]? = nil
    public var commitPreviews: [CommitPreview]? = nil
}

public enum TaskState: String, Codable, Sendable {
    case prepared, running, verifying, succeeded, failed, cancelled, unknown, needsRecovery
    public var label: String {
        switch self {
        case .prepared: "计划待执行"
        case .running: "执行中"
        case .verifying: "核验中"
        case .succeeded: "已核验成功"
        case .failed: "失败"
        case .cancelled: "已取消"
        case .unknown: "结果待核验"
        case .needsRecovery: "检查恢复记录"
        }
    }
}

public struct BridgeTask: Codable, Sendable, Identifiable, Equatable {
    public var id: UUID
    public var repositoryID: UUID
    public var targetID: UUID?
    public var kind: String
    public var state: TaskState
    public var detail: String
    public var created: Date
    public var updated: Date
    public init(id: UUID = UUID(), repositoryID: UUID, targetID: UUID?, kind: String, state: TaskState = .prepared, detail: String = "") {
        self.id = id; self.repositoryID = repositoryID; self.targetID = targetID; self.kind = kind
        self.state = state; self.detail = Redactor.clean(detail); self.created = Date(); self.updated = Date()
    }
}

public struct ProgressEvent: Sendable {
    public var taskID: UUID?
    public var stage: String
    public var message: String
    public var fraction: Double?
    public var stream: String
    public init(taskID: UUID? = nil, stage: String, message: String, fraction: Double? = nil, stream: String = "app") {
        self.taskID = taskID; self.stage = stage; self.message = Redactor.clean(message); self.fraction = fraction; self.stream = stream
    }
}
public typealias ProgressSink = @Sendable (ProgressEvent) -> Void

public enum Redactor {
    public static func clean(_ text: String) -> String {
        var result = text
        let patterns: [(String, String)] = [
            (#"(?i)(https?://)[^\s/@]+(?::[^\s/@]*)?@"#, "$1[redacted]@"),
            (#"(?i)(authorization\s*[:=]\s*)(?:bearer|basic)\s+[^\s,;]+"#, "$1[redacted]"),
            (#"(?i)bearer\s+[A-Za-z0-9._~+/=-]+"#, "Bearer [redacted]"),
            (#"(?i)((?:access[_-]?token|refresh[_-]?token|token|password|passwd|passphrase|authorization|secret|api[_-]?key)\s*[:=]\s*)(?:"[^"]*"|'[^']*'|[^\s&,;]+)"#, "$1[redacted]"),
            (#"\b(?:gh[pousr]_[A-Za-z0-9_]+|github_pat_[A-Za-z0-9_]+|glpat-[A-Za-z0-9_-]+)\b"#, "[redacted]")
        ]
        for (pattern, replacement) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                result = regex.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: replacement)
            }
        }
        if result.contains("-----BEGIN") && result.contains("PRIVATE KEY-----") { return "[private key redacted]" }
        return result
    }
}
