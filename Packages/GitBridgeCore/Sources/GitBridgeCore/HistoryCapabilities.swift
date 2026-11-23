import Foundation

enum HistoryCapabilities {
    struct Metadata { var oid: String; var type: String; var size: Int }
    static func scan(head: String, git: GitClient, progress: ProgressSink? = nil) async throws -> [String] {
        progress?(ProgressEvent(stage: "历史能力检查", message: "读取当前分支的完整可达对象"))
        let ids = try await git.text(["rev-list", "--objects", "--no-object-names", head, "--"]).split(separator: "\n").map(String.init)
        var trees: [Metadata] = [], smallBlobs: [Metadata] = []
        for start in stride(from: 0, to: ids.count, by: 512) {
            try Task.checkCancellation()
            let chunk = Array(ids[start..<min(start + 512, ids.count)])
            for oid in chunk { try ObjectID.validate(oid) }
            let output = try await git.text(["cat-file", "--batch-check"], input: Data((chunk.joined(separator: "\n") + "\n").utf8))
            let lines = output.split(separator: "\n")
            guard lines.count == chunk.count else { throw BridgeError.mapping("历史对象 metadata 数量不匹配") }
            for (index, line) in lines.enumerated() {
                let parts = line.split(separator: " ")
                guard parts.count == 3, parts[0] == chunk[index], let size = Int(parts[2]), size >= 0 else { throw BridgeError.mapping("历史对象缺失或 metadata 被截断") }
                let item = Metadata(oid: String(parts[0]), type: String(parts[1]), size: size)
                if item.type == "tree" { trees.append(item) }
                else if item.type == "blob", size <= 1024 { smallBlobs.append(item) }
            }
            progress?(ProgressEvent(stage: "历史对象检查", message: "\(min(start + 512, ids.count))/\(ids.count) objects", fraction: Double(min(start + 512, ids.count)) / Double(ids.count)))
        }
        let hashBytes = try await git.text(["rev-parse", "--show-object-format"]) == "sha256" ? 32 : 20
        var hasGitlink = false, attributeIDs: Set<String> = [], findings: Set<String> = []
        for chunk in chunks(trees) {
            try Task.checkCancellation()
            for tree in try await GitObjects.batch(chunk.map(\.oid), in: git) {
                var offset = tree.data.startIndex
                while offset < tree.data.endIndex {
                    guard let space = tree.data[offset...].firstIndex(of: 32), let nul = tree.data[space...].firstIndex(of: 0) else { throw BridgeError.invalid("二进制 tree 对象被截断") }
                    let mode = String(decoding: tree.data[offset..<space], as: UTF8.self)
                    let name = Data(tree.data[tree.data.index(after: space)..<nul])
                    let hashStart = tree.data.index(after: nul)
                    guard tree.data.distance(from: hashStart, to: tree.data.endIndex) >= hashBytes else { throw BridgeError.invalid("tree OID 字节长度不正确") }
                    let hashEnd = tree.data.index(hashStart, offsetBy: hashBytes)
                    if mode == "160000" { hasGitlink = true }
                    if name == Data(".gitattributes".utf8) || name == Data(".lfsconfig".utf8) {
                        attributeIDs.insert(tree.data[hashStart..<hashEnd].map { String(format: "%02x", $0) }.joined())
                    }
                    offset = hashEnd
                }
            }
            progress?(ProgressEvent(stage: "历史 tree 检查", message: "检查历史 gitlink 与 attributes · 当前批次 \(chunk.count) trees"))
        }
        if hasGitlink { findings.insert("历史含 gitlink/submodule：V1 不迁移子仓库对象") }
        let attrs = Array(attributeIDs)
        for start in stride(from: 0, to: attrs.count, by: 16) {
            for object in try await GitObjects.batch(Array(attrs[start..<min(start + 16, attrs.count)]), in: git) where object.type == "blob" {
                let text = String(decoding: object.data, as: UTF8.self)
                if text.contains("filter=") { findings.insert("历史属性含外部 filter / LFS（包括已从当前树移除的配置）") }
                if text.range(of: #"\bmerge=(?!text\b|binary\b|union\b)[^\s]+"#, options: .regularExpression) != nil { findings.insert("历史属性含自定义 merge driver") }
            }
        }
        for chunk in chunks(smallBlobs) {
            try Task.checkCancellation()
            for object in try await GitObjects.batch(chunk.map(\.oid), in: git) {
                if object.data.starts(with: Data("version https://git-lfs.github.com/spec/v1".utf8)),
                   object.data.range(of: Data("oid sha256:".utf8)) != nil,
                   object.data.range(of: Data("size ".utf8)) != nil { findings.insert("可达历史含 LFS pointer：尚未迁移 LFS 实体对象") }
            }
            progress?(ProgressEvent(stage: "历史 blob 检查", message: "检查历史 LFS pointer · 当前批次 \(chunk.count) blobs"))
        }
        return findings.sorted()
    }
    private static func chunks(_ values: [Metadata]) -> [[Metadata]] {
        var result: [[Metadata]] = [], current: [Metadata] = [], size = 0
        for item in values {
            if !current.isEmpty && (size + item.size > 8 * 1024 * 1024 || current.count == 128) { result.append(current); current = []; size = 0 }
            current.append(item); size += item.size
        }
        if !current.isEmpty { result.append(current) }; return result
    }
}
