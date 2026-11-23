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
            try await self.store.saveProject(project, repositoryIDs: repositoryIDs)
        }
    }

    public func assignRepositories(_ repositoryIDs: Set<UUID>, to projectID: UUID?) async throws {
        try await withLocks(["configuration"]) {
            try await self.store.assignRepositories(repositoryIDs, to: projectID)
        }
    }

    public func removeProject(_ projectID: UUID) async throws {
        try await withLocks(["configuration"]) { try await self.store.removeProject(projectID) }
    }

    public func setProjectExpanded(_ projectID: UUID, expanded: Bool) async throws {
        try await withLocks(["configuration"]) {
            try await self.store.setProjectExpanded(projectID, expanded: expanded)
        }
    }
}
