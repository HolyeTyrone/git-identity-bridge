import Foundation

public struct ProjectRecord: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var isExpanded: Bool

    public init(id: UUID = UUID(), name: String, isExpanded: Bool = true) {
        self.id = id
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.isExpanded = isExpanded
    }

    public func validate() throws {
        guard !name.isEmpty, name.count <= 120,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw BridgeError.invalid("项目名需为 1–120 个字符，不能包含控制字符")
        }
    }
}

extension BridgeEngine {
    @discardableResult
    public func saveProject(_ project: ProjectRecord, repositoryIDs: Set<UUID>) async throws -> ProjectRecord {
        try await withLocks(["configuration"]) {
            let memberships = try await self.store.projectMemberships()
            let visible = Set(try await self.store.repositories().map(\.id))
            var moves: [UUID: HandoffScope] = [:]
            for id in repositoryIDs where memberships[id] != project.id { moves[id] = .project(project.id) }
            for (id, projectID) in memberships where projectID == project.id && visible.contains(id) && !repositoryIDs.contains(id) { moves[id] = .repository(id) }
            let plans = try await self.handoffScopeMoves(moves, memberships: memberships)
            return try await self.store.saveProject(project, repositoryIDs: repositoryIDs, plans: plans)
        }
    }

    public func assignRepositories(_ repositoryIDs: Set<UUID>, to projectID: UUID?) async throws {
        try await withLocks(["configuration"]) {
            let memberships = try await self.store.projectMemberships()
            var moves: [UUID: HandoffScope] = [:]
            for id in repositoryIDs where memberships[id] != projectID { moves[id] = projectID.map(HandoffScope.project) ?? .repository(id) }
            let plans = try await self.handoffScopeMoves(moves, memberships: memberships)
            try await self.store.assignRepositories(repositoryIDs, to: projectID, plans: plans)
        }
    }

    public func removeProject(_ projectID: UUID) async throws {
        try await withLocks(["configuration"]) {
            let memberships = try await self.store.projectMemberships()
            var moves: [UUID: HandoffScope] = [:]
            for (id, owner) in memberships where owner == projectID { moves[id] = .repository(id) }
            let plans = try await self.handoffScopeMoves(moves, memberships: memberships)
            try await self.store.removeProject(projectID, plans: plans)
        }
    }

    public func setProjectExpanded(_ projectID: UUID, expanded: Bool) async throws {
        try await withLocks(["configuration"]) {
            try await self.store.setProjectExpanded(projectID, expanded: expanded)
        }
    }
}
