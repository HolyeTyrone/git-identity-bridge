import XCTest
import GitBridgeCore

final class RecoveryUITests: BridgeUITestCase {
    func testInterruptedPushVerifiedFromTaskCenter() async throws {
        let workspace = try await makeWorkspace(["应用 甲"])
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let project = try await seedProject(workspace, name: "项目甲", repositories: ["应用 甲"])
        let peer = try await seedPeer(workspace)
        try await seedHandoff(workspace, project: project, peer: peer)
        try await localCommit(workspace, "应用 甲", file: "新.txt", content: "新\n")
        let taskID = try await withEngine(workspace) { engine in
            let send = try await engine.prepareSend(scope: .project(project), peerID: peer)
            let batch = try XCTUnwrap(send.publish, "\(send.blocked)")
            let tasks = try await engine.executePublish(batch)
            let task = try XCTUnwrap(tasks.first)
            XCTAssertEqual(task.state, .succeeded, task.detail)
            var interrupted = task
            interrupted.state = .unknown
            interrupted.detail = "推送中断，远端结果未知"
            try await engine.store.saveTask(interrupted)
            return task.id
        }
        // Startup verifies unknown pushes by itself; B stays unreachable during launch so the task is left for the task center.
        let remote = workspace.bRemote("应用 甲"), offline = workspace.bRoot.appendingPathComponent("离线.git")
        try FileManager.default.moveItem(at: remote, to: offline)

        let app = launch(workspace)
        defer { app.terminate() }
        XCTAssertTrue(element("attention-banner", in: app).waitForExistence(timeout: 30))
        let tasks = button("sidebar-tasks", in: app)
        XCTAssertEqual(tasks.value as? String, "1")
        screenshot(app, "推送结果待核验")
        try FileManager.default.moveItem(at: offline, to: remote)

        tasks.click()
        let row = element("tasks-table", in: app).tableRows.firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
        let verify = button("task-verify", in: app)
        XCTAssertTrue(waitEnabled(verify, timeout: 10))
        verify.click()
        waitIdle(app)
        XCTAssertTrue(waitForText(TaskState.succeeded.label, in: app, timeout: 30))
        let cleared = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "0"), object: tasks)
        XCTAssertEqual(XCTWaiter.wait(for: [cleared], timeout: 10), .completed, "待处理数应归零")
        screenshot(app, "推送已核验")
        app.terminate()

        let state = try await withEngine(workspace) { engine in try await engine.store.task(taskID).state }
        XCTAssertEqual(state, .succeeded)
    }

    func testLegacyGroupsClassifiedOnFirstLaunch() async throws {
        let workspace = try await makeWorkspace(["应用 甲"])
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        try await seedProject(workspace, name: "项目甲", repositories: ["应用 甲"])
        let target = try await withEngine(workspace) { engine in
            let id = try await repositoryID(engine, "应用 甲")
            let rules = IdentityRules(author: .unify(peerAuthor), committer: .unify(peerAuthor),
                                      importAuthor: .unify(localAuthor), importCommitter: .unify(localCommitter))
            let target = try await engine.saveTarget(PublishTarget(repositoryID: id, name: "旧 B", url: workspace.bRemote("应用 甲").path,
                                                                   sourceRef: "refs/heads/main", targetRef: "refs/heads/main", rules: rules))
            let batch = try await engine.preparePublish(repositoryIDs: [id], targetIDs: [target.id])
            let tasks = try await engine.executePublish(batch)
            XCTAssertTrue(tasks.allSatisfy { $0.state == .succeeded }, "\(tasks.map(\.detail))")
            return try await engine.store.target(target.id)
        }

        let app = launch(workspace)
        let choice = element("legacy-choice-应用 甲", in: app)
        XCTAssertTrue(choice.waitForExistence(timeout: 30), "首次启动应出现旧数据归类")
        XCTAssertTrue(waitForText("旧 B", in: app))
        screenshot(app, "旧数据归类")
        choice.click()
        app.menuItems["用这一组新建电脑"].click()
        button("legacy-save", in: app).click()
        XCTAssertTrue(element("sidebar-peer-旧 B", in: app).waitForExistence(timeout: 30))
        app.terminate()

        let (peers, stored) = try await withEngine(workspace) { engine in
            (try await engine.peers(), try await engine.store.target(target.id))
        }
        let peer = try XCTUnwrap(peers.first { $0.name == "旧 B" })
        XCTAssertNotNil(peer.binding(for: target.repositoryID))
        XCTAssertEqual(stored.epochID, target.epochID, "归类不能开启新的历史版本")

        let again = launch(workspace)
        defer { again.terminate() }
        XCTAssertFalse(element("legacy-save", in: again).waitForExistence(timeout: 5), "归类只在首次启动提示")
    }
}
