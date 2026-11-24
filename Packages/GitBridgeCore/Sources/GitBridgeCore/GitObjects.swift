import Foundation

public struct CommitIdentityField: Sendable {
    public var raw: Data
    public var identity: Identity
    public var suffix: Data
    public var timestamp: Int64
    public init(_ bytes: Data) throws {
        let raw = Data(bytes)
        guard let close = raw.lastIndex(of: 62), let open = raw[..<close].lastIndex(of: 60), open > raw.startIndex,
              raw[raw.index(before: open)] == 32 else { throw BridgeError.invalid("无法解析 commit identity header") }
        self.raw = raw
        let nameBytes = raw[..<raw.index(before: open)]
        let emailBytes = raw[raw.index(after: open)..<close]
        identity = Identity(name: String(decoding: nameBytes, as: UTF8.self), email: String(decoding: emailBytes, as: UTF8.self))
        suffix = Data(raw[raw.index(after: close)...])
        let parts = String(decoding: suffix, as: UTF8.self).split(separator: " ")
        guard parts.count == 2, let timestamp = Int64(parts[0]), parts[1].count == 5,
              parts[1].first == "+" || parts[1].first == "-", parts[1].dropFirst().allSatisfy(\.isNumber) else {
            throw BridgeError.invalid("commit identity 时间或 timezone 不合法")
        }
        self.timestamp = timestamp
    }
    public func transformed(_ rule: IdentityTransform) throws -> Data {
        let replacement = rule.apply(identity)
        if replacement == identity { return raw }
        try replacement.validate()
        return Data(replacement.display.utf8) + suffix
    }
}

public struct CommitHeader: Sendable {
    public var key: String
    public var value: Data
}

public struct CommitObject: Sendable {
    public var raw: Data
    public var headers: [CommitHeader]
    public var message: Data
    public var tree: String
    public var parents: [String]
    public var author: CommitIdentityField
    public var committer: CommitIdentityField
    public init(data: Data) throws {
        let bytes = Data(data)
        guard !bytes.contains(0) else { throw BridgeError.invalid("commit 含 NUL；Git fsck 不接受此对象，源对象保持原样") }
        guard let boundary = bytes.range(of: Data([10, 10])) else { throw BridgeError.invalid("commit 缺少 header/message 边界") }
        raw = bytes; message = Data(bytes[boundary.upperBound...])
        var headers: [CommitHeader] = []
        for part in bytes[..<boundary.lowerBound].split(separator: 10, omittingEmptySubsequences: false) {
            if part.first == 32 {
                guard !headers.isEmpty else { throw BridgeError.invalid("commit continuation header 没有前置字段") }
                headers[headers.count - 1].value.append(10); headers[headers.count - 1].value.append(contentsOf: part)
            } else {
                guard let space = part.firstIndex(of: 32), space > part.startIndex else { throw BridgeError.invalid("commit header 不合法") }
                let key = String(decoding: part[..<space], as: UTF8.self)
                headers.append(CommitHeader(key: key, value: Data(part[part.index(after: space)...])))
            }
        }
        func unique(_ key: String) throws -> Data {
            let values = headers.filter { $0.key == key }
            guard values.count == 1 else { throw BridgeError.invalid("commit \(key) header 缺失或重复") }
            return values[0].value
        }
        tree = String(decoding: try unique("tree"), as: UTF8.self); try ObjectID.validate(tree)
        parents = try headers.filter { $0.key == "parent" }.map {
            let oid = String(decoding: $0.value, as: UTF8.self); try ObjectID.validate(oid); return oid
        }
        guard Set(parents).count == parents.count else { throw BridgeError.mapping("commit 含重复 parent；不能自动映射") }
        author = try CommitIdentityField(unique("author")); committer = try CommitIdentityField(unique("committer"))
        self.headers = headers
    }
    public var coAuthors: CoAuthorTrailers { CoAuthorTrailers(message: message) }
    public func rewrite(author authorRule: IdentityTransform, committer committerRule: IdentityTransform, parents newParents: [String], coAuthors coAuthorRule: CoAuthorTransform = .preserve) throws -> (data: Data, changedIdentity: Bool, signaturesRemoved: Int) {
        guard newParents.count == parents.count, Set(newParents).count == newParents.count else { throw BridgeError.mapping("parent 映射发生折叠，自动改写已阻断") }
        for oid in newParents { try ObjectID.validate(oid) }
        let newAuthor = try author.transformed(authorRule), newCommitter = try committer.transformed(committerRule)
        let newMessage = try coAuthors.rewrite(coAuthorRule)
        let identityChanged = newAuthor != author.raw || newCommitter != committer.raw || newMessage != message
        if !identityChanged && newParents == parents { return (raw, false, 0) }
        var result = Data(), parentIndex = 0, signatures = 0
        for header in headers {
            if ["gpgsig", "gpgsig-sha256", "mergetag"].contains(header.key) { signatures += 1; continue }
            let value: Data
            switch header.key {
            case "author": value = newAuthor
            case "committer": value = newCommitter
            case "parent": value = Data(newParents[parentIndex].utf8); parentIndex += 1
            default: value = header.value
            }
            result.append(contentsOf: (header.key + " ").utf8); result.append(value); result.append(10)
        }
        result.append(10); result.append(newMessage)
        return (result, identityChanged, signatures)
    }
}

public struct BinaryObject: Sendable {
    public var oid: String
    public var type: String
    public var data: Data
}

public enum GitObjects {
    public static func batch(_ ids: [String], in git: GitClient) async throws -> [BinaryObject] {
        if ids.isEmpty { return [] }
        for oid in ids { try ObjectID.validate(oid) }
        let output = try await git.checked(["cat-file", "--batch"], input: Data((ids.joined(separator: "\n") + "\n").utf8)).stdout
        var position = output.startIndex
        var objects: [BinaryObject] = []
        for expected in ids {
            guard let end = output[position...].firstIndex(of: 10) else { throw BridgeError.invalid("cat-file batch header 被截断") }
            let header = String(decoding: output[position..<end], as: UTF8.self).split(separator: " ")
            guard header.count == 3, String(header[0]) == expected, let size = Int(header[2]), size >= 0,
                  size < 120 * 1024 * 1024 else { throw BridgeError.mapping("Git 对象缺失或 batch size 异常：\(expected)") }
            position = output.index(after: end)
            guard output.distance(from: position, to: output.endIndex) >= size + 1 else { throw BridgeError.invalid("cat-file 对象正文被截断") }
            let objectEnd = output.index(position, offsetBy: size)
            guard output[objectEnd] == 10 else { throw BridgeError.invalid("cat-file batch 对象边界不正确") }
            objects.append(BinaryObject(oid: expected, type: String(header[1]), data: Data(output[position..<objectEnd])))
            position = output.index(after: objectEnd)
        }
        guard position == output.endIndex else { throw BridgeError.invalid("cat-file batch 存在额外未解析字节") }
        return objects
    }
    public static func commit(_ oid: String, in git: GitClient) async throws -> CommitObject {
        let objects = try await batch([oid], in: git)
        guard let object = objects.first, object.type == "commit" else { throw BridgeError.invalid("目标不是 commit 对象") }
        return try CommitObject(data: object.data)
    }
    public static func writeCommit(_ data: Data, in git: GitClient) async throws -> String {
        _ = try CommitObject(data: data)
        let oid = try await git.text(["hash-object", "-t", "commit", "-w", "--stdin"], input: data)
        try ObjectID.validate(oid); return oid
    }
    public static func commits(_ head: String, excluding: String? = nil, in git: GitClient) async throws -> [String] {
        try await commits(head, excludingMany: excluding.map { [$0] } ?? [], in: git)
    }
    public static func commits(_ head: String, excludingMany: [String], in git: GitClient) async throws -> [String] {
        try ObjectID.validate(head)
        var args = ["rev-list", "--topo-order", "--reverse", head]
        for oid in excludingMany { try ObjectID.validate(oid); args.append("^" + oid) }
        args.append("--")
        return try await git.text(args).split(separator: "\n").map(String.init)
    }
}
