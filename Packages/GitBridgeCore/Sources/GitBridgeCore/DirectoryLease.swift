import Foundation
import Darwin

private final class LeaseRegistry: @unchecked Sendable {
    static let shared = LeaseRegistry()
    let lock = NSLock()
    var entries: [String: (Int32, Int)] = [:]
    var gates: [String: RepositoryGate] = [:]
}

final class DirectoryLease: @unchecked Sendable {
    private let key: String
    private var closed = false
    init(root: URL) throws {
        key = root.path
        let registry = LeaseRegistry.shared
        registry.lock.lock(); defer { registry.lock.unlock() }
        if let (descriptor, count) = registry.entries[key] { registry.entries[key] = (descriptor, count + 1); return }
        let path = root.appendingPathComponent("app.lock").path
        let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw BridgeError.invalid("应用状态目录无法创建进程锁") }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { close(descriptor); throw BridgeError.invalid("另一个 Git Identity Bridge 进程正在使用此状态目录") }
        registry.entries[key] = (descriptor, 1)
    }
    func release() {
        let registry = LeaseRegistry.shared
        registry.lock.lock(); defer { registry.lock.unlock() }
        guard !closed else { return }; closed = true
        if let (descriptor, count) = registry.entries[key] {
            if count == 1 { _ = flock(descriptor, LOCK_UN); close(descriptor); registry.entries.removeValue(forKey: key) }
            else { registry.entries[key] = (descriptor, count - 1) }
        }
    }
    deinit { release() }
    static func gate(root: URL) -> RepositoryGate {
        let registry = LeaseRegistry.shared
        registry.lock.lock(); defer { registry.lock.unlock() }
        if let existing = registry.gates[root.path] { return existing }
        let gate = RepositoryGate(); registry.gates[root.path] = gate; return gate
    }
}
