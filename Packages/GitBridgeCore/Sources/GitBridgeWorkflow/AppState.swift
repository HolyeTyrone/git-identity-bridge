import Foundation
import Observation
import GitBridgeCore

public enum SidebarItem: Hashable, Sendable {
    case project(UUID)
    /// An ungrouped repository: its own handoff scope.
    case repository(UUID)
    case peer(UUID)
    case tasks
}

public enum SheetRoute: Identifiable {
    case newProject
    case editProject(UUID)
    /// After saving, continue to the handoff settings of `then`.
    case addPeer(then: HandoffScope?, thenSend: Bool = false)
    case handoffSettings(HandoffScope, peerID: UUID, thenSend: Bool)
    case receive(ReceiveFlow)
    case send(SendFlow)
    case legacy

    public var id: String {
        switch self {
        case .newProject: "new-project"
        case .editProject(let id): "edit-project-\(id.uuidString)"
        case .addPeer: "add-peer"
        case .handoffSettings(let scope, let peerID, _): "settings-\(scope.key)-\(peerID.uuidString)"
        case .receive(let flow): "receive-\(flow.id.uuidString)"
        case .send(let flow): "send-\(flow.id.uuidString)"
        case .legacy: "legacy"
        }
    }
}

/// Selection, sheet routing and the remembered peer of each scope.
@MainActor @Observable
public final class AppState {
    public private(set) var library: LibraryStore
    public private(set) var tasks: TaskCenter
    public private(set) var handoff: HandoffController
    public var selection: SidebarItem?
    /// The repository detail page shown over the scope overview.
    public var detailRepositoryID: UUID?
    public var sheet: SheetRoute?
    public var welcomeDismissed = false
    public private(set) var ready = false
    public private(set) var rootPath: String
    @ObservationIgnored private let defaults: UserDefaults
    private var peerChoices = 0

    public init(engine: BridgeEngine, defaults: UserDefaults = .standard) {
        let library = LibraryStore(engine: engine), tasks = TaskCenter(engine: engine)
        self.library = library; self.tasks = tasks
        handoff = HandoffController(library: library, tasks: tasks)
        rootPath = engine.root.path
        self.defaults = defaults
    }

    public var engine: BridgeEngine { library.engine }

    /// Startup, recovery and verification of pushes whose result was unknown; then the one-time legacy prompt.
    public func bootstrap() async {
        let engine = engine
        ready = await tasks.perform("启动检查") {
            try await engine.startup()
            try await self.library.reload()
            for task in try await engine.store.tasks() where task.kind == "push" && task.state == .unknown {
                if Task.isCancelled { break }
                _ = try? await engine.verifyUnknownPush(taskID: task.id, progress: self.tasks.progressSink)
            }
        }
        guard ready else { return }
        validateSelection()
        await tasks.refresh()
        let key = "LegacyClassificationPrompted.\(rootPath)"
        if !library.unboundGroups.isEmpty, !defaults.bool(forKey: key) {
            defaults.set(true, forKey: key)
            sheet = .legacy
        }
    }

    /// After choosing another Git or restoring a backup.
    public func replaceEngine(_ engine: BridgeEngine) async {
        let old = self.engine
        try? await old.shutdown()
        let library = LibraryStore(engine: engine), tasks = TaskCenter(engine: engine)
        self.library = library; self.tasks = tasks
        handoff = HandoffController(library: library, tasks: tasks)
        rootPath = engine.root.path
        selection = nil; detailRepositoryID = nil; sheet = nil; welcomeDismissed = false; ready = false
        await bootstrap()
    }

    public var currentScope: HandoffScope? {
        switch selection {
        case .project(let id): .project(id)
        case .repository(let id): library.scope(of: id)
        default: nil
        }
    }

    public func peerID(for scope: HandoffScope) -> UUID? {
        _ = peerChoices
        let peers = library.peers
        if let raw = defaults.string(forKey: "HandoffPeer.\(scope.key)"), let id = UUID(uuidString: raw), peers.contains(where: { $0.id == id }) { return id }
        let members = Set(library.repositories(in: scope).map(\.id))
        if let bound = peers.first(where: { peer in peer.bindings.contains { members.contains($0.repositoryID) } }) { return bound.id }
        return peers.first?.id
    }

    public func setPeer(_ peerID: UUID, for scope: HandoffScope) {
        defaults.set(peerID.uuidString, forKey: "HandoffPeer.\(scope.key)")
        peerChoices += 1
    }

    /// Falls back when the selected item or the detail repository disappeared or moved.
    public func validateSelection() {
        if let detail = detailRepositoryID, !library.repositories.contains(where: { $0.id == detail }) { detailRepositoryID = nil }
        switch selection {
        case .project(let id) where library.projects.contains { $0.id == id }: return
        case .repository(let id) where library.repositories.contains { $0.id == id }:
            if let projectID = library.memberships[id] { selection = .project(projectID) }
            return
        case .peer(let id) where library.peers.contains { $0.id == id }: return
        case .tasks: return
        default:
            selection = library.projects.first.map { .project($0.id) } ?? library.ungrouped().first.map { .repository($0.id) }
        }
    }

    public func startSend(replacing: Set<UUID> = []) { route(send: true, replacing: replacing) }
    public func startReceive() { route(send: false, replacing: []) }

    public func recheck() async {
        guard let scope = currentScope, let peerID = peerID(for: scope) else { return }
        await handoff.check(scope, peerID: peerID)
    }

    /// No peer → add one; peer without a binding in this scope → handoff settings first; else the flow.
    private func route(send: Bool, replacing: Set<UUID>) {
        guard let scope = currentScope else { return }
        guard let peerID = peerID(for: scope) else { sheet = .addPeer(then: scope, thenSend: send); return }
        let members = Set(library.repositories(in: scope).map(\.id))
        let bound = library.peers.first { $0.id == peerID }?.bindings.contains { members.contains($0.repositoryID) } ?? false
        guard bound else { sheet = .handoffSettings(scope, peerID: peerID, thenSend: send); return }
        if send {
            let flow = SendFlow(scope: scope, peerID: peerID, library: library, tasks: tasks, replacing: replacing)
            sheet = .send(flow)
            Task { await flow.start() }
        } else {
            let flow = ReceiveFlow(scope: scope, peerID: peerID, library: library, tasks: tasks)
            sheet = .receive(flow)
            Task { await flow.start() }
        }
    }
}
