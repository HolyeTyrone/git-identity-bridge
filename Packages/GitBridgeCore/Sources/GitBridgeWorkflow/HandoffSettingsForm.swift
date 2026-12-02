import Foundation
import Observation
import GitBridgeCore

/// One repository row of the handoff settings sheet.
public struct HandoffRow: Identifiable, Hashable, Sendable {
    public var repository: RepositoryRecord
    public var draft: HandoffRepositoryDraft
    /// `refs/heads/…`
    public var localBranches: [String]
    public var currentBranch: String?
    /// Fetch URLs of the source repository's own remotes, for "fill from source remote".
    public var sourceRemoteURLs: [String]
    public var id: UUID { repository.id }
}

/// The handoff settings of one scope × peer: defaults on top, one draft per repository.
@MainActor @Observable
public final class HandoffSettingsForm {
    public let scope: HandoffScope
    public let peerID: UUID
    public let library: LibraryStore
    public private(set) var peer: PeerProfile?
    public var defaults: HandoffDefaults?
    public var rows: [HandoffRow] = []
    /// repositoryID → last read-only check of its saved primary target.
    public private(set) var diagnostics: [UUID: SSHDiagnostic] = [:]
    public private(set) var connectionErrors: [UUID: String] = [:]
    @ObservationIgnored private var savedDefaults: HandoffDefaults?
    @ObservationIgnored private var savedDrafts: [HandoffRepositoryDraft] = []

    public init(scope: HandoffScope, peerID: UUID, library: LibraryStore) {
        self.scope = scope; self.peerID = peerID; self.library = library
    }

    public func load() async throws {
        let engine = library.engine
        peer = library.peers.first { $0.id == peerID }
        defaults = try await engine.handoffDefaults(scope: scope, peerID: peerID)
        var rows: [HandoffRow] = []
        for repository in library.repositories(in: scope) {
            let draft = try await engine.handoffDraft(repositoryID: repository.id, peerID: peerID)
            let inspection = try? await engine.inspector.inspect(repository, includeHistory: false)
            rows.append(HandoffRow(repository: repository, draft: draft, localBranches: inspection?.branches ?? [], currentBranch: inspection?.snapshot.branch,
                                   sourceRemoteURLs: Array(Set(inspection?.remotes.flatMap(\.fetchConfigured) ?? [])).sorted()))
        }
        self.rows = rows
        savedDefaults = defaults; savedDrafts = rows.map(\.draft)
        var diagnostics: [UUID: SSHDiagnostic] = [:]
        let stored = (try? await engine.store.plans(SSHDiagnostic.self, kind: "ssh-diagnostic")) ?? []
        if let peer {
            for row in rows {
                let ids = Set(library.targets(repositoryID: row.id, peer: peer).map(\.id))
                diagnostics[row.id] = stored.filter { ids.contains($0.targetID) }.max { $0.checked < $1.checked }
            }
        }
        self.diagnostics = diagnostics
        connectionErrors = [:]
    }

    public func effectiveURL(_ row: HandoffRow) -> String? {
        row.draft.url ?? defaults?.settings.expandURL(repositoryName: row.repository.name)
    }

    /// Why a participating row cannot be saved; checked before Core sees it.
    public var problems: [UUID: String] {
        var result: [UUID: String] = [:]
        for row in rows where row.draft.participates {
            if row.draft.branchMode == .selected, row.draft.selectedBranches.isEmpty { result[row.id] = "至少选择一个分支"; continue }
            guard let url = effectiveURL(row), !url.trimmingCharacters(in: .whitespaces).isEmpty else { result[row.id] = "缺少地址"; continue }
            do {
                if case .https = try TargetURL.parse(url), url.contains(where: \.isWhitespace) { throw BridgeError.invalid("HTTPS 地址不能包含空格") }
            } catch {
                result[row.id] = "\(row.repository.name) 的地址无效：\(Redactor.clean(error.localizedDescription))"; continue
            }
            if (row.draft.restore ?? defaults?.settings.restore) == .localDefault,
               row.repository.localAuthor == nil || row.repository.localCommitter == nil {
                result[row.id] = "缺少本机身份"
            }
        }
        return result
    }

    public var canSave: Bool {
        guard let defaults, (try? defaults.settings.validate()) != nil else { return false }
        return problems.isEmpty
    }

    public var hasUnsavedChanges: Bool { defaults != savedDefaults || rows.map(\.draft) != savedDrafts }

    /// Saves defaults and every row; returns the repositories whose next send replaces history on the peer.
    public func save() async throws -> [RepositoryRecord] {
        guard let defaults else { throw BridgeError.invalid("交接设置尚未读取") }
        let result = try await library.saveHandoff(scope: scope, peerID: peerID, defaults: defaults, repositories: rows.map(\.draft))
        savedDefaults = defaults; savedDrafts = rows.map(\.draft)
        peer = library.peers.first { $0.id == peerID }
        let ids = Set(result.migrationRepositoryIDs)
        return rows.map(\.repository).filter { ids.contains($0.id) }
    }

    /// 「设置本机身份」 from a row whose restore depends on it. Keeps the row's draft.
    public func setLocalIdentity(repositoryID: UUID, author: Identity, committer: Identity) async throws {
        guard let index = rows.firstIndex(where: { $0.id == repositoryID }) else { return }
        var record = rows[index].repository
        record.localAuthor = author; record.localCommitter = committer
        try await library.saveRepository(record)
        rows[index].repository = library.repositories.first { $0.id == repositoryID } ?? record
    }

    /// Read-only `ls-remote` of every participating repository's saved primary target.
    public func checkConnections() async {
        guard !hasUnsavedChanges, let peer = library.peers.first(where: { $0.id == peerID }) else { return }
        for row in rows where row.draft.participates {
            guard let primary = library.targets(repositoryID: row.id, peer: peer).first(where: \.enabled) else { continue }
            do {
                diagnostics[row.id] = try await library.engine.diagnostic(targetID: primary.id)
                connectionErrors[row.id] = nil
            } catch {
                connectionErrors[row.id] = Redactor.clean(error.localizedDescription)
            }
        }
    }
}
