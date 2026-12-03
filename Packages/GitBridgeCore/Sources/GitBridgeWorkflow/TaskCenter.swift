import Foundation
import Observation
import GitBridgeCore

/// Collects progress events from any thread; repeated progress of one task stage replaces the last event.
final class ProgressBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [ProgressEvent] = []

    func append(_ event: ProgressEvent) {
        lock.lock(); defer { lock.unlock() }
        if event.fraction != nil, let latest = events.last,
           latest.taskID == event.taskID, latest.stage == event.stage, latest.stream == event.stream {
            events[events.count - 1] = event
            return
        }
        events.append(event)
        if events.count > 2000 { events.removeFirst(events.count - 2000) }
    }

    func drain() -> [ProgressEvent] {
        lock.lock(); defer { events = []; lock.unlock() }
        return events
    }
}

/// The single write-operation slot, its cancellation, live events and the persisted task list.
@MainActor @Observable
public final class TaskCenter {
    public let engine: BridgeEngine
    public private(set) var tasks: [BridgeTask] = []
    /// Current session only; the full redacted log is kept per task by the engine.
    public private(set) var events: [ProgressEvent] = []
    public private(set) var activeTitle: String?
    public private(set) var activeStarted: Date?
    public private(set) var lastError: String?
    public var isBusy: Bool { activeTitle != nil }
    private let buffer = ProgressBuffer()
    @ObservationIgnored private var job: Task<Void, Error>?
    @ObservationIgnored private var revision: UInt64?

    public init(engine: BridgeEngine) { self.engine = engine }

    public nonisolated var progressSink: ProgressSink {
        let buffer = buffer
        return { buffer.append($0) }
    }

    /// Runs one write operation. Returns false when refused (busy), failed or cancelled; the reason is in `lastError`.
    @discardableResult
    public func perform(_ title: String, _ operation: @escaping @MainActor () async throws -> Void) async -> Bool {
        if let activeTitle { lastError = "已有操作在进行：\(activeTitle)"; return false }
        activeTitle = title; activeStarted = Date(); lastError = nil
        let job = Task { @MainActor in try await operation() }
        self.job = job
        let monitor = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                await self?.pump()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        var succeeded = true
        do {
            try await job.value
        } catch {
            succeeded = false
            let cancelled = job.isCancelled || error is CancellationError
            let message = cancelled ? "已取消" : Redactor.clean(error.localizedDescription)
            lastError = message
            buffer.append(ProgressEvent(stage: cancelled ? "已取消" : "操作停止", message: message))
        }
        monitor.cancel()
        await monitor.value
        await pump()
        self.job = nil; activeTitle = nil; activeStarted = nil
        return succeeded
    }

    public func cancel() {
        guard let job else { return }
        job.cancel()
        buffer.append(ProgressEvent(stage: "取消请求", message: "正在停止进程；已发生的远端写入会独立核验"))
    }

    public func waitForIdle() async {
        while isBusy { try? await Task.sleep(for: .milliseconds(50)) }
    }

    public func refresh() async {
        revision = nil
        await pump()
    }

    /// Flushes buffered progress events (for read-only operations that run outside the write slot).
    public func drainProgress() {
        let drained = buffer.drain()
        if !drained.isEmpty { events = Array((events + drained).suffix(2000)) }
    }

    public func clearError() { lastError = nil }

    /// Results to verify: pushes whose remote state is unknown and applies needing a check.
    public var needsAttention: [BridgeTask] { tasks.filter { $0.state == .unknown || $0.state == .needsRecovery } }

    public var running: [BridgeTask] { tasks.filter { $0.state == .running || $0.state == .verifying } }

    /// The newest event of a repository's tasks; nil repository = the newest event of all.
    public func latestEvent(repositoryID: UUID?) -> ProgressEvent? {
        guard let repositoryID else { return events.last }
        let ids = Set(tasks.filter { $0.repositoryID == repositoryID }.map(\.id))
        return events.last { $0.taskID.map(ids.contains) ?? false }
    }

    private func pump() async {
        drainProgress()
        if let update = try? await engine.store.changedTasks(since: revision) {
            revision = update.revision
            let sorted = update.tasks.sorted { $0.created > $1.created }
            if sorted != tasks { tasks = sorted }
        }
    }
}
