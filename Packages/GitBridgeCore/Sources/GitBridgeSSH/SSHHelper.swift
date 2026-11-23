import Foundation
import Darwin

@main
struct SSHHelper {
    static func main() {
        let environment = ProcessInfo.processInfo.environment
        var arguments = ["/usr/bin/ssh", "-o", "StrictHostKeyChecking=yes"]
        if let config = environment["GIB_SSH_CONFIG"], !config.isEmpty {
            guard config.hasPrefix("/"), !config.contains("\0"), FileManager.default.fileExists(atPath: config) else { fail("SSH profile 不存在") }
            arguments += ["-F", config]
        }
        if let known = environment["GIB_KNOWN_HOSTS"], !known.contains("\n"), !known.contains("\0") {
            arguments += ["-o", "UserKnownHostsFile=\(known)"]
        }
        if environment["GIB_SSH_DIAGNOSTIC"] == "1" { arguments.append("-v") }
        arguments += CommandLine.arguments.dropFirst()
        let argv = arguments.map { strdup($0) } + [nil]
        argv.withUnsafeBufferPointer { _ = execv("/usr/bin/ssh", $0.baseAddress) }
        fail("OpenSSH 无法启动")
    }
    static func fail(_ text: String) -> Never {
        FileHandle.standardError.write(Data((text + "\n").utf8)); exit(127)
    }
}
