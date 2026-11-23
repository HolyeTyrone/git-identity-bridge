import Foundation

/// Co-Author is a message trailer, independent of the Author/Committer headers.
public enum CoAuthorTransform: Codable, Hashable, Sendable {
    case preserve
    case remove
    case unify(Identity)
    case mapping([IdentityReplacement])

    public func apply(_ original: Identity) -> Identity? {
        switch self {
        case .preserve: original
        case .remove: nil
        case .unify(let identity): identity
        case .mapping(let entries): IdentityTransform.mapping(entries).apply(original)
        }
    }

    public func validate() throws {
        switch self {
        case .preserve, .remove: break
        case .unify(let identity): try IdentityTransform.unify(identity).validate()
        case .mapping(let entries): try IdentityTransform.mapping(entries).validate()
        }
    }

    public var summary: String {
        switch self {
        case .preserve: "保留协作者署名"
        case .remove: "移除所有协作者署名"
        case .unify(let identity): "协作者统一为 \(identity.display)"
        case .mapping(let entries): "协作者指定映射 \(entries.count) 项"
        }
    }
}

/// A byte-oriented parser for the conventional terminal Git trailer block.
/// Only that block is examined; prose, other trailers and patch bytes stay intact.
public struct CoAuthorTrailers: Sendable {
    public struct Entry: Sendable {
        public let identity: Identity?
        public let range: Range<Int>
        fileprivate let valueRange: Range<Int>
        // Used only for a removal preview; it is never a mapping candidate.
        public var previewIdentity: Identity {
            identity ?? Identity(name: "（格式无法解析的协作者字段）", email: "")
        }
    }

    public let entries: [Entry]
    public var identities: [Identity] { entries.compactMap(\.identity) }
    private let message: Data

    public init(message: Data) {
        self.message = Data(message)
        entries = Self.parse(Array(message))
    }

    public func rewrite(_ rule: CoAuthorTransform) throws -> Data {
        try rule.validate()
        if rule == .preserve || entries.isEmpty { return message }
        var result = Data(), offset = 0
        for entry in entries {
            let range: Range<Int>
            let replacement: Data
            if rule == .remove {
                range = entry.range; replacement = Data()
            } else {
                guard let original = entry.identity, let identity = rule.apply(original) else {
                    throw BridgeError.invalid("Co-Author trailer 的姓名/邮箱无法解析；请选择保留或移除，不能自动猜测身份")
                }
                if identity == original { continue }
                range = entry.valueRange; replacement = Data(identity.display.utf8)
            }
            result.append(message[offset..<range.lowerBound])
            result.append(replacement)
            offset = range.upperBound
        }
        result.append(message[offset...])
        return result
    }

    private struct Line {
        var start: Int
        var contentEnd: Int
        var end: Int
    }
    private struct Field {
        var first: Int
        var last: Int
        var valueStart: Int
        var isCoAuthor: Bool
    }

    private static func parse(_ bytes: [UInt8]) -> [Entry] {
        var lines: [Line] = [], offset = 0
        while offset < bytes.count {
            let start = offset
            while offset < bytes.count && bytes[offset] != 10 { offset += 1 }
            var contentEnd = offset
            if contentEnd > start && bytes[contentEnd - 1] == 13 { contentEnd -= 1 }
            if offset < bytes.count { offset += 1 }
            lines.append(Line(start: start, contentEnd: contentEnd, end: offset))
        }
        func isSpace(_ byte: UInt8) -> Bool { byte == 32 || byte == 9 }
        func trimmed(_ line: Line) -> Range<Int> {
            var start = line.start, end = line.contentEnd
            while start < end && isSpace(bytes[start]) { start += 1 }
            while end > start && isSpace(bytes[end - 1]) { end -= 1 }
            return start..<end
        }
        // Like Git's trailer convention, a patch divider ends the message body.
        var end = lines.firstIndex { Array(bytes[$0.start..<$0.contentEnd]) == [45, 45, 45] } ?? lines.count
        while end > 0 && trimmed(lines[end - 1]).isEmpty { end -= 1 }
        guard end > 0 else { return [] }
        var start = end - 1
        while start > 0 && !trimmed(lines[start - 1]).isEmpty { start -= 1 }
        // Git reserves the first paragraph as the commit title/body.
        guard start > 0 else { return [] }
        var fields: [Field] = []
        for index in start..<end {
            let line = lines[index]
            if isSpace(bytes[line.start]) {
                guard !fields.isEmpty else { return [] }
                fields[fields.count - 1].last = index
                continue
            }
            guard let colon = (line.start..<line.contentEnd).first(where: { bytes[$0] == 58 }) else { return [] }
            var keyEnd = colon
            while keyEnd > line.start && isSpace(bytes[keyEnd - 1]) { keyEnd -= 1 }
            guard keyEnd > line.start else { return [] }
            let key = bytes[line.start..<keyEnd]
            guard key.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }) else { return [] }
            var valueStart = colon + 1
            while valueStart < line.contentEnd && isSpace(bytes[valueStart]) { valueStart += 1 }
            let normalized = key.map { (65...90).contains($0) ? $0 + 32 : $0 }
            fields.append(Field(first: index, last: index, valueStart: valueStart, isCoAuthor: normalized == Array("co-authored-by".utf8)))
        }
        return fields.filter(\.isCoAuthor).map { field in
            let first = lines[field.first], last = lines[field.last]
            var valueEnd = last.contentEnd
            while valueEnd > last.start && isSpace(bytes[valueEnd - 1]) { valueEnd -= 1 }
            var unfolded = Data(bytes[field.valueStart..<lines[field.first].contentEnd])
            if field.last > field.first {
                for index in (field.first + 1)...field.last {
                    unfolded.append(32); unfolded.append(contentsOf: bytes[trimmed(lines[index])])
                }
            }
            let identity: Identity?
            if let text = String(data: unfolded, encoding: .utf8)?.trimmingCharacters(in: .whitespaces),
               text.last == ">", let open = text.lastIndex(of: "<") {
                let candidate = Identity(name: String(text[..<open]).trimmingCharacters(in: .whitespaces),
                                         email: String(text[text.index(after: open)..<text.index(before: text.endIndex)]))
                identity = (try? candidate.validate()) != nil ? candidate : nil
            } else { identity = nil }
            return Entry(identity: identity, range: first.start..<last.end,
                         valueRange: field.valueStart..<max(field.valueStart, valueEnd))
        }
    }
}
