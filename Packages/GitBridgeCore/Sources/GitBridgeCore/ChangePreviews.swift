import Foundation

public enum IdentityRole: String, Codable, Hashable, Sendable, CaseIterable {
    case author, committer, coAuthor
    public var label: String {
        switch self { case .author: "Author"; case .committer: "Committer"; case .coAuthor: "Co-Author 协作者" }
    }
    var order: Int { Self.allCases.firstIndex(of: self)! }
}

public struct IdentityChangePreview: Codable, Hashable, Identifiable, Sendable {
    public var role: IdentityRole
    public var from: Identity?
    public var to: Identity?
    public var commitCount: Int
    public var changed: Bool { from != to }
    public var id: String { Codec.digest(Data((role.rawValue + "\0" + (from?.display ?? "absent") + "\0" + (to?.display ?? "absent")).utf8)) }

    public init(role: IdentityRole, from: Identity?, to: Identity?, commitCount: Int) {
        self.role = role; self.from = from; self.to = to; self.commitCount = commitCount
    }
}

public struct CommitPreview: Codable, Hashable, Identifiable, Sendable {
    public var oid: String
    public var title: String
    public var author: Identity
    public var committer: Identity
    public var timestamp: Int64
    public var coAuthors: [Identity]? = nil
    public var id: String { oid }

    public init(oid: String, commit: CommitObject) {
        self.oid = oid
        let firstLine = commit.message.prefix(while: { $0 != 10 && $0 != 13 })
        let title = String(decoding: firstLine.prefix(1024), as: UTF8.self).trimmingCharacters(in: .whitespaces)
        self.title = title.isEmpty ? "（没有提交标题）" : String(Redactor.clean(title).prefix(240))
        self.author = commit.author.identity
        self.committer = commit.committer.identity
        self.timestamp = commit.committer.timestamp
        let identities = commit.coAuthors.identities
        if !identities.isEmpty { self.coAuthors = identities }
    }
}

public enum FileChangeKind: String, Codable, Hashable, Sendable {
    case added, modified, deleted, renamed, copied, typeChanged
    public var label: String {
        switch self {
        case .added: "新增"
        case .modified: "修改"
        case .deleted: "删除"
        case .renamed: "重命名"
        case .copied: "复制"
        case .typeChanged: "类型变化"
        }
    }
}

public struct FileChangePreview: Codable, Hashable, Identifiable, Sendable {
    public var path: String
    public var previousPath: String?
    public var kind: FileChangeKind
    public var id: String { Codec.digest(Data((kind.rawValue + "\0" + (previousPath ?? "") + "\0" + path).utf8)) }

    public init(path: String, previousPath: String? = nil, kind: FileChangeKind) {
        self.path = path; self.previousPath = previousPath; self.kind = kind
    }
}

struct IdentityPreviewAccumulator: Sendable {
    private var rows: [String: IdentityChangePreview] = [:]

    mutating func record(_ role: IdentityRole, from: Identity?, to: Identity?) {
        let row = IdentityChangePreview(role: role, from: from, to: to, commitCount: 1)
        if var existing = rows[row.id] {
            existing.commitCount += 1; rows[row.id] = existing
        } else { rows[row.id] = row }
    }

    mutating func recordCoAuthors(from original: CommitObject, to rewritten: CommitObject) {
        let before = original.coAuthors.entries.map(\.previewIdentity)
        let after = rewritten.coAuthors.entries.map(\.previewIdentity)
        var seen: Set<String> = []
        // Preserve/mapping retain order; removal omits the whole Co-Author set.
        // Reused import maps can add signatures back when publishing to their
        // observed remote OID, so absence is represented on either side.
        for index in 0..<max(before.count, after.count) {
            let from = index < before.count ? before[index] : nil
            let to = index < after.count ? after[index] : nil
            let row = IdentityChangePreview(role: .coAuthor, from: from, to: to, commitCount: 1)
            if seen.insert(row.id).inserted { record(.coAuthor, from: from, to: to) }
        }
    }

    var transitions: [IdentityChangePreview] {
        rows.values.sorted {
            if $0.role != $1.role { return $0.role.order < $1.role.order }
            let lhs = $0.from?.display ?? "", rhs = $1.from?.display ?? ""
            if lhs != rhs { return lhs.localizedStandardCompare(rhs) == .orderedAscending }
            return ($0.to?.display ?? "").localizedStandardCompare($1.to?.display ?? "") == .orderedAscending
        }
    }
}

public enum GitChangePreviews {
    public static func files(from: String, to: String, in git: GitClient) async throws -> [FileChangePreview] {
        let bytes = try await git.checked(["diff", "--name-status", "-z", "--find-renames", "--no-ext-diff", "--no-textconv", from, to, "--"]).stdout
        return try parseFiles(bytes)
    }

    public static func parseFiles(_ data: Data) throws -> [FileChangePreview] {
        guard data.isEmpty || data.last == 0 else { throw BridgeError.invalid("文件变更预览缺少 NUL 结束边界") }
        var fields = data.split(separator: 0, omittingEmptySubsequences: false)
        if fields.last?.isEmpty == true { fields.removeLast() }
        var result: [FileChangePreview] = [], index = 0
        while index < fields.count {
            let status = String(decoding: fields[index], as: UTF8.self); index += 1
            guard index < fields.count, !fields[index].isEmpty else { throw BridgeError.invalid("文件变更预览被截断") }
            let path = String(decoding: fields[index], as: UTF8.self); index += 1
            let kind: FileChangeKind
            switch status.first {
            case "A": kind = .added
            case "M": kind = .modified
            case "D": kind = .deleted
            case "T": kind = .typeChanged
            case "R", "C":
                guard index < fields.count, !fields[index].isEmpty else { throw BridgeError.invalid("重命名预览缺少目标路径") }
                let destination = String(decoding: fields[index], as: UTF8.self); index += 1
                result.append(FileChangePreview(path: destination, previousPath: path, kind: status.first == "R" ? .renamed : .copied))
                continue
            default: throw BridgeError.invalid("无法识别文件变更类型")
            }
            result.append(FileChangePreview(path: path, kind: kind))
        }
        return result
    }
}
