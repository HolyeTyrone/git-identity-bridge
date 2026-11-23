import Foundation
import GitBridgeCore

struct TargetGroup: Identifiable {
    var members: [PublishTarget]
    var primary: PublishTarget { members.first(where: \.enabled) ?? members[0] }
    var id: UUID { primary.presentationID }
    var enabled: [PublishTarget] { members.filter(\.enabled) }
}

struct BranchChoice: Identifiable {
    var sourceRef: String
    var targetName: String
    var selected: Bool
    var exists: Bool
    var id: String { sourceRef }
    var name: String { String(sourceRef.dropFirst("refs/heads/".count)) }
    var targetRef: String { fullRef(targetName) }
}

struct IdentityCandidate {
    var identity: Identity
    var count: Int
}

struct IdentityMappingDraft: Identifiable, Equatable {
    var id: String
    var fromName: String
    var fromEmail: String
    var name: String
    var email: String
    var count: Int
    var editableSource: Bool
    var source: Identity { Identity(name: fromName, email: fromEmail) }
    var destination: Identity { Identity(name: name, email: email) }
    init(source: Identity, destination: Identity? = nil, count: Int = 0, editableSource: Bool = false) {
        id = source.name.isEmpty && source.email.isEmpty ? UUID().uuidString : String(Codec.digest(Data(source.display.utf8)).prefix(12))
        fromName = source.name; fromEmail = source.email
        name = destination?.name ?? source.name; email = destination?.email ?? source.email
        self.count = count; self.editableSource = editableSource
    }
}

struct TransformDraft: Equatable {
    var mode: String
    var name: String
    var email: String
    var rows: [IdentityMappingDraft]
    init(_ transform: IdentityTransform) {
        name = ""; email = ""; rows = []
        switch transform {
        case .preserve: mode = "preserve"
        case .unify(let identity): mode = "unify"; name = identity.name; email = identity.email
        case .mapping(let entries):
            mode = "mapping"
            rows = entries.map { IdentityMappingDraft(source: $0.from, destination: $0.to, editableSource: true) }
        }
    }
    init(coAuthors transform: CoAuthorTransform) {
        switch transform {
        case .preserve: self.init(.preserve)
        case .remove: self.init(.preserve); mode = "remove"
        case .unify(let identity): self.init(.unify(identity))
        case .mapping(let entries): self.init(.mapping(entries))
        }
    }
    func coAuthorValue() throws -> CoAuthorTransform {
        if mode == "remove" { return .remove }
        switch try value() {
        case .preserve: return .preserve
        case .unify(let identity): return .unify(identity)
        case .mapping(let entries): return .mapping(entries)
        }
    }
    mutating func include(_ candidates: [IdentityCandidate]) {
        let identities = Set(candidates.map(\.identity))
        rows.removeAll { !identities.contains($0.source) && !$0.editableSource && $0.source == $0.destination }
        for index in rows.indices { rows[index].count = 0 }
        for candidate in candidates {
            if let index = rows.firstIndex(where: { $0.source == candidate.identity }) {
                rows[index].count += candidate.count
                rows[index].editableSource = false
            } else { rows.append(IdentityMappingDraft(source: candidate.identity, count: candidate.count)) }
        }
    }
    mutating func fill() {
        for index in rows.indices {
            if !name.isEmpty { rows[index].name = name }
            if !email.isEmpty { rows[index].email = email }
        }
    }
    mutating func reset() {
        for index in rows.indices { rows[index].name = rows[index].fromName; rows[index].email = rows[index].fromEmail }
    }
    func value() throws -> IdentityTransform {
        let result: IdentityTransform
        switch mode {
        case "preserve": result = .preserve
        case "unify": result = .unify(Identity(name: name, email: email))
        default:
            guard Set(rows.map(\.source)).count == rows.count else { throw BridgeError.invalid("同一个原姓名/邮箱出现了多个映射，请合并重复行") }
            // Validate unchanged/manual rows too, so an unfinished blank row is visible.
            for row in rows { try row.source.validate(); try row.destination.validate() }
            result = .mapping(rows.filter { $0.source != $0.destination }.map { IdentityReplacement(from: $0.source, to: $0.destination) })
        }
        try result.validate(); return result
    }
}
