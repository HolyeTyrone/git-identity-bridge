import Foundation
import Darwin
import CryptoKit

public enum FileSystem {
    public static func canonicalURL(_ url: URL) -> URL {
        let standard = url.standardizedFileURL
        if let resolved = realpath(standard.path, nil) {
            defer { free(resolved) }
            return URL(fileURLWithPath: String(cString: resolved), isDirectory: url.hasDirectoryPath)
        }
        let parent = standard.deletingLastPathComponent()
        if parent.path == standard.path { return standard }
        return canonicalURL(parent).appendingPathComponent(standard.lastPathComponent, isDirectory: url.hasDirectoryPath)
    }
    public static func files(in directory: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(at: canonicalURL(directory), includingPropertiesForKeys: [.isRegularFileKey], options: []) else { return [] }
        return enumerator.allObjects.compactMap { $0 as? URL }
    }
    public static func directory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    public static func write(_ data: Data, to url: URL) throws {
        try directory(url.deletingLastPathComponent())
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    public static func json<T: Encodable>(_ value: T, to url: URL) throws { try write(Codec.encode(value), to: url) }
    public static func read<T: Decodable>(_ type: T.Type, from url: URL) throws -> T { try Codec.decode(type, Data(contentsOf: url)) }
    public static func fileDigest(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

public actor RepositoryGate {
    private var held: Set<String> = []
    private var waiting: [String: [(UUID, CheckedContinuation<Bool, Never>)]] = [:]
    public init() {}
    public func acquire(_ key: String) async throws {
        try Task.checkCancellation()
        if held.insert(key).inserted { return }
        let id = UUID()
        let granted = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume(returning: false) }
                else { waiting[key, default: []].append((id, continuation)) }
            }
        } onCancel: { Task { await self.cancelWaiter(key, id: id) } }
        guard granted else { throw BridgeError.cancelled }
        if Task.isCancelled { release(key); throw BridgeError.cancelled }
    }
    private func cancelWaiter(_ key: String, id: UUID) {
        if let index = waiting[key]?.firstIndex(where: { $0.0 == id }), let item = waiting[key]?.remove(at: index) { item.1.resume(returning: false) }
    }
    public func release(_ key: String) {
        if var queue = waiting[key], !queue.isEmpty {
            let first = queue.removeFirst(); waiting[key] = queue; first.1.resume(returning: true)
        } else { held.remove(key); waiting.removeValue(forKey: key) }
    }
}

public final class TaskLog: @unchecked Sendable {
    private let lock = NSLock()
    private let url: URL
    private let sink: ProgressSink?
    public init(root: URL, taskID: UUID, sink: ProgressSink?) {
        url = root.appendingPathComponent("logs/\(taskID.uuidString).jsonl"); self.sink = sink
        try? FileSystem.directory(url.deletingLastPathComponent())
    }
    public func emit(_ event: ProgressEvent) {
        lock.lock()
        let value: [String: String] = ["time": ISO8601DateFormatter().string(from: Date()), "stage": Redactor.clean(event.stage), "message": Redactor.clean(event.message), "stream": event.stream]
        if let data = try? Codec.encode(value) {
            if !FileManager.default.fileExists(atPath: url.path) { _ = FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
            if let handle = try? FileHandle(forWritingTo: url) { defer { try? handle.close() }; do { try handle.seekToEnd(); try handle.write(contentsOf: data + Data([10])) } catch {} }
        }
        lock.unlock(); sink?(event)
    }
}
