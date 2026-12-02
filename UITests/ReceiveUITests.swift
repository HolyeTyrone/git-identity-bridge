import XCTest
import GitBridgeCore

final class ReceiveUITests: BridgeUITestCase {
    private func openReceive(_ app: XCUIApplication) {
        let receive = button("receive-button", in: app)
        XCTAssertTrue(waitEnabled(receive, timeout: 90))
        receive.click()
    }

    func testReceiveFastForwardNewBranchAndMergeRestoresAuthor() async throws {
        let workspace = try await makeWorkspace(["应用 甲", "工具"])
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let project = try await seedProject(workspace, name: "项目甲", repositories: ["应用 甲", "工具"])
        let peer = try await seedPeer(workspace)
        try await seedHandoff(workspace, project: project, peer: peer)
        _ = try await collaboratorCommit(workspace, "应用 甲", file: "b.txt", content: "b\n")
        _ = try await collaboratorCommit(workspace, "应用 甲", branch: "feature", file: "f.txt", content: "f\n")
        _ = try await collaboratorCommit(workspace, "工具", file: "b.txt", content: "b\n")
        try await localCommit(workspace, "工具", file: "a.txt", content: "a\n")

        let app = launch(workspace)
        defer { app.terminate() }
        openReceive(app)
        for text in ["快进", "新分支", "合并 · 无冲突"] {
            XCTAssertTrue(waitForText(text, in: app, timeout: 90), text)
        }
        let confirm = button("receive-confirm", in: app)
        XCTAssertTrue(waitEnabled(confirm))
        XCTAssertTrue(confirm.label.contains("2 个仓库"), confirm.label)
        screenshot(app, "取回确认页")
        confirm.click()
        XCTAssertTrue(button("receive-done", in: app).waitForExistence(timeout: 120))
        app.terminate()

        let source = git(workspace.source("应用 甲"))
        let mainAuthor = try await source.text(["log", "-1", "--format=%an <%ae>", "refs/heads/main"])
        XCTAssertEqual(mainAuthor, localAuthor.display)
        let feature = try await source.oid("refs/heads/feature")
        XCTAssertNotNil(feature, "B 上的新分支应在本机创建")

        let tools = git(workspace.source("工具"))
        let parents = try await tools.text(["log", "-1", "--format=%P", "HEAD"])
        XCTAssertEqual(parents.split(separator: " ").count, 2, "工具 的 HEAD 应是合并提交")
        let mergeAuthor = try await tools.text(["log", "-1", "--format=%an <%ae>", "HEAD"])
        XCTAssertEqual(mergeAuthor, localAuthor.display)
        let restored = try await tools.text(["log", "-1", "--format=%an <%ae>", "HEAD^2"])
        XCTAssertEqual(restored, localAuthor.display, "取回的提交应还原为本机身份")
        let status = try await tools.text(["status", "--porcelain"])
        XCTAssertEqual(status, "")
    }

    func testReceiveConflictResolvedInIsolatedCopy() async throws {
        let workspace = try await makeWorkspace(["应用 甲"])
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let project = try await seedProject(workspace, name: "项目甲", repositories: ["应用 甲"])
        let peer = try await seedPeer(workspace)
        try await seedHandoff(workspace, project: project, peer: peer)
        _ = try await collaboratorCommit(workspace, "应用 甲", file: "冲突.txt", content: "B 的版本\n")
        try await localCommit(workspace, "应用 甲", file: "冲突.txt", content: "本机的版本\n")

        let app = launch(workspace)
        defer { app.terminate() }
        openReceive(app)
        let pathText = element("receive-isolated-path-应用 甲", in: app)
        XCTAssertTrue(pathText.waitForExistence(timeout: 90))
        XCTAssertTrue(waitForText("冲突", in: app))
        let confirm = button("receive-confirm", in: app)
        XCTAssertTrue(confirm.waitForExistence(timeout: 10))
        XCTAssertFalse(confirm.isEnabled, "有冲突时不能合入")
        screenshot(app, "冲突卡片")

        let value = (pathText.value as? String) ?? ""
        let path = value.isEmpty ? pathText.label : value
        let isolated = URL(fileURLWithPath: path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: isolated.appendingPathComponent("冲突.txt").path), path)
        try FileSystem.write(Data("解决后\n".utf8), to: isolated.appendingPathComponent("冲突.txt"))
        _ = try await git(isolated).checked(["add", "--", "冲突.txt"])

        button("receive-resolved-应用 甲", in: app).click()
        XCTAssertTrue(waitForText("合并 · 无冲突", in: app, timeout: 60))
        XCTAssertTrue(waitEnabled(confirm))
        confirm.click()
        XCTAssertTrue(button("receive-done", in: app).waitForExistence(timeout: 120))
        app.terminate()

        let content = try String(contentsOf: workspace.source("应用 甲").appendingPathComponent("冲突.txt"), encoding: .utf8)
        XCTAssertEqual(content, "解决后\n")
    }
}
