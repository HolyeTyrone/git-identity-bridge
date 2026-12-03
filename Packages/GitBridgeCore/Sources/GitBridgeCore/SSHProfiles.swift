import Foundation

public struct SSHAddress: Codable, Hashable, Sendable {
    public var host: String
    public var user: String?
    public var port: Int
    public var explicitPort: Bool
    public var path: String
}

public enum TargetTransport: Sendable {
    case local(String)
    case ssh(SSHAddress)
    case https(String)

    public var isPlainHTTP: Bool {
        if case .https(let raw) = self { return raw.lowercased().hasPrefix("http://") }
        return false
    }
}

public enum TargetURL {
    public static func parse(_ value: String) throws -> TargetTransport {
        guard !value.isEmpty, !value.hasPrefix("-"), !value.contains(where: { $0 == "\0" || $0 == "\n" || $0 == "\r" }), Redactor.clean(value) == value else { throw BridgeError.invalid("目标 URL 不能为空、含控制字符或内嵌凭证") }
        guard value.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*::"#, options: .regularExpression) == nil else { throw BridgeError.invalid("禁止 ext / remote helper 协议") }
        if value.hasPrefix("/") { return .local(FileSystem.canonicalURL(URL(fileURLWithPath: value)).path) }
        if value.hasPrefix("file://") {
            guard let url = URL(string: value), url.host == nil || url.host == "" || url.host == "localhost", url.query == nil, url.fragment == nil else { throw BridgeError.invalid("file URL 必须指向本机") }
            return .local(FileSystem.canonicalURL(url).path)
        }
        if let components = URLComponents(string: value), let scheme = components.scheme?.lowercased(), ["ssh", "https", "http"].contains(scheme) {
            guard let host = components.host, !host.isEmpty, !host.hasPrefix("-"), components.password == nil, components.query == nil, components.fragment == nil,
                  !host.contains(where: \.isWhitespace), !components.path.isEmpty, !components.path.contains(where: { "\0\n\r".contains($0) }) else { throw BridgeError.invalid("目标 URL 的 host / path 无效，禁止 query、fragment 或 password") }
            if scheme != "ssh" {
                guard components.user == nil else { throw BridgeError.invalid("HTTPS 凭证请交给 credential helper / askpass，不能写进 URL") }
                return .https(value)
            }
            let port = components.port ?? 22
            guard (1...65535).contains(port), components.user?.contains(where: { $0.isWhitespace || "\0\r\n".contains($0) }) != true else { throw BridgeError.invalid("SSH user / port 无效") }
            return .ssh(SSHAddress(host: host, user: components.user, port: port, explicitPort: components.port != nil, path: components.path))
        }
        let expression = try NSRegularExpression(pattern: #"^(?:([^@\s]+)@)?(\[[^\]]+\]|[^:/\s]+):(.+)$"#)
        if let match = expression.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
           let hostRange = Range(match.range(at: 2), in: value), let pathRange = Range(match.range(at: 3), in: value) {
            let host = String(value[hostRange]).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            let user = Range(match.range(at: 1), in: value).map { String(value[$0]) }
            guard !host.hasPrefix("-"), !value[pathRange].hasPrefix("-") else { throw BridgeError.invalid("SSH host / path 不能是 option") }
            return .ssh(SSHAddress(host: host, user: user, port: 22, explicitPort: false, path: String(value[pathRange])))
        }
        throw BridgeError.invalid("请输入绝对本机路径、file://、SSH 或 HTTPS Git URL；不接受 ext/helper 协议")
    }
    public static func normalized(_ value: String) throws -> String {
        switch try parse(value) {
        case .local(let path): return "file:" + path
        case .https(let raw):
            var parts = URLComponents(string: raw)!; parts.host = parts.host?.lowercased(); parts.scheme = parts.scheme?.lowercased()
            return parts.string!.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        case .ssh(let address): return "ssh:\(address.user ?? "")@\(address.host.lowercased()):\(address.port):\(address.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")))"
        }
    }
}

public struct SSHCandidate: Codable, Identifiable, Sendable {
    public var id: String { fingerprint + (keyPath ?? "agent") }
    public var fingerprint: String
    public var description: String
    public var publicPath: String?
    public var keyPath: String?
    public var source: String
    public var permissions: String?

    /// Short human-readable key name: file stem if on disk, else comment, else short fingerprint.
    public var displayName: String {
        if let path = publicPath ?? keyPath {
            let url = URL(fileURLWithPath: path)
            let name = url.pathExtension == "pub" ? url.deletingPathExtension().lastPathComponent : url.lastPathComponent
            if !name.isEmpty { return name }
        }
        return comment ?? shortFingerprint
    }

    /// Key comment extracted from `ssh-keygen -lf` output (`<bits> SHA256:<hash> <comment> (<ALGO>)`).
    public var comment: String? {
        let trimmed = description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let fpRange = trimmed.range(of: fingerprint) else { return nil }
        var rest = String(trimmed[fpRange.upperBound...]).trimmingCharacters(in: .whitespaces)
        if let open = rest.lastIndex(of: "("), rest.hasSuffix(")") {
            rest = String(rest[..<open]).trimmingCharacters(in: .whitespaces)
        }
        guard !rest.isEmpty, rest != "no comment", !rest.hasPrefix("/") else { return nil }
        return rest
    }

    /// Algorithm badge extracted from `ssh-keygen -lf`, e.g. `ED25519` or `RSA 4096`.
    public var algorithm: String? {
        let trimmed = description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let open = trimmed.lastIndex(of: "("), trimmed.hasSuffix(")") else { return nil }
        let algo = String(trimmed[trimmed.index(after: open)..<trimmed.index(before: trimmed.endIndex)]).trimmingCharacters(in: .whitespaces)
        guard !algo.isEmpty else { return nil }
        let bits = trimmed.split(whereSeparator: \.isWhitespace).first.map(String.init)
        if algo.uppercased() == "RSA", let bits, Int(bits) != nil { return "RSA \(bits)" }
        return algo.uppercased()
    }

    public var shortFingerprint: String {
        let value = fingerprint
        guard value.count > 18 else { return value }
        return "\(value.prefix(12))…\(value.suffix(4))"
    }

    public func matches(email: String) -> Bool {
        let target = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !target.isEmpty, let comment else { return false }
        return comment.lowercased().contains(target)
    }
}

public struct PreparedAuthentication: Codable, Hashable, Sendable {
    public var environment: [String: String]
    public var config: [String]
    public var fingerprint: String
    public var display: [String]
}

public struct SSHDiagnostic: Codable, Sendable, Identifiable {
    public var id: UUID
    public var targetID: UUID
    public var configured: [String]
    public var boundFingerprint: String?
    public var acceptedFingerprints: [String]
    public var readAccess: Bool
    public var detail: String
    public var checked: Date
}

public struct HostTrustPlan: Codable, Sendable, Identifiable {
    public var id: UUID
    public var host: String
    public var port: Int
    public var publicKeys: String
    public var fingerprints: [String]
}

public struct SSHProfileService: Sendable {
    public var root: URL
    public var sshHelper: String?
    public var askpassHelper: String?
    public var systemConfiguration: String?
    public var gitExecutable: String
    public init(root: URL, sshHelper: String? = nil, askpassHelper: String? = nil, systemConfiguration: String? = nil, gitExecutable: String = "/usr/bin/git") {
        self.root = root; self.sshHelper = sshHelper; self.askpassHelper = askpassHelper; self.systemConfiguration = systemConfiguration; self.gitExecutable = gitExecutable
    }
    private func quote(_ value: String) throws -> String {
        guard !value.contains(where: { "\0\n\r".contains($0) }) else { throw BridgeError.invalid("SSH 字段含控制字符") }
        return "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
    private func quotePath(_ value: String) throws -> String { try quote(value.replacingOccurrences(of: "%", with: "%%")) }
    public func candidates() async throws -> [SSHCandidate] {
        let sshDirectory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        let files = (try? FileManager.default.contentsOfDirectory(at: sshDirectory, includingPropertiesForKeys: nil)) ?? []
        var result: [SSHCandidate] = []
        var byFingerprint: [String: Int] = [:]
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where file.pathExtension == "pub" {
            let check = try await GitRunner(executable: "/usr/bin/ssh-keygen").run(["-lf", file.path, "-E", "sha256"])
            guard check.exitCode == 0, let fingerprint = fingerprint(in: check.text) else { continue }
            let privatePath = file.deletingPathExtension().path
            let exists = FileManager.default.fileExists(atPath: privatePath)
            let attributes = try? FileManager.default.attributesOfItem(atPath: exists ? privatePath : file.path)
            let permissions = (attributes?[.posixPermissions] as? NSNumber).map { String(format: "%03o", $0.intValue) }
            let candidate = SSHCandidate(fingerprint: fingerprint, description: Redactor.clean(check.text), publicPath: file.path, keyPath: exists ? privatePath : file.path, source: "~/.ssh 文件", permissions: permissions)
            if byFingerprint[fingerprint] == nil {
                byFingerprint[fingerprint] = result.count
                result.append(candidate)
            }
        }
        let agent = try await GitRunner(executable: "/usr/bin/ssh-add").run(["-l", "-E", "sha256"])
        if agent.exitCode == 0 {
            for line in agent.text.split(separator: "\n") {
                let text = Redactor.clean(String(line))
                guard let fingerprint = fingerprint(in: text) else { continue }
                if let index = byFingerprint[fingerprint] {
                    result[index].source = "~/.ssh · ssh-agent"
                    if result[index].comment == nil {
                        let candidate = SSHCandidate(fingerprint: fingerprint, description: text, publicPath: nil, keyPath: nil, source: "ssh-agent", permissions: nil)
                        if candidate.comment != nil { result[index].description = text }
                    }
                } else {
                    byFingerprint[fingerprint] = result.count
                    result.append(SSHCandidate(fingerprint: fingerprint, description: text, publicPath: nil, keyPath: nil, source: "ssh-agent", permissions: nil))
                }
            }
        }
        return result
    }
    public func publicCandidate(path: String) async throws -> SSHCandidate {
        let selected = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        let publicFile = selected.pathExtension == "pub" ? selected : URL(fileURLWithPath: selected.path + ".pub")
        guard FileManager.default.fileExists(atPath: publicFile.path) else { throw BridgeError.invalid("请选公钥 .pub，或有匹配 .pub 的 key 路径；程序不读取私钥正文") }
        let check = try await GitRunner(executable: "/usr/bin/ssh-keygen").run(["-lf", publicFile.path, "-E", "sha256"]).checked()
        guard let fingerprint = fingerprint(in: check.text) else { throw BridgeError.invalid("无法读取公钥指纹") }
        let privatePath = publicFile.deletingPathExtension().path
        return SSHCandidate(fingerprint: fingerprint, description: check.text, publicPath: publicFile.path, keyPath: FileManager.default.fileExists(atPath: privatePath) ? privatePath : publicFile.path, source: "用户选定公钥（未认证）", permissions: nil)
    }
    public func materializeAgentPublicKey(fingerprint selected: String) async throws -> SSHCandidate {
        let output = try await GitRunner(executable: "/usr/bin/ssh-add").run(["-L"]).checked().text
        let directory = root.appendingPathComponent("ssh-profiles/agent")
        try FileSystem.directory(directory)
        for line in output.split(separator: "\n") {
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2 else { continue }
            // Public key comment is intentionally omitted; no private key material
            // is read from the agent or written into the profile directory.
            let data = Data((parts[0] + " " + parts[1] + "\n").utf8)
            let temporary = directory.appendingPathComponent("candidate-\(UUID().uuidString).pub")
            try FileSystem.write(data, to: temporary)
            let check = try await GitRunner(executable: "/usr/bin/ssh-keygen").run(["-lf", temporary.path, "-E", "sha256"])
            try? FileManager.default.removeItem(at: temporary)
            if check.exitCode == 0, fingerprint(in: check.text) == selected {
                let file = directory.appendingPathComponent(Codec.digest(Data(selected.utf8)) + ".pub")
                try FileSystem.write(data, to: file)
                return SSHCandidate(fingerprint: selected, description: Redactor.clean(check.text), publicPath: file.path, keyPath: file.path, source: "agent 公钥引用（未认证）", permissions: "600")
            }
        }
        throw BridgeError.stale("agent 中已找不到所选公钥，请重新读取候选")
    }
    public func effective(_ address: SSHAddress) async throws -> (raw: Data, fields: [String: [String]]) {
        var args = ["-G"]
        if address.explicitPort { args += ["-p", String(address.port)] }
        if let systemConfiguration { args += ["-F", systemConfiguration] }
        if let user = address.user { args += ["-l", user] }
        args += ["--", address.host]
        let output = try await GitRunner(executable: "/usr/bin/ssh").run(args).checked().stdout
        var fields: [String: [String]] = [:]
        for line in String(decoding: output, as: UTF8.self).split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            if parts.count == 2 { fields[String(parts[0]), default: []].append(String(parts[1])) }
        }
        return (output, fields)
    }
    public func prepare(target: PublishTarget, source: RepositoryRecord, runner: GitRunner) async throws -> PreparedAuthentication {
        var environment: [String: String] = [:], config: [String] = [], display: [String] = []
        if let askpassHelper, FileManager.default.isExecutableFile(atPath: askpassHelper) {
            environment["GIT_ASKPASS"] = askpassHelper; environment["SSH_ASKPASS"] = askpassHelper
            environment["SSH_ASKPASS_REQUIRE"] = "force"; environment["DISPLAY"] = "GitIdentityBridge"
        }
        switch try TargetURL.parse(target.url) {
        case .local(let path):
            return PreparedAuthentication(environment: environment, config: [], fingerprint: Codec.digest(Data(path.utf8)), display: ["本地 bare remote；无需认证"])
        case .https(let raw):
            if environment["GIT_ASKPASS"] != nil { environment["GIB_HTTP_ASKPASS"] = "1" }
            let sourceGit = GitClient(path: source.path, runner: runner)
            let configured = try await sourceGit.run(["config", "--null", "--get-all", "credential.helper"]).stdout
            var helpers: [String] = []
            for item in configured.split(separator: 0, omittingEmptySubsequences: false).dropLast() {
                let helper = String(decoding: item, as: UTF8.self)
                if helper.isEmpty { helpers.removeAll() } else { helpers.append(helper) }
            }
            for helper in helpers {
                guard helper == "osxkeychain" else {
                    throw BridgeError.unsupported("HTTPS V1 只使用标准 osxkeychain helper；自定义 command、路径或参数不会执行，请通过系统配置显式选择 osxkeychain")
                }
            }
            config.append("credential.helper=osxkeychain")
            if let username = target.ssh.cleanHTTPSUsername {
                guard !username.hasPrefix("-"), !username.contains(where: { $0.isWhitespace || "\0\n\r".contains($0) }) else {
                    throw BridgeError.invalid("HTTPS 用户名无效")
                }
                let scopeURL = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                config.append("credential.useHttpPath=true")
                config.append("credential.\(scopeURL).username=\(username)")
                display = ["HTTPS · 账号 \(username) · macOS 钥匙串"]
            } else {
                display = ["HTTPS · macOS 钥匙串"]
            }
        case .ssh(let address):
            guard let sshHelper, FileManager.default.isExecutableFile(atPath: sshHelper) else { throw BridgeError.unsupported("随 app 构建的 GitBridgeSSH helper 不可用，请重新构建应用") }
            let override = try await GitClient(path: source.path, runner: runner).run(["config", "--get", "core.sshCommand"]).text
            if (!override.isEmpty || ProcessInfo.processInfo.environment["GIT_SSH_COMMAND"] != nil || ProcessInfo.processInfo.environment["GIT_SSH"] != nil), !target.ssh.useSystemSSH {
                throw BridgeError.unsupported("源有 core.sshCommand / GIT_SSH 覆盖项；在目标 profile 中明确选择系统 OpenSSH 后执行")
            }
            let effective = try await effective(address)
            display = ["ssh -G 使用现有 Include / Match（Match exec 可执行本机配置命令）"]
            for key in ["hostname", "user", "port", "identityfile", "identityagent", "proxyjump", "proxycommand", "certificatefile"] {
                if let values = effective.fields[key] { display.append(Redactor.clean(key + " " + values.joined(separator: ", "))) }
            }
            environment["GIT_SSH"] = sshHelper; environment["GIT_SSH_VARIANT"] = "ssh"
            if let systemConfiguration { environment["GIB_SSH_CONFIG"] = systemConfiguration }
            environment["GIB_SSH_DIAGNOSTIC"] = "1"
            let known = root.appendingPathComponent("known_hosts")
            if !FileManager.default.fileExists(atPath: known.path) { try FileSystem.write(Data(), to: known) }
            let systemKnown = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/known_hosts")
            let knownBytes = (try? Data(contentsOf: known)) ?? Data()
            let configuredKnown = try effective.fields["userknownhostsfile"]?.first ?? quotePath(systemKnown.path)
            display.append("userknownhostsfile " + Redactor.clean(configuredKnown))
            if target.ssh.mode == .fixed || !knownBytes.isEmpty { environment["GIB_KNOWN_HOSTS"] = configuredKnown + " " + (try quotePath(known.path)) }
            if target.ssh.mode == .fixed {
                for key in ["proxyjump", "proxycommand", "certificatefile", "securitykeyprovider"] {
                    let values = effective.fields[key] ?? []
                    let defaults: Set<String> = key == "securitykeyprovider" && ProcessInfo.processInfo.environment["SSH_SK_PROVIDER"] == nil ? ["none", "internal", "$SSH_SK_PROVIDER"] : ["none", "internal"]
                    if values.contains(where: { !defaults.contains($0) }) { throw BridgeError.unsupported("固定 profile 无法等价转换 \(key)，请使用自动 profile 或补全后再启用") }
                }
                guard let keyPath = target.ssh.keyPath, keyPath.hasPrefix("/"), FileManager.default.fileExists(atPath: keyPath) else { throw BridgeError.invalid("固定 SSH profile 需要已存在的 key / agent 公钥路径") }
                let candidate = try await publicCandidate(path: keyPath)
                guard target.ssh.publicFingerprint == nil || target.ssh.publicFingerprint == candidate.fingerprint else { throw BridgeError.stale("绑定 key 的公钥指纹已改变") }
                var lines = ["Host *", "  HostName \(try quote(effective.fields["hostname"]?.first ?? address.host))", "  User \(try quote(effective.fields["user"]?.first ?? address.user ?? "git"))", "  Port \(effective.fields["port"]?.first ?? String(address.port))", "  IdentityFile \(try quotePath(keyPath))", "  IdentitiesOnly yes", "  UseKeychain yes", "  AddKeysToAgent no", "  StrictHostKeyChecking yes"]
                for key in ["identityagent", "addressfamily", "serveraliveinterval", "serveralivecountmax", "connecttimeout", "tcpkeepalive", "compression", "ciphers", "kexalgorithms", "hostkeyalgorithms", "pubkeyacceptedalgorithms", "hostkeyalias", "bindaddress", "bindinterface", "connectionattempts", "checkhostip", "verifyhostkeydns"] {
                    if let value = effective.fields[key]?.first, value != "none" { lines.append("  \(key) \(try quote(value))") }
                }
                let profile = root.appendingPathComponent("ssh-profiles/\(target.id.uuidString)/\(target.epochID.uuidString).config")
                let data = Data((lines.joined(separator: "\n") + "\n").utf8)
                if (try? Data(contentsOf: profile)) != data { try FileSystem.write(data, to: profile) }
                environment["GIB_SSH_CONFIG"] = profile.path
                display.append("固定 profile 只列一个 IdentityFile：\(candidate.fingerprint)")
            }
            let profileBytes = environment["GIB_SSH_CONFIG"].flatMap { try? Data(contentsOf: URL(fileURLWithPath: $0)) } ?? effective.raw
            return PreparedAuthentication(environment: environment, config: config, fingerprint: Codec.digest(profileBytes + knownBytes + Data((target.ssh.summary + override).utf8)), display: display)
        }
        return PreparedAuthentication(environment: environment, config: config, fingerprint: try Codec.fingerprint(config), display: display)
    }
    public func scanHost(target: PublishTarget) async throws -> HostTrustPlan {
        guard case .ssh(let address) = try TargetURL.parse(target.url) else { throw BridgeError.invalid("仅 SSH 目标有主机指纹") }
        let effective = try await effective(address)
        guard effective.fields["proxyjump"]?.contains(where: { $0 != "none" }) != true, effective.fields["proxycommand"]?.contains(where: { $0 != "none" }) != true else { throw BridgeError.unsupported("经 ProxyJump / ProxyCommand 的主机信任请在系统 OpenSSH 中完成") }
        let host = effective.fields["hostname"]?.first ?? address.host
        let port = Int(effective.fields["port"]?.first ?? "") ?? address.port
        let keys = try await GitRunner(executable: "/usr/bin/ssh-keyscan").run(["-T", "5", "-p", String(port), host], timeout: 20).checked().text
        guard !keys.isEmpty else { throw BridgeError.invalid("服务器没有返回主机公钥") }
        let temporary = root.appendingPathComponent("ssh-profiles/host-scan-\(UUID().uuidString).pub")
        try FileSystem.write(Data((keys + "\n").utf8), to: temporary)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let fingerprints = try await GitRunner(executable: "/usr/bin/ssh-keygen").run(["-lf", temporary.path, "-E", "sha256"]).checked().text.split(separator: "\n").map(String.init)
        return HostTrustPlan(id: UUID(), host: host, port: port, publicKeys: keys, fingerprints: fingerprints)
    }
    public func trustHost(_ plan: HostTrustPlan) throws {
        let file = root.appendingPathComponent("known_hosts")
        let existing = (try? Data(contentsOf: file)) ?? Data()
        try FileSystem.write(existing + Data((plan.publicKeys + "\n").utf8), to: file)
    }

    // MARK: HTTPS / HTTP macOS Keychain helpers (passwords never enter SQLite, logs or exports)

    private func credentialPayload(url: String, username: String, password: String? = nil) throws -> Data {
        guard case .https(let raw) = try TargetURL.parse(url),
              let components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty else {
            throw BridgeError.invalid("仅 HTTP / HTTPS 地址支持钥匙串凭证")
        }
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty, !user.hasPrefix("-"), !user.contains(where: { $0.isWhitespace || "\0\n\r".contains($0) }) else {
            throw BridgeError.invalid("用户名不能为空或包含空格与控制字符")
        }
        let hostPort = components.port.map { "\(host):\($0)" } ?? host
        let path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var lines = ["protocol=\(scheme)", "host=\(hostPort)"]
        if !path.isEmpty { lines.append("path=\(path)") }
        lines.append("username=\(user)")
        if let password {
            guard !password.isEmpty, !password.contains(where: { "\0\n\r".contains($0) }) else {
                throw BridgeError.invalid("密码或 Token 不能为空或包含换行")
            }
            lines.append("password=\(password)")
        }
        return Data((lines.joined(separator: "\n") + "\n\n").utf8)
    }

    public func hasHTTPSCredential(url: String, username: String) async throws -> Bool {
        let payload = try credentialPayload(url: url, username: username)
        let result = try await GitRunner(executable: gitExecutable).run(["credential-osxkeychain", "get"], input: payload, timeout: 15)
        guard result.exitCode == 0 else { return false }
        let output = String(decoding: result.stdout, as: UTF8.self)
        return output.split(separator: "\n").contains { line in
            line.hasPrefix("password=") && line.count > "password=".count
        }
    }

    public func storeHTTPSCredential(url: String, username: String, secret: String) async throws {
        let payload = try credentialPayload(url: url, username: username, password: secret)
        _ = try await GitRunner(executable: gitExecutable).run(["credential-osxkeychain", "store"], input: payload, timeout: 15).checked()
    }

    public func eraseHTTPSCredential(url: String, username: String) async throws {
        let payload = try credentialPayload(url: url, username: username)
        _ = try await GitRunner(executable: gitExecutable).run(["credential-osxkeychain", "erase"], input: payload, timeout: 15).checked()
    }
    public func acceptedFingerprints(_ text: String) -> [String] {
        Array(Set(text.split(separator: "\n").filter { $0.hasPrefix("debug1: Server accepts key:") }.compactMap { fingerprint(in: String($0)) })).sorted()
    }
    private func fingerprint(in text: String) -> String? {
        text.split(whereSeparator: \.isWhitespace).first { $0.hasPrefix("SHA256:") }.map(String.init)
    }
}
