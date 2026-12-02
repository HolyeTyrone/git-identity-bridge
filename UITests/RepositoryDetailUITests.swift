import XCTest
import GitBridgeCore

final class RepositoryDetailUITests: BridgeUITestCase {
    private func openDetail(_ name: String, in app: XCUIApplication) {
        let row = element("repo-row-\(name)", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 60))
        row.click()
    }

    private func waitGone(_ element: XCUIElement, timeout: TimeInterval) async {
        let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: element)
        await fulfillment(of: [gone], timeout: timeout)
    }

    /// Appends `count` empty commits to main with `git fast-import`; the tree, index and working tree stay the same.
    private func importHistory(_ directory: URL, count: Int) async throws {
        let source = git(directory)
        let parent = try await source.oid("refs/heads/main")!
        var stream = ""
        stream.reserveCapacity(count * 140)
        for index in 1...count {
            let message = "历史 \(index)\n"
            stream += "commit refs/heads/main\ncommitter \(localAuthor.name) <\(localAuthor.email)> \(1_600_000_000 + index) +0800\n"
            stream += "data \(message.utf8.count)\n\(message)"
            if index == 1 { stream += "from \(parent)\n" }
            stream += "\n"
        }
        _ = try await source.checked(["fast-import", "--quiet"], input: Data(stream.utf8), timeout: 300)
    }

    func testDetailEditsLocalIdentityAndSourceRemoteInTwoSteps() async throws {
        let workspace = try await makeWorkspace(["应用 甲"])
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let source = git(workspace.source("应用 甲"))
        let oldURL = workspace.root.appendingPathComponent("旧.git").path
        let newURL = workspace.root.appendingPathComponent("新.git").path
        _ = try await source.checked(["remote", "add", "origin", oldURL])
        let project = try await seedProject(workspace, name: "项目甲", repositories: ["应用 甲"])
        let peer = try await seedPeer(workspace)
        try await seedHandoff(workspace, project: project, peer: peer)
        let exportBefore = try await withEngine(workspace) { engine in
            Dictionary(uniqueKeysWithValues: try await engine.store.targets().map { ($0.id, $0.rules) })
        }
        XCTAssertFalse(exportBefore.isEmpty)
        let newLocal = Identity(name: "New Local", email: "new@local.test")

        let app = launch(workspace)
        defer { app.terminate() }
        openDetail("应用 甲", in: app)
        let edit = button("detail-local-identity-edit", in: app)
        XCTAssertTrue(waitEnabled(edit, timeout: 30))
        edit.click()
        let authorName = element("detail-author-name", in: app)
        XCTAssertTrue(authorName.waitForExistence(timeout: 10))
        replaceText(authorName, with: newLocal.name)
        replaceText(element("detail-author-email", in: app), with: newLocal.email)
        replaceText(element("detail-committer-name", in: app), with: newLocal.name)
        replaceText(element("detail-committer-email", in: app), with: newLocal.email)
        button("detail-identity-save", in: app).click()
        XCTAssertTrue(waitForText(newLocal.display, in: app, timeout: 30))
        waitIdle(app)

        let remoteEdit = button("detail-remote-edit", in: app)
        XCTAssertTrue(waitEnabled(remoteEdit, timeout: 30))
        remoteEdit.click()
        let fetch = element("remote-fetch-0", in: app)
        XCTAssertTrue(fetch.waitForExistence(timeout: 10))
        replaceText(fetch, with: newURL)
        button("remote-review", in: app).click()
        let apply = button("remote-apply", in: app)
        XCTAssertTrue(apply.waitForExistence(timeout: 30))
        XCTAssertTrue(waitForText(oldURL, in: app))
        XCTAssertTrue(waitForText(newURL, in: app))
        let unchanged = try await source.text(["config", "--get", "remote.origin.url"])
        XCTAssertEqual(unchanged, oldURL, "预览阶段不能写入")
        screenshot(app, "修改远端：旧值与新值")
        apply.click()
        await waitGone(apply, timeout: 30)
        app.terminate()

        let url = try await source.text(["config", "--get", "remote.origin.url"])
        XCTAssertEqual(url, newURL)
        let (record, targets) = try await withEngine(workspace) { engine in
            let record = try await engine.store.repositories().first { $0.name == "应用 甲" }
            return (record, try await engine.store.targets())
        }
        XCTAssertEqual(record?.localAuthor, newLocal)
        for target in targets where target.repositoryID == record?.id {
            XCTAssertEqual(target.rules.importAuthor, .unify(newLocal), "导入规则应改为新的本机身份")
            XCTAssertEqual(target.rules.author, exportBefore[target.id]?.author, "导出规则不变")
            XCTAssertEqual(target.rules.committer, exportBefore[target.id]?.committer, "导出规则不变")
        }
    }

    func testLargeHistoryScanShowsProgressAndCancels() async throws {
        let workspace = try await makeWorkspace(["应用 甲"])
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let project = try await seedProject(workspace, name: "项目甲", repositories: ["应用 甲"])
        let peer = try await seedPeer(workspace)
        try await seedHandoff(workspace, project: project, peer: peer)
        try await importHistory(workspace.source("应用 甲"), count: 24_000)
        let count = try await git(workspace.source("应用 甲")).text(["rev-list", "--count", "HEAD"])
        XCTAssertEqual(count, "24001")
        let before = try await sourceFingerprint(workspace.source("应用 甲"))
        let remoteBefore = try await git(workspace.bRemote("应用 甲")).oid("refs/heads/main")

        let app = launch(workspace)
        defer { app.terminate() }
        openDetail("应用 甲", in: app)
        let scan = button("detail-scan-history", in: app)
        XCTAssertTrue(waitEnabled(scan, timeout: 120))
        scan.click()
        XCTAssertTrue(element("busy-indicator", in: app).waitForExistence(timeout: 10))
        screenshot(app, "扫描完整历史进行中")
        button("cancel-operation", in: app).click()
        let cancelled = Date()
        waitIdle(app, timeout: 10)
        XCTAssertLessThan(Date().timeIntervalSince(cancelled), 10.5)
        XCTAssertTrue(waitForText("已取消", in: app, timeout: 5))
        app.terminate()

        let after = try await sourceFingerprint(workspace.source("应用 甲"))
        XCTAssertEqual(after, before, "扫描和取消都不能改动源仓库")
        let remoteAfter = try await git(workspace.bRemote("应用 甲")).oid("refs/heads/main")
        XCTAssertEqual(remoteAfter, remoteBefore)
    }
}
