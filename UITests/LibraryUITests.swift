import XCTest
import GitBridgeCore

final class LibraryUITests: BridgeUITestCase {
    func testSidebarProjectEditMoveAndRemoveGroupKeepsTargets() async throws {
        let workspace = try await makeWorkspace(["应用 甲", "工具", "草稿"])
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let project = try await seedProject(workspace, name: "项目甲", repositories: ["应用 甲", "工具"])
        let peer = try await seedPeer(workspace)
        try await seedHandoff(workspace, project: project, peer: peer)
        let before = try await withEngine(workspace) { try await $0.store.targets() }.map { "\($0.id) \($0.epochID)" }.sorted()

        let app = launch(workspace)
        defer { app.terminate() }
        let projectRow = element("sidebar-project-项目甲", in: app)
        XCTAssertTrue(projectRow.waitForExistence(timeout: 20))
        XCTAssertTrue(element("sidebar-repository-草稿", in: app).exists)

        projectRow.rightClick()
        app.menuItems["编辑项目…"].click()
        let include = element("project-include-草稿", in: app)
        XCTAssertTrue(include.waitForExistence(timeout: 10))
        include.click()
        button("project-save", in: app).click()
        XCTAssertTrue(element("repo-row-草稿", in: app).waitForExistence(timeout: 20))
        XCTAssertFalse(element("sidebar-repository-草稿", in: app).exists)

        element("sidebar-project-项目甲", in: app).rightClick()
        app.menuItems["移除项目分组…"].click()
        button("confirm-remove-project", in: app).click()
        XCTAssertTrue(element("sidebar-repository-工具", in: app).waitForExistence(timeout: 20))
        XCTAssertFalse(element("sidebar-project-项目甲", in: app).exists)
        XCTAssertTrue(element("sidebar-repository-应用 甲", in: app).exists)
        XCTAssertTrue(element("sidebar-repository-草稿", in: app).exists)
        screenshot(app, "移除分组后仓库回到未分组")
        app.terminate()

        let after = try await withEngine(workspace) { try await $0.store.targets() }.map { "\($0.id) \($0.epochID)" }.sorted()
        XCTAssertEqual(after, before, "移动仓库不能改动发布目标")
    }

    func testOverviewShowsIncomingOutgoingAndRechecks() async throws {
        let workspace = try await makeWorkspace(["应用 甲", "工具"])
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let project = try await seedProject(workspace, name: "项目甲", repositories: ["应用 甲", "工具"])
        let peer = try await seedPeer(workspace)
        try await seedHandoff(workspace, project: project, peer: peer)
        try await collaboratorCommit(workspace, "应用 甲", file: "b.txt", content: "b\n")
        try await localCommit(workspace, "工具", file: "t.txt", content: "t\n")
        let fingerprints = [try await sourceFingerprint(workspace.source("应用 甲")), try await sourceFingerprint(workspace.source("工具"))]

        let app = launch(workspace)
        defer { app.terminate() }
        XCTAssertTrue(waitForText("↓ 1 个新提交", in: app))
        XCTAssertTrue(waitForText("↑ 1 个待交出", in: app))
        let badge = element("sidebar-badge-incoming-项目甲", in: app)
        XCTAssertTrue(badge.waitForExistence(timeout: 10))
        XCTAssertTrue("\(badge.label)\(badge.value ?? "")".contains("↓ 1"))
        let receive = button("receive-button", in: app)
        XCTAssertTrue(waitEnabled(receive))
        XCTAssertTrue(receive.label.contains("取回 · 1"), receive.label)
        screenshot(app, "项目总览：待取回与待交出")

        try await collaboratorCommit(workspace, "应用 甲", file: "c.txt", content: "c\n")
        app.typeKey("r", modifierFlags: .command)
        XCTAssertTrue(waitForText("↓ 2 个新提交", in: app))
        app.terminate()

        let after = [try await sourceFingerprint(workspace.source("应用 甲")), try await sourceFingerprint(workspace.source("工具"))]
        XCTAssertEqual(after, fingerprints, "只读检查不能改动源仓库")
    }
}
