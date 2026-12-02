import XCTest
import GitBridgeCore

final class SendUITests: BridgeUITestCase {
    private func author(_ remote: URL, ref: String = "refs/heads/main") async throws -> String {
        try await git(remote).text(["log", "-1", "--format=%an <%ae>", ref])
    }

    func testFirstUseCreatesProjectPeerSettingsAndFirstSend() async throws {
        let workspace = try await makeWorkspace(["应用 甲", "工具"])
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let before = [try await sourceFingerprint(workspace.source("应用 甲")), try await sourceFingerprint(workspace.source("工具"))]

        let app = launch(workspace)
        defer { app.terminate() }
        let newProject = button("welcome-new-project", in: app)
        XCTAssertTrue(newProject.waitForExistence(timeout: 20))
        newProject.click()
        let name = element("project-name", in: app)
        XCTAssertTrue(name.waitForExistence(timeout: 10))
        name.click(); name.typeText("项目甲")
        element("project-include-应用 甲", in: app).click()
        element("project-include-工具", in: app).click()
        button("project-save", in: app).click()

        let addPeer = button("toolbar-add-peer", in: app)
        XCTAssertTrue(waitEnabled(addPeer, timeout: 30))
        addPeer.click()
        let peerName = element("peer-name", in: app)
        XCTAssertTrue(peerName.waitForExistence(timeout: 10))
        peerName.click(); peerName.typeText("B 电脑")
        element("peer-author-name", in: app).click(); element("peer-author-name", in: app).typeText(peerAuthor.name)
        element("peer-author-email", in: app).click(); element("peer-author-email", in: app).typeText(peerAuthor.email)
        element("peer-url-template", in: app).click(); element("peer-url-template", in: app).typeText(workspace.bRoot.path + "/{repoName}.git")
        button("peer-save", in: app).click()

        let save = button("handoff-save", in: app)
        XCTAssertTrue(waitEnabled(save, timeout: 30))
        save.click()
        XCTAssertTrue(waitForText("首次推送", in: app, timeout: 90))
        let confirm = button("send-confirm", in: app)
        XCTAssertTrue(waitEnabled(confirm, timeout: 60))
        XCTAssertTrue(confirm.label.contains("2 个仓库"), confirm.label)
        screenshot(app, "首次交出确认页")
        confirm.click()
        XCTAssertTrue(button("send-done", in: app).waitForExistence(timeout: 120))
        XCTAssertTrue(waitForText("git clone", in: app))
        app.terminate()

        for repository in ["应用 甲", "工具"] {
            let exported = try await author(workspace.bRemote(repository))
            XCTAssertEqual(exported, peerAuthor.display)
        }
        let after = [try await sourceFingerprint(workspace.source("应用 甲")), try await sourceFingerprint(workspace.source("工具"))]
        XCTAssertEqual(after, before, "交出不能改动源仓库")
    }

    func testDirtyRepositoryBlocksSendAndSkipContinues() async throws {
        let workspace = try await makeWorkspace(["应用 甲", "工具"])
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let project = try await seedProject(workspace, name: "项目甲", repositories: ["应用 甲", "工具"])
        let peer = try await seedPeer(workspace)
        try await seedHandoff(workspace, project: project, peer: peer)
        try await localCommit(workspace, "应用 甲", file: "a.txt", content: "a\n")
        try await localCommit(workspace, "工具", file: "t.txt", content: "t\n")
        try FileSystem.write(Data("draft\n".utf8), to: workspace.source("工具").appendingPathComponent("草稿.txt"))
        let mainBefore = try await git(workspace.bRemote("应用 甲")).oid("refs/heads/main")
        let toolsBefore = try await git(workspace.bRemote("工具")).oid("refs/heads/main")

        let app = launch(workspace)
        defer { app.terminate() }
        let send = button("send-button", in: app)
        XCTAssertTrue(waitEnabled(send))
        send.click()
        let skip = button("blocked-skip-工具", in: app)
        XCTAssertTrue(skip.waitForExistence(timeout: 60))
        XCTAssertTrue(waitForText("草稿.txt", in: app))
        XCTAssertFalse(button("send-confirm", in: app).exists, "整批阻断时不能出现推送按钮")
        screenshot(app, "整批阻断")
        skip.click()
        let confirm = button("send-confirm", in: app)
        XCTAssertTrue(waitEnabled(confirm, timeout: 60))
        XCTAssertTrue(confirm.label.contains("1 个仓库"), confirm.label)
        confirm.click()
        XCTAssertTrue(button("send-done", in: app).waitForExistence(timeout: 120))
        app.terminate()

        let mainAfter = try await git(workspace.bRemote("应用 甲")).oid("refs/heads/main")
        let toolsAfter = try await git(workspace.bRemote("工具")).oid("refs/heads/main")
        XCTAssertNotEqual(mainAfter, mainBefore)
        XCTAssertEqual(toolsAfter, toolsBefore)
    }

    func testOverrideRemoteHistoryNeedsPerBranchConfirmation() async throws {
        let workspace = try await makeWorkspace(["应用 甲"])
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let project = try await seedProject(workspace, name: "项目甲", repositories: ["应用 甲"])
        let peer = try await seedPeer(workspace)
        try await seedHandoff(workspace, project: project, peer: peer)
        let collaborator = try await collaboratorCommit(workspace, "应用 甲", file: "b.txt", content: "b\n")
        try await localCommit(workspace, "应用 甲", file: "a.txt", content: "a\n")

        let app = launch(workspace)
        defer { app.terminate() }
        let send = button("send-button", in: app)
        XCTAssertTrue(waitEnabled(send))
        send.click()
        XCTAssertTrue(waitForText("需先取回", in: app, timeout: 60))
        button("send-replace-应用 甲-main", in: app).click()
        let override = button("send-override-应用 甲-main", in: app)
        XCTAssertTrue(override.waitForExistence(timeout: 60))
        XCTAssertFalse(button("send-confirm", in: app).isEnabled, "未确认的覆盖不能推送")
        override.click()
        let approve = button("override-approve", in: app)
        XCTAssertTrue(approve.waitForExistence(timeout: 10))
        XCTAssertFalse(approve.isEnabled)
        element("override-confirm", in: app).click()
        XCTAssertTrue(waitEnabled(approve))
        approve.click()
        let confirm = button("send-confirm", in: app)
        XCTAssertTrue(waitEnabled(confirm))
        confirm.click()
        XCTAssertTrue(button("send-done", in: app).waitForExistence(timeout: 120))
        XCTAssertTrue(waitForText("git reset --hard FETCH_HEAD", in: app))
        screenshot(app, "覆盖后给出另一台电脑的更新命令")
        app.terminate()

        let contained = try await git(workspace.bRemote("应用 甲")).run(["merge-base", "--is-ancestor", collaborator, "refs/heads/main"]).exitCode == 0
        XCTAssertFalse(contained, "覆盖后 B 上的 main 不再包含协作者提交")
    }
}
