import Foundation
import Darwin
import CProcessSupport

public struct ProcessResult: Sendable {
    public var stdout: Data
    public var stderr: Data
    public var exitCode: Int32
    public var wasCancelled: Bool
    public var timedOut: Bool
    public var outputTruncated: Bool = false
    public var text: String {
        let value = String(decoding: stdout, as: UTF8.self)
        return value.hasSuffix("\n") ? String(value.dropLast()) : value
    }
    public func checked() throws -> ProcessResult {
        if timedOut { throw BridgeError.timeout }
        if wasCancelled { throw BridgeError.cancelled }
        if outputTruncated { throw BridgeError.unsupported("Git 输出超过单次缓冲上限；停止处理以避免使用不完整的仓库数据") }
        guard exitCode == 0 else { throw BridgeError.git(String(decoding: stderr, as: UTF8.self), exitCode) }
        return self
    }
}

private final class ChildControl: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: pid_t?
    private var finished = false
    private var cancelled = false
    private var expired = false
    func install(_ value: pid_t) {
        lock.lock(); pid = value; let stop = cancelled || expired; lock.unlock()
        if stop { terminate() }
    }
    func stop(timeout: Bool = false) {
        lock.lock()
        if timeout { expired = true } else { cancelled = true }
        let active = !finished && pid != nil
        lock.unlock()
        if active { terminate() }
    }
    private func signal(_ signal: Int32) {
        lock.lock()
        if !finished, let pid { _ = gib_signal_group(pid, signal) }
        lock.unlock()
    }
    private func terminate() {
        signal(SIGINT)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.7) { self.signal(SIGTERM) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.7) { self.signal(SIGKILL) }
    }
    func finish() -> (Bool, Bool) {
        lock.lock(); defer { lock.unlock() }
        finished = true; pid = nil
        return (cancelled, expired)
    }
}

private final class OutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()
    private var truncated = false
    func append(_ data: Data, limit: Int) {
        lock.lock(); defer { lock.unlock() }
        let remaining = max(0, limit - bytes.count)
        if data.count > remaining { truncated = true }
        bytes.append(data.prefix(remaining))
    }
    func data() -> Data { lock.lock(); defer { lock.unlock() }; return bytes }
    func wasTruncated() -> Bool { lock.lock(); defer { lock.unlock() }; return truncated }
}

public struct GitRunner: Sendable {
    public var executable: String
    public init(executable: String = "/usr/bin/git") { self.executable = executable }

    public func run(_ arguments: [String], cwd: String? = nil, input: Data = Data(), environment: [String: String] = [:], timeout: TimeInterval = 120, outputLimit: Int = 128 * 1024 * 1024, onOutput: (@Sendable (String, Data) -> Void)? = nil) async throws -> ProcessResult {
        guard !executable.contains("\0"), !arguments.contains(where: { $0.contains("\0") }),
              !environment.contains(where: { $0.key.contains("=") || $0.key.contains("\0") || $0.value.contains("\0") }) else {
            throw BridgeError.invalid("进程参数或环境变量包含 NUL / 非法键")
        }
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") && !$0.key.hasPrefix("GIB_") }
        env["GIT_OPTIONAL_LOCKS"] = "0"
        env["GIT_NO_REPLACE_OBJECTS"] = "1"
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["LC_ALL"] = "C"
        env["LANG"] = "C"
        for (key, value) in environment { env[key] = value }
        let childEnvironment = env
        let control = ChildControl()
        return try await withTaskCancellationHandler {
            if Task.isCancelled { throw BridgeError.cancelled }
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let argv = ([executable] + arguments).map { strdup($0) } + [nil]
                    let envp = childEnvironment.sorted { $0.key < $1.key }.map { strdup("\($0.key)=\($0.value)") } + [nil]
                    defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
                    var child = GIBChild()
                    let code = argv.withUnsafeBufferPointer { av in
                        envp.withUnsafeBufferPointer { ep in
                            gib_spawn(executable, av.baseAddress, ep.baseAddress, cwd, &child)
                        }
                    }
                    guard code == 0 else {
                        _ = control.finish()
                        continuation.resume(throwing: BridgeError.invalid("无法启动 \(executable)：\(String(cString: strerror(code)))"))
                        return
                    }
                    control.install(child.pid)
                    let timeoutWork = DispatchWorkItem { control.stop(timeout: true) }
                    DispatchQueue.global().asyncAfter(deadline: .now() + max(0.05, timeout), execute: timeoutWork)
                    let group = DispatchGroup()
                    let stdout = OutputBox(), stderr = OutputBox()
                    let inputFD = child.input
                    group.enter()
                    DispatchQueue.global().async {
                        defer { close(inputFD); group.leave() }
                        input.withUnsafeBytes { raw in
                            guard let base = raw.baseAddress else { return }
                            var offset = 0
                            while offset < raw.count {
                                let written = gib_write(inputFD, base.advanced(by: offset), raw.count - offset)
                                if written <= 0 { break }; offset += written
                            }
                        }
                    }
                    for (stream, fd, box) in [("stdout", child.output, stdout), ("stderr", child.error, stderr)] {
                        group.enter()
                        DispatchQueue.global().async {
                            defer { close(fd); group.leave() }
                            var buffer = [UInt8](repeating: 0, count: 32 * 1024)
                            while true {
                                let count = read(fd, &buffer, buffer.count)
                                if count < 0 && errno == EINTR { continue }
                                guard count > 0 else { break }
                                let data = Data(buffer.prefix(count))
                                box.append(data, limit: outputLimit); onOutput?(stream, data)
                            }
                        }
                    }
                    var status: Int32 = 0
                    let waitError = gib_wait(child.pid, &status)
                    // A cancelled descendant may outlive its parent briefly. Keep the process
                    // group cancellable until both streams have reached EOF.
                    group.wait()
                    timeoutWork.cancel()
                    let (cancelled, expired) = control.finish()
                    if waitError != 0 { continuation.resume(throwing: BridgeError.invalid("waitpid 失败：\(waitError)")); return }
                    continuation.resume(returning: ProcessResult(stdout: stdout.data(), stderr: stderr.data(), exitCode: Int32(gib_exit_code(status)), wasCancelled: cancelled, timedOut: expired, outputTruncated: stdout.wasTruncated() || stderr.wasTruncated()))
                }
            }
        } onCancel: { control.stop() }
    }
}

public struct GitClient: Sendable {
    public var runner: GitRunner
    public var path: String
    public var managed: Bool
    public var environment: [String: String]
    public var extraConfig: [String]
    public init(path: String, runner: GitRunner = GitRunner(), managed: Bool = false, environment: [String: String] = [:], extraConfig: [String] = []) {
        self.path = path; self.runner = runner; self.managed = managed; self.environment = environment; self.extraConfig = extraConfig
    }
    public func run(_ arguments: [String], input: Data = Data(), timeout: TimeInterval = 120, onOutput: (@Sendable (String, Data) -> Void)? = nil) async throws -> ProcessResult {
        var env = environment
        var args = ["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-c", "gc.auto=0", "-c", "maintenance.auto=false", "-c", "diff.external=", "-c", "submodule.recurse=false"]
        if managed {
            env["GIT_CONFIG_NOSYSTEM"] = "1"; env["GIT_CONFIG_GLOBAL"] = "/dev/null"
            args += ["-c", "protocol.file.allow=always", "-c", "fetch.writeCommitGraph=false", "-c", "transfer.fsckObjects=true", "-c", "credential.helper="]
        }
        for config in extraConfig { args += ["-c", config] }
        args += arguments
        let result = try await runner.run(args, cwd: path, input: input, environment: env, timeout: timeout, onOutput: onOutput)
        if result.outputTruncated && !result.wasCancelled && !result.timedOut {
            throw BridgeError.unsupported("Git 输出超过单次缓冲上限；停止处理以避免使用不完整的仓库数据")
        }
        return result
    }
    public func checked(_ arguments: [String], input: Data = Data(), timeout: TimeInterval = 120, onOutput: (@Sendable (String, Data) -> Void)? = nil) async throws -> ProcessResult {
        try await run(arguments, input: input, timeout: timeout, onOutput: onOutput).checked()
    }
    public func text(_ arguments: [String], input: Data = Data()) async throws -> String { try await checked(arguments, input: input).text }
    public func oid(_ ref: String) async throws -> String? {
        let result = try await run(["rev-parse", "--verify", "--end-of-options", ref + "^{commit}"])
        if result.exitCode != 0 { return nil }
        let oid = result.text; try ObjectID.validate(oid); return oid
    }
    public func isAncestor(_ ancestor: String, _ descendant: String) async throws -> Bool {
        try ObjectID.validate(ancestor); try ObjectID.validate(descendant)
        let result = try await run(["merge-base", "--is-ancestor", ancestor, descendant])
        if result.exitCode == 1 { return false }
        _ = try result.checked(); return true
    }
}

public enum ObjectID {
    public static func validate(_ oid: String) throws {
        guard [40, 64].contains(oid.utf8.count), oid.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw BridgeError.invalid("无效 Git OID")
        }
    }
}

public final class ProgressDecoder: @unchecked Sendable {
    private let lock = NSLock()
    private var buffers: [String: Data] = [:]
    private let taskID: UUID?
    private let sink: ProgressSink?
    public init(taskID: UUID? = nil, sink: ProgressSink?) { self.taskID = taskID; self.sink = sink }
    public func consume(stream: String, data: Data) {
        lock.lock()
        var buffer = buffers[stream] ?? Data(); buffer.append(data)
        var events: [ProgressEvent] = []
        while let boundary = buffer.firstIndex(where: { $0 == 10 || $0 == 13 }) {
            let line = String(decoding: buffer[..<boundary], as: UTF8.self)
            buffer.removeSubrange(...boundary)
            if !line.isEmpty { events.append(event(line, stream: stream)) }
        }
        if buffer.count > 64 * 1024 { events.append(event(String(decoding: buffer, as: UTF8.self), stream: stream)); buffer.removeAll() }
        buffers[stream] = buffer; lock.unlock()
        for event in events { sink?(event) }
    }
    public func finish() {
        lock.lock(); let remaining = buffers; buffers.removeAll(); lock.unlock()
        for (stream, data) in remaining where !data.isEmpty { sink?(event(String(decoding: data, as: UTF8.self), stream: stream)) }
    }
    private func event(_ line: String, stream: String) -> ProgressEvent {
        var fraction: Double?
        if let regex = try? NSRegularExpression(pattern: #"(\d{1,3})%"#),
           let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
           let range = Range(match.range(at: 1), in: line), let value = Double(line[range]) { fraction = min(1, value / 100) }
        let stage = line.split(separator: ":", maxSplits: 1).first.map(String.init) ?? "Git"
        return ProgressEvent(taskID: taskID, stage: stage, message: line, fraction: fraction, stream: stream)
    }
}
