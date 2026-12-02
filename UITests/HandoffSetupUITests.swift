import XCTest
import GitBridgeCore

final class HandoffSetupUITests: BridgeUITestCase {
    func testHandoffSettingsOverrideShowsMigrationNotice() async throws {
        let workspace = try await makeWorkspace(["应用 甲", "工具"])
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let project = try await seedProject(workspace, name: "项目甲", repositories: ["应用 甲", "工具"])
        let peer = try await seedPeer(workspace)
        try await seedHandoff(workspace, project: project, peer: peer)
        let moved = workspace.bRoot.appendingPathComponent("工具-新.git")
        _ = try await git(workspace.root).checked(["init", "--bare", "-b", "main", moved.path])

        let app = launch(workspace)
        defer { app.terminate() }
        let settings = button("handoff-settings-button", in: app)
        XCTAssertTrue(waitEnabled(settings))
        settings.click()
        let address = element("handoff-url-工具", in: app)
        XCTAssertTrue(address.waitForExistence(timeout: 20))
        replaceText(address, with: moved.path)
        button("handoff-save", in: app).click()
        let notice = element("migration-notice", in: app)
        XCTAssertTrue(notice.waitForExistence(timeout: 30))
        XCTAssertTrue("\(notice.label)\(notice.value ?? "")".contains("工具"), notice.label)
        screenshot(app, "改地址后提示需要覆盖确认")
        app.terminate()

        try await withEngine(workspace) { engine in
            let tools = try await repositoryID(engine, "工具")
            let binding = try await engine.peers().first { $0.id == peer }?.binding(for: tools)
            XCTAssertEqual(binding?.urlFollowsDefault, false)
            let enabled = try await engine.store.targets(repositoryID: tools).filter(\.enabled)
            XCTAssertEqual(enabled.map { URL(fileURLWithPath: $0.url).lastPathComponent }, ["工具-新.git"])
        }
    }

    func testPeerPageEditAppliesToFollowingScopesOnlyWhenChecked() async throws {
        let workspace = try await makeWorkspace(["应用 甲", "工具"])
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let first = try await seedProject(workspace, name: "项目甲", repositories: ["应用 甲"])
        let second = try await seedProject(workspace, name: "项目乙", repositories: ["工具"])
        let peer = try await seedPeer(workspace)
        try await seedHandoff(workspace, project: first, peer: peer)
        try await seedHandoff(workspace, project: second, peer: peer)

        var app = launch(workspace)
        element("sidebar-peer-B 电脑", in: app).click()
        var email = element("peer-author-email", in: app)
        XCTAssertTrue(email.waitForExistence(timeout: 20))
        replaceText(email, with: "first@peer.test")
        button("peer-page-save", in: app).click()
        waitIdle(app)
        app.terminate()
        try await withEngine(workspace) { engine in
            let saved = try await engine.peers().first { $0.id == peer }
            XCTAssertEqual(saved?.initial.author.email, "first@peer.test")
            for project in [first, second] {
                let defaults = try await engine.handoffDefaults(scope: .project(project), peerID: peer)
                XCTAssertEqual(defaults.settings.author.email, peerAuthor.email, "未勾选时不能改已有项目")
            }
        }

        app = launch(workspace)
        defer { app.terminate() }
        element("sidebar-peer-B 电脑", in: app).click()
        email = element("peer-author-email", in: app)
        XCTAssertTrue(email.waitForExistence(timeout: 20))
        replaceText(email, with: "second@peer.test")
        let apply = element("peer-apply-following", in: app)
        XCTAssertTrue(apply.waitForExistence(timeout: 10))
        apply.click()
        button("peer-page-save", in: app).click()
        XCTAssertTrue(element("migration-notice", in: app).waitForExistence(timeout: 30))
        app.terminate()
        try await withEngine(workspace) { engine in
            for project in [first, second] {
                let defaults = try await engine.handoffDefaults(scope: .project(project), peerID: peer)
                XCTAssertEqual(defaults.settings.author.email, "second@peer.test")
                for repository in try await engine.repositories(in: .project(project)) {
                    let targets = try await engine.store.targets(repositoryID: repository.id)
                    let target = try XCTUnwrap(targets.first(where: \.enabled))
                    XCTAssertEqual(target.rules.author, .unify(Identity(name: peerAuthor.name, email: "second@peer.test")))
                }
            }
        }
    }
}
