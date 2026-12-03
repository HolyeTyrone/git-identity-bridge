import Foundation
import AppKit

@main
struct AskpassHelper {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let alert = NSAlert()
        let prompt = CommandLine.arguments.dropFirst().joined(separator: " ")
        let redacted = prompt.replacingOccurrences(of: #"(?i)(https?://)[^\s/@]+(?::[^\s/@]*)?@"#, with: "$1[redacted]@", options: .regularExpression)
        let isUsername = ProcessInfo.processInfo.environment["GIB_HTTP_ASKPASS"] == "1" && prompt.hasPrefix("Username for '")
        alert.messageText = isUsername ? "输入仓库用户名" : "输入密码或密钥口令"
        alert.informativeText = redacted
        let input: NSTextField = isUsername
            ? NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
            : NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
        input.placeholderString = isUsername ? "用户名" : "密码 / 访问令牌 / 密钥口令"
        alert.accessoryView = input
        alert.addButton(withTitle: "确认"); alert.addButton(withTitle: "取消")
        app.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = input
        guard alert.runModal() == .alertFirstButtonReturn else { exit(1) }
        let value = input.stringValue
        guard !value.contains("\n"), !value.contains("\r"), !value.contains("\0") else { exit(1) }
        FileHandle.standardOutput.write(Data((value + "\n").utf8))
        input.stringValue = ""
    }
}
