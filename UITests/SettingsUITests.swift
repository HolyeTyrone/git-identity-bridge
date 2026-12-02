import XCTest
import GitBridgeCore

final class SettingsUITests: BridgeUITestCase {
    func testSettingsBackupAndRestoreToNewDirectory() async throws {
        let workspace = try await makeWorkspace(["应用 甲"])
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        try await seedProject(workspace, name: "项目甲", repositories: ["应用 甲"])
        let backup = workspace.root.appendingPathComponent("备份").path

        let app = launch(workspace)
        defer { app.terminate() }
        app.typeKey(",", modifierFlags: .command)
        let tab = app.buttons["备份与恢复"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 10))
        tab.click()
        let path = element("settings-backup-path", in: app)
        XCTAssertTrue(path.waitForExistence(timeout: 10))
        replaceText(path, with: backup)
        button("settings-backup-create", in: app).click()
        XCTAssertTrue(waitForText("备份完成", in: app, timeout: 60))
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup + "/manifest.json"))

        replaceText(element("settings-restore-path", in: app), with: backup)
        button("settings-backup-restore", in: app).click()
        XCTAssertTrue(waitForText("已恢复到", in: app, timeout: 60))
        screenshot(app, "备份与恢复")
        XCTAssertTrue(element("sidebar-project-项目甲", in: app).waitForExistence(timeout: 30), "恢复后的数据应包含原项目")
        let restored = try FileManager.default.contentsOfDirectory(atPath: workspace.root.path).filter { $0.hasPrefix("GitIdentityBridge-Restored-") }
        XCTAssertEqual(restored.count, 1, "应恢复到 state 的同级新目录")
    }
}
