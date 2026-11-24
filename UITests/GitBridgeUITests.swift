import XCTest
import Foundation
import GitBridgeCore

@MainActor
final class GitBridgeUITests: XCTestCase {
    struct Seed: Sendable {
        var root: URL
        var source: URL
        var remote: URL
        var state: URL
        var repositoryID: UUID
        var targetID: UUID
    }
    override func setUp() { super.setUp(); continueAfterFailure = false }
    // XCTest's macOS runner is sandboxed. Call the selected developer directory's
    // Git directly instead of /usr/bin/git, whose xcrun wrapper rejects a sandbox.
    var gitPath: String { ProcessInfo.processInfo.environment["GIB_UI_GIT_PATH"] ?? "/usr/bin/git" }
    var runner: GitRunner { GitRunner(executable: gitPath) }
    func waitForText(_ text: String, in app: XCUIApplication, timeout: TimeInterval = 30) -> Bool {
        // debugDescription truncates long Text values, including repository URLs.
        // Query the full accessibility label first; keep the composed Table-row
        // snapshot fallback for macOS SwiftUI's historical identity table.
        let predicate = NSPredicate { object, _ in
            guard let application = object as? XCUIApplication else { return false }
            let label = application.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
            let value = application.staticTexts.matching(NSPredicate(format: "value CONTAINS %@", text)).firstMatch
            return label.exists || value.exists || application.debugDescription.contains(text)
        }
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: app)], timeout: timeout) == .completed
        if !result {
            let attachment = XCTAttachment(string: app.debugDescription)
            attachment.name = "缺少界面文本：\(text)"; attachment.lifetime = .keepAlways; add(attachment)
        }
        return result
    }

    func seed() async throws -> Seed {
        print("UI fixture Git binary: \(gitPath)")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("GitBridge UI 中文-\(UUID().uuidString)")
        try FileSystem.directory(root)
        let source = root.appendingPathComponent("源工作区"), remote = root.appendingPathComponent("发布.git"), state = root.appendingPathComponent("state")
        let git = GitClient(path: root.path, runner: runner, managed: true, environment: ["GIT_AUTHOR_NAME": "Local Author", "GIT_AUTHOR_EMAIL": "a@local.test", "GIT_COMMITTER_NAME": "Local Committer", "GIT_COMMITTER_EMAIL": "c@local.test"])
        _ = try await git.checked(["init", "-b", "main", source.path]); _ = try await git.checked(["init", "--bare", "-b", "main", remote.path])
        let sourceGit = GitClient(path: source.path, runner: runner, managed: true, environment: git.environment)
        _ = try await sourceGit.checked(["config", "user.name", "Local Committer"]); _ = try await sourceGit.checked(["config", "user.email", "c@local.test"])
        _ = try await sourceGit.checked(["config", "author.name", "Local Author"]); _ = try await sourceGit.checked(["config", "author.email", "a@local.test"])
        try FileSystem.write(Data("base\n".utf8), to: source.appendingPathComponent("base.txt"))
        _ = try await sourceGit.checked(["add", "base.txt"]); _ = try await sourceGit.checked(["commit", "--no-gpg-sign", "-m", "initial"])
        let engine = try BridgeEngine(root: state, gitExecutable: gitPath)
        let repo = try await engine.addRepository(path: source.path)
        let rules = IdentityRules(author: .unify(Identity(name: "Publish", email: "p@remote.test")), committer: .unify(Identity(name: "Publish C", email: "pc@remote.test")), importAuthor: .unify(Identity(name: "Local Author", email: "a@local.test")), importCommitter: .unify(Identity(name: "Local Committer", email: "c@local.test")))
        let target = try await engine.saveTarget(PublishTarget(repositoryID: repo.id, name: "UI 本地目标", url: remote.path, rules: rules))
        try await engine.shutdown()
        return Seed(root: root, source: source, remote: remote, state: state, repositoryID: repo.id, targetID: target.id)
    }
    func launch(_ seed: Seed) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["GIB_DATA_ROOT"] = seed.state.path
        app.launchEnvironment["GIB_GIT_PATH"] = gitPath
        app.launch()
        let prepare = app.buttons["prepare-push"].firstMatch
        XCTAssertTrue(prepare.waitForExistence(timeout: 20))
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == true"), object: prepare)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 20), .completed)
        return app
    }
    func replaceText(_ field: XCUIElement, with value: String) {
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.click(); field.typeKey("a", modifierFlags: .command); field.typeKey(XCUIKeyboardKey.delete, modifierFlags: [])
        if !value.isEmpty { field.typeText(value) }
        // Commit editing before the next click so transient input panels cannot
        // leave XCTest bound to an accessibility element that has disappeared.
        field.typeKey(XCUIKeyboardKey.tab, modifierFlags: [])
    }
    func selectMapping(_ identifier: String, in app: XCUIApplication) {
        let picker = app.descendants(matching: .any).matching(identifier: identifier + "-mode").firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        let mapping = picker.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "指定映射")).firstMatch
        XCTAssertTrue(mapping.waitForExistence(timeout: 10)); mapping.click()
    }

    func selectCoAuthorMode(_ label: String, identifier: String, in app: XCUIApplication) {
        let picker = app.descendants(matching: .any).matching(identifier: identifier + "-mode").firstMatch
        let option = picker.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch
        guard revealEditorElement(option, in: app) else { return }
        option.click()
    }

    @discardableResult
    func revealEditorElement(_ element: XCUIElement, in app: XCUIApplication) -> Bool {
        guard element.waitForExistence(timeout: 10) else { XCTFail("目标编辑元素没有出现"); return false }
        let scroll = app.scrollViews["target-editor-scroll"].firstMatch
        for _ in 0..<9 {
            let frame = element.frame, viewport = scroll.frame
            if element.isHittable && frame.minY >= viewport.minY + 8 && frame.maxY <= viewport.maxY - 8 { return true }
            scroll.scroll(byDeltaX: 0, deltaY: frame.minY < viewport.minY ? 250 : -250)
        }
        XCTFail("目标编辑元素滚动后仍在可视区域外：\(element.identifier)"); return false
    }
    func replaceEditorText(_ identifier: String, with value: String, in app: XCUIApplication) {
        let field = app.textFields[identifier]
        guard revealEditorElement(field, in: app) else { return }
        replaceText(field, with: value)
    }
    func seedCoAuthorCommit(_ identities: [Identity], file: String, git: GitClient, directory: URL) async throws -> String {
        try FileSystem.write(Data((file + "\n").utf8), to: directory.appendingPathComponent(file))
        _ = try await git.checked(["add", "--", file])
        let message = "协作者开发 \(file)\n\n" + identities.map { "Co-Authored-By: \($0.display)" }.joined(separator: "\n")
        _ = try await git.checked(["commit", "--no-gpg-sign", "-m", message])
        return try await git.oid("HEAD")!
    }
    func waitForIdle(_ app: XCUIApplication) {
        let prepare = app.buttons["prepare-push"].firstMatch
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == true"), object: prepare)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 40), .completed)
    }

    func assertCenteredPlaceholder(_ identifier: String, in app: XCUIApplication) {
        let title = app.staticTexts[identifier + "-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        let window = app.windows.firstMatch.frame
        let divider = app.splitters.firstMatch.frame
        let toolbar = identifier == "sync-empty" ? app.popUpButtons["选择目标与分支拉回"] : app.buttons["刷新"]
        XCTAssertTrue(toolbar.exists)
        let top = toolbar.frame.maxY
        let bottom = app.buttons["任务记录"].firstMatch.frame.minY
        // Accessibility containers report their children's bounds, so compare
        // against the actual surrounding sidebar, toolbar and footer instead.
        XCTAssertGreaterThan(bottom - top, 300)
        XCTAssertLessThan(abs(title.frame.midX - (divider.maxX + window.maxX) / 2), 16)
        XCTAssertLessThan(abs(title.frame.midY - (top + bottom) / 2), 45)
    }
    func targetTab(in app: XCUIApplication) -> XCUIElement {
        app.radioButtons[WorkspaceTabLabel.targets].exists ? app.radioButtons[WorkspaceTabLabel.targets] : app.buttons[WorkspaceTabLabel.targets]
    }
    func testBranchCheckboxesHistoricalMappingsBulkFillAndFirstPushFromTargetPage() async throws {
        let seed = try await seed()
        defer { try? FileManager.default.removeItem(at: seed.root) }
        let git = GitClient(path: seed.source.path, runner: runner, managed: true)
        let special = Identity(name: "Other Author", email: "other@local.test")
        _ = try await git.checked(["switch", "-c", "feature/中文"])
        try FileSystem.write(Data("feature\n".utf8), to: seed.source.appendingPathComponent("feature.txt"))
        let featureGit = GitClient(path: seed.source.path, runner: runner, managed: true, environment: ["GIT_AUTHOR_NAME": special.name, "GIT_AUTHOR_EMAIL": special.email])
        _ = try await featureGit.checked(["add", "feature.txt"]); _ = try await featureGit.checked(["commit", "--no-gpg-sign", "-m", "feature"])
        _ = try await git.checked(["branch", "scratch"]); _ = try await git.checked(["switch", "main"])
        let remote = seed.root.appendingPathComponent("多分支发布.git")
        _ = try await git.checked(["init", "--bare", "-b", "main", remote.path])
        let beforeRefs = try await git.text(["for-each-ref", "--format=%(refname) %(objectname)"])
        let beforeIndex = try Data(contentsOf: seed.source.appendingPathComponent(".git/index"))
        let beforeConfig = try await git.checked(["config", "--local", "--null", "--list"]).stdout
        let app = launch(seed); defer { app.terminate() }
        targetTab(in: app).click(); app.buttons["add-target"].click()
        replaceText(app.textFields["target-name"], with: "多分支 UI 目标")
        replaceText(app.textFields["target-url"], with: remote.path)
        app.buttons["select-all-branches"].click()
        let scratch = app.checkBoxes["branch-refs/heads/scratch"]
        XCTAssertTrue(scratch.exists); XCTAssertTrue((scratch.value as? Int) == 1 || (scratch.value as? String) == "1"); scratch.click()
        XCTAssertTrue(waitForText("2 个分支 · 2 个不同提交", in: app))
        selectMapping("export-author", in: app)
        replaceText(app.textFields["export-author-bulk-name"], with: "Published Group")
        replaceText(app.textFields["export-author-bulk-email"], with: "bulk@publish.test")
        app.buttons["export-author-fill"].click()
        let specialID = String(Codec.digest(Data(special.display.utf8)).prefix(12))
        replaceText(app.textFields["export-author-\(specialID)-name"], with: "Special Publish Name")
        selectMapping("export-committer", in: app)
        replaceText(app.textFields["export-committer-bulk-name"], with: "")
        replaceText(app.textFields["export-committer-bulk-email"], with: "committer@publish.test")
        app.buttons["export-committer-fill"].click()
        app.buttons["save-target"].click()
        XCTAssertTrue(waitForText("下一步：预览并推送", in: app))
        waitForIdle(app)
        let store = try BridgeStore(path: seed.state.appendingPathComponent("state.sqlite").path)
        let configured = try await store.targets().filter { $0.name == "多分支 UI 目标" }
        XCTAssertEqual(Set(configured.map(\.sourceRef)), ["refs/heads/main", "refs/heads/feature/中文"])
        XCTAssertEqual(Set(configured.compactMap(\.groupID)).count, 1)
        app.buttons["prepare-repository-push"].click()
        XCTAssertTrue(waitForText("新建发布", in: app))
        app.buttons["execute-push"].click()
        XCTAssertTrue(waitForText("已核验成功", in: app)); waitForIdle(app)
        let remoteGit = GitClient(path: remote.path, runner: runner, managed: true)
        let mainOID = try await remoteGit.oid("refs/heads/main")!
        let featureOID = try await remoteGit.oid("refs/heads/feature/中文")!
        let main = try await GitObjects.commit(mainOID, in: remoteGit)
        let feature = try await GitObjects.commit(featureOID, in: remoteGit)
        XCTAssertEqual(main.author.identity, Identity(name: "Published Group", email: "bulk@publish.test"))
        XCTAssertEqual(feature.author.identity, Identity(name: "Special Publish Name", email: "bulk@publish.test"))
        XCTAssertEqual(feature.committer.identity, Identity(name: "Local Committer", email: "committer@publish.test"))
        let scratchOID = try await remoteGit.oid("refs/heads/scratch"); XCTAssertNil(scratchOID)
        let afterRefs = try await git.text(["for-each-ref", "--format=%(refname) %(objectname)"]); XCTAssertEqual(afterRefs, beforeRefs)
        XCTAssertEqual(try Data(contentsOf: seed.source.appendingPathComponent(".git/index")), beforeIndex)
        let afterConfig = try await git.checked(["config", "--local", "--null", "--list"]).stdout; XCTAssertEqual(afterConfig, beforeConfig)
        for target in configured { let checkpoint = try await store.checkpoint(target.id); XCTAssertNotNil(checkpoint) }
        targetTab(in: app).click()
        let attachment = XCTAttachment(screenshot: app.screenshot()); attachment.name = "目标页明确的首次 Push 引导与多分支"; attachment.lifetime = .keepAlways; add(attachment)
    }
    func testEditingExistingTargetSelectsAllBranchesAndPreservesPublishedBaseline() async throws {
        let seed = try await seed()
        defer { try? FileManager.default.removeItem(at: seed.root) }
        let git = GitClient(path: seed.source.path, runner: runner, managed: true)
        _ = try await git.checked(["branch", "feature/tablet"])
        let app = launch(seed); defer { app.terminate() }
        app.buttons["prepare-push"].firstMatch.click(); XCTAssertTrue(app.buttons["execute-push"].waitForExistence(timeout: 30)); app.buttons["execute-push"].click()
        XCTAssertTrue(waitForText("已核验成功", in: app)); waitForIdle(app)
        let store = try BridgeStore(path: seed.state.appendingPathComponent("state.sqlite").path)
        let original = try await store.target(seed.targetID)
        let originalCheckpoint = try await store.checkpoint(original.id)!
        targetTab(in: app).click(); app.buttons["edit-target-\(seed.targetID.uuidString)"].click()
        app.buttons["select-all-branches"].click()
        XCTAssertTrue(waitForText("2 个分支 · 1 个不同提交", in: app))
        app.buttons["save-target"].click(); waitForIdle(app)
        let updated = try await store.target(original.id)
        XCTAssertEqual(updated.epochID, original.epochID)
        XCTAssertEqual(updated.groupID, original.id)
        let preserved = try await store.checkpoint(original.id); XCTAssertEqual(preserved, originalCheckpoint)
        app.buttons["prepare-group-\(original.id.uuidString)"].click()
        XCTAssertTrue(waitForText("正常增量", in: app)); XCTAssertTrue(waitForText("新建发布", in: app))
        app.buttons["execute-push"].click(); XCTAssertTrue(waitForText("已核验成功", in: app)); waitForIdle(app)
        app.terminate()
        let restarted = launch(seed)
        targetTab(in: restarted).click()
        XCTAssertTrue(waitForText("2 个分支已勾选", in: restarted))
        let targets = try await store.targets()
        XCTAssertEqual(targets.count, 2)
        XCTAssertEqual(Set(targets.map(\.presentationID)), [original.id])
        for target in targets { let checkpoint = try await store.checkpoint(target.id); XCTAssertNotNil(checkpoint) }
        restarted.terminate()
    }
    func testDesktopPublishPullPreviewAndApplyWithActualGit() async throws {
        let seed = try await seed()
        defer { try? FileManager.default.removeItem(at: seed.root) }
        let sourceGit = GitClient(path: seed.source.path, runner: runner, managed: true)
        let oldRemote = seed.root.appendingPathComponent("原地址.git")
        _ = try await sourceGit.checked(["init", "--bare", "-b", "main", oldRemote.path])
        _ = try await sourceGit.checked(["remote", "add", "upstream", oldRemote.path])
        let originalHead = try await sourceGit.oid("HEAD")!
        let beforeConfig = try await sourceGit.checked(["config", "--local", "--null", "--list"]).stdout
        let beforeIndex = try Data(contentsOf: seed.source.appendingPathComponent(".git/index"))
        let app = launch(seed)
        defer { app.terminate() }
        app.buttons["prepare-push"].firstMatch.click()
        let execute = app.buttons["execute-push"].firstMatch
        XCTAssertTrue(execute.waitForExistence(timeout: 30))
        for text in ["源工作区 · 原地址保留", "原 fetch：", oldRemote.path, seed.remote.path, "源历史身份 → 发布身份", "Local Author", "a@local.test", "p@remote.test", "pc@remote.test"] {
            XCTAssertTrue(waitForText(text, in: app))
        }
        XCTAssertFalse(app.sheets.firstMatch.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", originalHead, originalHead)).firstMatch.exists)
        execute.click(); XCTAssertTrue(waitForText("已核验成功", in: app)); waitForIdle(app)
        let collaborator = seed.root.appendingPathComponent("另一电脑")
        let git = GitClient(path: seed.root.path, runner: runner, managed: true)
        _ = try await git.checked(["clone", "--no-local", "--", seed.remote.path, collaborator.path])
        let other = GitClient(path: collaborator.path, runner: runner, managed: true, environment: ["GIT_AUTHOR_NAME": "Collaborator", "GIT_AUTHOR_EMAIL": "a@remote.test", "GIT_COMMITTER_NAME": "Remote Builder", "GIT_COMMITTER_EMAIL": "c@remote.test"])
        try FileSystem.write(Data("from another computer\n".utf8), to: collaborator.appendingPathComponent("incoming.txt"))
        try FileSystem.write(Data("base\nremote edit\n".utf8), to: collaborator.appendingPathComponent("base.txt"))
        _ = try await other.checked(["add", "incoming.txt", "base.txt"])
        _ = try await other.checked(["commit", "--no-gpg-sign", "-m", "other computer"])
        _ = try await other.checked(["push", "--", seed.remote.path, "HEAD:refs/heads/main"])
        let observedRemote = try await other.oid("HEAD")!
        targetTab(in: app).click()
        let analyze = app.buttons["analyze-\(seed.targetID.uuidString)"]
        XCTAssertTrue(analyze.waitForExistence(timeout: 10)); analyze.click()
        let review = app.buttons["review-apply"]
        XCTAssertTrue(review.waitForExistence(timeout: 30)); waitForIdle(app)
        for text in ["远端新增 1 个提交", "other computer", "incoming.txt", "base.txt", "新增提交的身份恢复", "Collaborator", "Remote Builder", "a@remote.test", "c@remote.test", "a@local.test", "c@local.test", "为什么恢复身份？"] {
            XCTAssertTrue(waitForText(text, in: app))
        }
        let beforeApplyHead = try await sourceGit.oid("HEAD"); XCTAssertEqual(beforeApplyHead, originalHead)
        XCTAssertFalse(FileManager.default.fileExists(atPath: seed.source.appendingPathComponent("incoming.txt").path))
        XCTAssertEqual(try String(contentsOf: seed.source.appendingPathComponent("base.txt"), encoding: .utf8), "base\n")
        XCTAssertEqual(try Data(contentsOf: seed.source.appendingPathComponent(".git/index")), beforeIndex)
        review.click()
        let apply = app.buttons["execute-apply"]
        XCTAssertTrue(apply.waitForExistence(timeout: 10))
        XCTAssertTrue(waitForText("确认后本机将修改的文件", in: app))
        XCTAssertTrue(waitForText("新增提交的身份恢复", in: app))
        XCTAssertFalse(app.sheets.firstMatch.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", originalHead, originalHead)).firstMatch.exists)
        XCTAssertFalse(app.sheets.firstMatch.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", observedRemote, observedRemote)).firstMatch.exists)
        apply.click(); XCTAssertTrue(waitForText("候选已应用", in: app))
        app.windows.buttons["完成"].firstMatch.click()
        XCTAssertEqual(try String(contentsOf: seed.source.appendingPathComponent("incoming.txt"), encoding: .utf8), "from another computer\n")
        XCTAssertEqual(try String(contentsOf: seed.source.appendingPathComponent("base.txt"), encoding: .utf8), "base\nremote edit\n")
        let status = try await sourceGit.checked(["status", "--porcelain=v2", "-z"]).stdout; XCTAssertTrue(status.isEmpty)
        let restored = try await GitObjects.commit(try await sourceGit.oid("HEAD")!, in: sourceGit)
        XCTAssertEqual(restored.author.identity, Identity(name: "Local Author", email: "a@local.test"))
        XCTAssertEqual(restored.committer.identity, Identity(name: "Local Committer", email: "c@local.test"))
        XCTAssertEqual(restored.parents, [originalHead])
        let afterConfig = try await sourceGit.checked(["config", "--local", "--null", "--list"]).stdout; XCTAssertEqual(afterConfig, beforeConfig)
        let remoteGit = GitClient(path: seed.remote.path, runner: runner, managed: true)
        let remoteAfterApply = try await remoteGit.oid("refs/heads/main"); XCTAssertEqual(remoteAfterApply, observedRemote)
        let attachment = XCTAttachment(screenshot: app.screenshot()); attachment.name = "图形身份与文件预览后的真实双向应用"; attachment.lifetime = .keepAlways; add(attachment)
    }

    func waitForEnabled(_ element: XCUIElement, timeout: TimeInterval = 40) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == true"), object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    @discardableResult
    func clickVisible(_ element: XCUIElement, in app: XCUIApplication, scrollingUp: Bool = true) -> Bool {
        guard element.waitForExistence(timeout: 15) else { XCTFail("操作入口没有出现"); return false }
        let scroll = app.scrollViews["sync-plans-scroll"].firstMatch
        for _ in 0..<10 {
            let frame = element.frame, viewport = scroll.frame
            if element.isHittable && frame.minY >= viewport.minY + 8 && frame.maxY <= viewport.maxY - 8 { element.click(); return true }
            let upward = frame.minY < viewport.minY || (frame.isEmpty && scrollingUp)
            scroll.scroll(byDeltaX: 0, deltaY: upward ? 360 : -360)
        }
        XCTFail("滚动后操作入口仍无法点击：\(element.identifier)")
        return false
    }

    func testRepeatedPullShowsOneBranchAndEditedImportIdentitySurvivesRestartAndApplies() async throws {
        let seed = try await seed()
        defer { try? FileManager.default.removeItem(at: seed.root) }
        let source = GitClient(path: seed.source.path, runner: runner, managed: true)
        let originalHead = try await source.oid("HEAD")!
        let beforeIndex = try Data(contentsOf: seed.source.appendingPathComponent(".git/index"))
        let beforeConfig = try await source.checked(["config", "--local", "--null", "--list"]).stdout
        var app = launch(seed)
        defer { app.terminate() }
        app.buttons["prepare-push"].firstMatch.click()
        let push = app.buttons["execute-push"].firstMatch
        XCTAssertTrue(push.waitForExistence(timeout: 30))
        push.click(); XCTAssertTrue(waitForText("已核验成功", in: app)); waitForIdle(app)
        let collaborator = seed.root.appendingPathComponent("另一电脑修改作者")
        let rootGit = GitClient(path: seed.root.path, runner: runner, managed: true)
        _ = try await rootGit.checked(["clone", "--no-local", "--", seed.remote.path, collaborator.path])
        let other = GitClient(path: collaborator.path, runner: runner, managed: true, environment: ["GIT_AUTHOR_NAME": "Remote author", "GIT_AUTHOR_EMAIL": "remote-a@example.test", "GIT_COMMITTER_NAME": "Remote builder", "GIT_COMMITTER_EMAIL": "remote-c@example.test"])
        try FileSystem.write(Data("incoming\n".utf8), to: collaborator.appendingPathComponent("incoming.txt"))
        _ = try await other.checked(["add", "incoming.txt"])
        _ = try await other.checked(["commit", "--no-gpg-sign", "-m", "incoming identity"])
        _ = try await other.checked(["push", "--", seed.remote.path, "HEAD:refs/heads/main"])
        let observed = try await other.oid("HEAD")!
        targetTab(in: app).click()
        let analyze = app.buttons["analyze-\(seed.targetID.uuidString)"]
        XCTAssertTrue(analyze.waitForExistence(timeout: 10)); analyze.click()
        let review = app.buttons["review-apply"]
        XCTAssertTrue(review.waitForExistence(timeout: 30)); waitForIdle(app)
        let reanalyzeID = "reanalyze-\(seed.targetID.uuidString)"
        for _ in 0..<3 {
            guard clickVisible(app.buttons[reanalyzeID], in: app) else { return }
            waitForIdle(app)
            XCTAssertTrue(waitForText("最新预演 · 1 个目标分支", in: app))
            XCTAssertEqual(app.buttons.matching(identifier: reanalyzeID).count, 1)
            XCTAssertEqual(app.buttons.matching(identifier: "review-apply").count, 1)
        }
        let store = try BridgeStore(path: seed.state.appendingPathComponent("state.sqlite").path)
        let historical = try await store.plans(SyncPlan.self, kind: "sync")
        guard historical.count == 4 else { XCTFail("重复分析未生成四份历史记录，实际 \(historical.count) 份"); return }
        guard clickVisible(app.buttons["edit-import-\(seed.targetID.uuidString)"], in: app) else { return }
        let sheet = app.sheets.firstMatch
        replaceText(sheet.textFields["import-author-name"], with: "Edited UI author")
        replaceText(sheet.textFields["import-author-email"], with: "edited-a@local.test")
        replaceText(sheet.textFields["import-committer-name"], with: "Edited UI committer")
        replaceText(sheet.textFields["import-committer-email"], with: "edited-c@local.test")
        let save = app.buttons["save-target"]
        XCTAssertTrue(waitForEnabled(save, timeout: 20))
        save.click(); waitForIdle(app)
        XCTAssertTrue(waitForText("此预演已过期", in: app))
        XCTAssertTrue(waitForText("edited-a@local.test", in: app))
        XCTAssertTrue(waitForText("edited-c@local.test", in: app))
        XCTAssertFalse(app.buttons["review-apply"].isEnabled)
        guard clickVisible(app.buttons[reanalyzeID], in: app) else { return }
        let currentReview = app.buttons["review-apply"]
        guard waitForEnabled(currentReview) else { XCTFail("重新分析没有生成可应用的新预演"); return }
        waitForIdle(app)
        for text in ["最新预演 · 1 个目标分支", "Edited UI author", "edited-a@local.test", "Edited UI committer", "edited-c@local.test", "remote-a@example.test", "remote-c@example.test", "incoming.txt"] {
            XCTAssertTrue(waitForText(text, in: app))
        }
        XCTAssertEqual(app.buttons.matching(identifier: reanalyzeID).count, 1)
        let current = try await store.target(seed.targetID)
        let previews = try await store.plans(SyncPlan.self, kind: "sync")
        guard previews.count == 5 else { XCTFail("修改身份后未生成新预演，实际 \(previews.count) 份"); return }
        let latest = try XCTUnwrap(SyncPlan.latestPerTarget(previews).first)
        let previewAuthor = try XCTUnwrap(latest.restore.identityPreview?.first { $0.role == .author })
        let previewCommitter = try XCTUnwrap(latest.restore.identityPreview?.first { $0.role == .committer })
        XCTAssertEqual(previewAuthor.from, Identity(name: "Remote author", email: "remote-a@example.test"))
        XCTAssertEqual(previewAuthor.to, Identity(name: "Edited UI author", email: "edited-a@local.test"))
        XCTAssertEqual(previewCommitter.from, Identity(name: "Remote builder", email: "remote-c@example.test"))
        XCTAssertEqual(previewCommitter.to, Identity(name: "Edited UI committer", email: "edited-c@local.test"))
        XCTAssertEqual(latest.epochID, current.epochID)
        XCTAssertEqual(latest.importRules?.importAuthor, .unify(Identity(name: "Edited UI author", email: "edited-a@local.test")))
        XCTAssertEqual(latest.importRules?.importCommitter, .unify(Identity(name: "Edited UI committer", email: "edited-c@local.test")))
        let beforeApply = try await source.oid("HEAD")
        XCTAssertEqual(beforeApply, originalHead)
        XCTAssertEqual(try Data(contentsOf: seed.source.appendingPathComponent(".git/index")), beforeIndex)
        XCTAssertFalse(FileManager.default.fileExists(atPath: seed.source.appendingPathComponent("incoming.txt").path))
        let attachment = XCTAttachment(screenshot: app.screenshot()); attachment.name = "重复拉回只显示最新分支并使用修改后的导入身份"; attachment.lifetime = .keepAlways; add(attachment)
        app.terminate(); app = launch(seed)
        app.radioButtons["拉回与合并"].click()
        XCTAssertTrue(waitForText("最新预演 · 1 个目标分支", in: app))
        XCTAssertEqual(app.buttons.matching(identifier: reanalyzeID).count, 1)
        XCTAssertTrue(waitForText("edited-a@local.test", in: app))
        XCTAssertTrue(waitForText("edited-c@local.test", in: app))
        guard clickVisible(app.buttons["review-apply"], in: app, scrollingUp: false) else { return }
        let apply = app.buttons["execute-apply"]
        guard apply.waitForExistence(timeout: 10), apply.isEnabled else { XCTFail("重启后没有可确认的应用计划"); return }
        apply.click(); XCTAssertTrue(waitForText("候选已应用", in: app))
        app.windows.buttons["完成"].firstMatch.click(); waitForIdle(app)
        let appliedHead = try await source.oid("HEAD")!
        let restored = try await GitObjects.commit(appliedHead, in: source)
        XCTAssertEqual(restored.author.identity, Identity(name: "Edited UI author", email: "edited-a@local.test"))
        XCTAssertEqual(restored.committer.identity, Identity(name: "Edited UI committer", email: "edited-c@local.test"))
        XCTAssertEqual(restored.parents, [originalHead])
        let afterConfig = try await source.checked(["config", "--local", "--null", "--list"]).stdout
        XCTAssertEqual(afterConfig, beforeConfig)
        let remote = GitClient(path: seed.remote.path, runner: runner, managed: true)
        let remoteAfterApply = try await remote.oid("refs/heads/main")
        XCTAssertEqual(remoteAfterApply, observed)
        XCTAssertTrue(waitForText("已应用", in: app))
    }
    func testProjectsGroupMoveCollapseAndRestartWithoutChangingPublishedBaseline() async throws {
        let seed = try await seed()
        defer { try? FileManager.default.removeItem(at: seed.root) }
        let sourceGit = GitClient(path: seed.source.path, runner: runner, managed: true)
        let secondPath = seed.root.appendingPathComponent("服务仓库")
        _ = try await sourceGit.checked(["clone", "--no-local", "--", seed.source.path, secondPath.path])
        let secondGit = GitClient(path: secondPath.path, runner: runner, managed: true)
        for (key, value) in [("user.name", "Server Committer"), ("user.email", "server@local.test"), ("author.name", "Server Author"), ("author.email", "server-author@local.test")] {
            _ = try await secondGit.checked(["config", key, value])
        }
        let engine = try BridgeEngine(root: seed.state, gitExecutable: gitPath)
        let second = try await engine.addRepository(path: secondPath.path)
        try await engine.shutdown()
        let beforeRefs = try await sourceGit.text(["for-each-ref", "--format=%(refname) %(objectname)"])
        let beforeConfig = try await sourceGit.checked(["config", "--local", "--null", "--list"]).stdout
        let beforeIndex = try Data(contentsOf: seed.source.appendingPathComponent(".git/index"))
        let app = launch(seed); defer { app.terminate() }
        app.radioButtons["拉回与合并"].click()
        assertCenteredPlaceholder("sync-empty", in: app)
        app.buttons["prepare-push"].firstMatch.click()
        XCTAssertTrue(app.buttons["execute-push"].waitForExistence(timeout: 30)); app.buttons["execute-push"].click()
        XCTAssertTrue(waitForText("已核验成功", in: app)); waitForIdle(app)
        let store = try BridgeStore(path: seed.state.appendingPathComponent("state.sqlite").path)
        let originalTarget = try await store.target(seed.targetID)
        let originalCheckpoint = try await store.checkpoint(seed.targetID)
        XCTAssertNotNil(originalCheckpoint)
        app.buttons["add-project"].click()
        replaceText(app.textFields["project-name"], with: "Mobile Project")
        app.buttons["project-select-all"].click(); app.buttons["save-project"].click()
        XCTAssertTrue(waitForText("Mobile Project", in: app)); waitForIdle(app)
        let project = try await store.projects().first!
        let grouped = try await store.projectMemberships()
        XCTAssertEqual(grouped[seed.repositoryID], project.id); XCTAssertEqual(grouped[second.id], project.id)
        let row = app.descendants(matching: .outlineRow).containing(NSPredicate(format: "label CONTAINS %@", project.name)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10)); row.disclosureTriangles.firstMatch.click(); waitForIdle(app)
        let collapsed = try await store.projects().first!
        XCTAssertFalse(collapsed.isExpanded)
        app.terminate()
        let restarted = launch(seed); defer { restarted.terminate() }
        XCTAssertTrue(waitForText(project.name, in: restarted))
        let hiddenRepository = restarted.checkBoxes["select-repository-" + seed.repositoryID.uuidString]
        XCTAssertFalse(hiddenRepository.exists && hiddenRepository.isHittable)
        let restartedRow = restarted.descendants(matching: .outlineRow).containing(NSPredicate(format: "label CONTAINS %@", project.name)).firstMatch
        restartedRow.disclosureTriangles.firstMatch.click(); waitForIdle(restarted)
        restarted.popUpButtons["manage-projects"].click()
        let edit = restarted.menuItems[project.name]
        XCTAssertTrue(edit.waitForExistence(timeout: 10)); edit.click()
        replaceText(restarted.textFields["project-name"], with: "Renamed Project")
        restarted.checkBoxes["project-member-" + second.id.uuidString].click()
        restarted.buttons["save-project"].click()
        XCTAssertTrue(waitForText("Renamed Project", in: restarted)); waitForIdle(restarted)
        let movedOut = try await store.projectMemberships(); XCTAssertNil(movedOut[second.id])
        restarted.buttons["add-project"].click()
        replaceText(restarted.textFields["project-name"], with: "Server Project")
        restarted.buttons["清空"].click()
        restarted.checkBoxes["project-member-" + second.id.uuidString].click()
        restarted.buttons["save-project"].click()
        XCTAssertTrue(waitForText("Server Project", in: restarted)); waitForIdle(restarted)
        let projects = try await store.projects(); XCTAssertEqual(projects.count, 2)
        let finalMembership = try await store.projectMemberships()
        XCTAssertEqual(finalMembership[seed.repositoryID], project.id)
        XCTAssertNotNil(finalMembership[second.id]); XCTAssertNotEqual(finalMembership[second.id], project.id)
        let finalTarget = try await store.target(seed.targetID); XCTAssertEqual(finalTarget, originalTarget)
        let finalCheckpoint = try await store.checkpoint(seed.targetID); XCTAssertEqual(finalCheckpoint, originalCheckpoint)
        let afterRefs = try await sourceGit.text(["for-each-ref", "--format=%(refname) %(objectname)"]); XCTAssertEqual(afterRefs, beforeRefs)
        let afterConfig = try await sourceGit.checked(["config", "--local", "--null", "--list"]).stdout; XCTAssertEqual(afterConfig, beforeConfig)
        XCTAssertEqual(try Data(contentsOf: seed.source.appendingPathComponent(".git/index")), beforeIndex)
        let attachment = XCTAttachment(screenshot: restarted.screenshot()); attachment.name = "项目层级与独立仓库归属"; attachment.lifetime = .keepAlways; add(attachment)
    }

    func testCoAuthorMappingBulkFillAndRemovalMigrationFromDesktop() async throws {
        let seed = try await seed()
        defer { try? FileManager.default.removeItem(at: seed.root) }
        let opus = Identity(name: "Claude Opus 5.5", email: "noreply@anthropic.com")
        let teammate = Identity(name: "Teammate", email: "team@local.test")
        let source = GitClient(path: seed.source.path, runner: runner, managed: true)
        let originalHead = try await seedCoAuthorCommit([opus, teammate], file: "coauthor.txt", git: source, directory: seed.source)
        let beforeRefs = try await source.checked(["for-each-ref", "--format=%(refname) %(objectname)"]).stdout
        let beforeIndex = try Data(contentsOf: seed.source.appendingPathComponent(".git/index"))
        let beforeConfig = try await source.checked(["config", "--local", "--null", "--list"]).stdout
        let app = launch(seed); defer { app.terminate() }
        targetTab(in: app).click(); app.buttons["edit-target-\(seed.targetID.uuidString)"].click()
        selectCoAuthorMode("指定映射", identifier: "export-coauthor", in: app)
        XCTAssertTrue(waitForText(opus.name, in: app)); XCTAssertTrue(waitForText(opus.email, in: app))
        replaceEditorText("export-coauthor-bulk-name", with: "Published collaborator", in: app)
        replaceEditorText("export-coauthor-bulk-email", with: "", in: app)
        app.buttons["export-coauthor-fill"].click()
        let opusID = String(Codec.digest(Data(opus.display.utf8)).prefix(12))
        let teammateID = String(Codec.digest(Data(teammate.display.utf8)).prefix(12))
        replaceEditorText("export-coauthor-\(opusID)-name", with: "Published Opus", in: app)
        replaceEditorText("export-coauthor-\(teammateID)-email", with: "team@publish.test", in: app)
        selectCoAuthorMode("移除协作者", identifier: "import-coauthor", in: app)
        let editorAttachment = XCTAttachment(screenshot: app.screenshot()); editorAttachment.name = "Co-Author 发布映射、批量填充与独立导入移除"; editorAttachment.lifetime = .keepAlways; add(editorAttachment)
        guard waitForEnabled(app.buttons["save-target"]) else { XCTFail("目标保存未就绪"); return }
        app.buttons["save-target"].click(); waitForIdle(app)
        let store = try BridgeStore(path: seed.state.appendingPathComponent("state.sqlite").path)
        let current = try await store.target(seed.targetID)
        XCTAssertEqual(current.rules.coAuthors.apply(opus), Identity(name: "Published Opus", email: opus.email))
        XCTAssertEqual(current.rules.coAuthors.apply(teammate), Identity(name: "Published collaborator", email: "team@publish.test"))
        XCTAssertEqual(current.rules.importCoAuthors, .remove)
        app.buttons["prepare-group-\(seed.targetID.uuidString)"].click()
        XCTAssertTrue(app.buttons["execute-push"].waitForExistence(timeout: 30))
        XCTAssertTrue(waitForText("Published Opus", in: app)); XCTAssertTrue(waitForText("Co-Author 协作者", in: app))
        app.scrollViews["publish-preview-scroll"].scroll(byDeltaX: 0, deltaY: -430)
        let previewAttachment = XCTAttachment(screenshot: app.screenshot()); previewAttachment.name = "Co-Author 发布姓名邮箱实际前后预览"; previewAttachment.lifetime = .keepAlways; add(previewAttachment)
        app.buttons["execute-push"].click(); XCTAssertTrue(waitForText("已核验成功", in: app)); waitForIdle(app)
        let remote = GitClient(path: seed.remote.path, runner: runner, managed: true)
        let firstRemoteHead = try await remote.oid("HEAD")!
        let published = try await GitObjects.commit(firstRemoteHead, in: remote)
        XCTAssertEqual(published.coAuthors.identities, [Identity(name: "Published Opus", email: opus.email), Identity(name: "Published collaborator", email: "team@publish.test")])
        targetTab(in: app).click(); app.buttons["edit-target-\(seed.targetID.uuidString)"].click()
        selectCoAuthorMode("移除协作者", identifier: "export-coauthor", in: app)
        app.buttons["save-target"].click(); waitForIdle(app)
        app.buttons["prepare-group-\(seed.targetID.uuidString)"].click()
        XCTAssertTrue(app.buttons["execute-push"].waitForExistence(timeout: 30))
        XCTAssertTrue(waitForText("移除协作者署名", in: app)); XCTAssertTrue(waitForText("历史替换", in: app))
        XCTAssertFalse(app.buttons["execute-push"].isEnabled)
        let approve = app.checkBoxes["approve-migration"]
        for _ in 0..<7 {
            if approve.isHittable { break }
            app.scrollViews["publish-preview-scroll"].scroll(byDeltaX: 0, deltaY: -280)
        }
        XCTAssertTrue(approve.isHittable); approve.click()
        let removalAttachment = XCTAttachment(screenshot: app.screenshot()); removalAttachment.name = "移除已发布协作者需明确历史迁移确认"; removalAttachment.lifetime = .keepAlways; add(removalAttachment)
        app.buttons["execute-push"].click(); XCTAssertTrue(waitForText("已核验成功", in: app)); waitForIdle(app)
        let finalRemoteHead = try await remote.oid("HEAD")!
        let removed = try await GitObjects.commit(finalRemoteHead, in: remote)
        XCTAssertTrue(removed.coAuthors.entries.isEmpty); XCTAssertNotEqual(finalRemoteHead, firstRemoteHead)
        let original = try await GitObjects.commit(originalHead, in: source); XCTAssertEqual(original.coAuthors.identities, [opus, teammate])
        let afterRefs = try await source.checked(["for-each-ref", "--format=%(refname) %(objectname)"]).stdout
        let afterConfig = try await source.checked(["config", "--local", "--null", "--list"]).stdout
        XCTAssertEqual(afterRefs, beforeRefs); XCTAssertEqual(afterConfig, beforeConfig)
        XCTAssertEqual(try Data(contentsOf: seed.source.appendingPathComponent(".git/index")), beforeIndex)
    }

    func testRemoteCoAuthorCandidatesImportMappingRestartThenRemovalAndApply() async throws {
        let seed = try await seed()
        defer { try? FileManager.default.removeItem(at: seed.root) }
        let opus = Identity(name: "Claude Opus 5.5", email: "noreply@anthropic.com")
        let unknown = Identity(name: "Remote Teammate", email: "remote-team@example.test")
        let source = GitClient(path: seed.source.path, runner: runner, managed: true)
        let anchor = try await source.oid("HEAD")!
        let beforeIndex = try Data(contentsOf: seed.source.appendingPathComponent(".git/index"))
        let beforeConfig = try await source.checked(["config", "--local", "--null", "--list"]).stdout
        var app = launch(seed); defer { app.terminate() }
        app.buttons["prepare-push"].firstMatch.click(); XCTAssertTrue(app.buttons["execute-push"].waitForExistence(timeout: 30))
        app.buttons["execute-push"].click(); XCTAssertTrue(waitForText("已核验成功", in: app)); waitForIdle(app)
        let otherDirectory = seed.root.appendingPathComponent("另一电脑 Co-Author")
        let rootGit = GitClient(path: seed.root.path, runner: runner, managed: true)
        _ = try await rootGit.checked(["clone", "--no-local", "--", seed.remote.path, otherDirectory.path])
        let other = GitClient(path: otherDirectory.path, runner: runner, managed: true, environment: ["GIT_AUTHOR_NAME": "Remote author", "GIT_AUTHOR_EMAIL": "remote@example.test", "GIT_COMMITTER_NAME": "Remote builder", "GIT_COMMITTER_EMAIL": "builder@example.test"])
        let observed = try await seedCoAuthorCommit([opus, unknown], file: "incoming-coauthor.txt", git: other, directory: otherDirectory)
        _ = try await other.checked(["push", "--", seed.remote.path, "HEAD:refs/heads/main"])
        targetTab(in: app).click(); app.buttons["analyze-\(seed.targetID.uuidString)"].click()
        XCTAssertTrue(app.buttons["review-apply"].waitForExistence(timeout: 30)); waitForIdle(app)
        XCTAssertTrue(waitForText("协作者：Claude Opus 5.5", in: app))
        guard clickVisible(app.buttons["edit-import-\(seed.targetID.uuidString)"], in: app) else { return }
        selectCoAuthorMode("指定映射", identifier: "import-coauthor", in: app)
        XCTAssertTrue(waitForText(opus.email, in: app)); XCTAssertTrue(waitForText(unknown.email, in: app))
        replaceEditorText("import-coauthor-bulk-name", with: "", in: app)
        replaceEditorText("import-coauthor-bulk-email", with: "restored-co@local.test", in: app)
        app.buttons["import-coauthor-fill"].click()
        let opusID = String(Codec.digest(Data(opus.display.utf8)).prefix(12))
        replaceEditorText("import-coauthor-\(opusID)-name", with: "本机协作者", in: app)
        app.buttons["save-target"].click(); waitForIdle(app)
        XCTAssertTrue(waitForText("此预演已过期", in: app)); XCTAssertFalse(app.buttons["review-apply"].isEnabled)
        guard clickVisible(app.buttons["reanalyze-\(seed.targetID.uuidString)"], in: app) else { return }
        XCTAssertTrue(waitForEnabled(app.buttons["review-apply"])); waitForIdle(app)
        XCTAssertTrue(waitForText("restored-co@local.test", in: app)); XCTAssertTrue(waitForText("本机协作者", in: app))
        let beforeApplyHead = try await source.oid("HEAD"); XCTAssertEqual(beforeApplyHead, anchor)
        XCTAssertEqual(try Data(contentsOf: seed.source.appendingPathComponent(".git/index")), beforeIndex)
        app.scrollViews["sync-plans-scroll"].scroll(byDeltaX: 0, deltaY: -570)
        let attachment = XCTAttachment(screenshot: app.screenshot()); attachment.name = "远端 Co-Author 候选与拉回映射实际预览"; attachment.lifetime = .keepAlways; add(attachment)
        app.terminate(); app = launch(seed); app.radioButtons["拉回与合并"].click()
        XCTAssertTrue(waitForText("restored-co@local.test", in: app))
        guard clickVisible(app.buttons["review-apply"], in: app, scrollingUp: false) else { return }
        XCTAssertTrue(app.buttons["execute-apply"].waitForExistence(timeout: 10)); app.buttons["execute-apply"].click()
        XCTAssertTrue(waitForText("候选已应用", in: app)); app.windows.buttons["完成"].firstMatch.click(); waitForIdle(app)
        let importedHead = try await source.oid("HEAD")!
        let imported = try await GitObjects.commit(importedHead, in: source)
        XCTAssertEqual(imported.coAuthors.identities, [Identity(name: "本机协作者", email: "restored-co@local.test"), Identity(name: unknown.name, email: "restored-co@local.test")])
        XCTAssertEqual(imported.parents, [anchor])
        let remote = GitClient(path: seed.remote.path, runner: runner, managed: true)
        let remoteAfterMapping = try await remote.oid("HEAD"); XCTAssertEqual(remoteAfterMapping, observed)
        _ = try await seedCoAuthorCommit([opus], file: "remove-coauthor.txt", git: other, directory: otherDirectory)
        _ = try await other.checked(["push", "--", seed.remote.path, "HEAD:refs/heads/main"])
        guard clickVisible(app.buttons["edit-import-\(seed.targetID.uuidString)"], in: app) else { return }
        selectCoAuthorMode("移除协作者", identifier: "import-coauthor", in: app)
        app.buttons["save-target"].click(); waitForIdle(app)
        guard clickVisible(app.buttons["reanalyze-\(seed.targetID.uuidString)"], in: app) else { return }
        XCTAssertTrue(waitForEnabled(app.buttons["review-apply"])); waitForIdle(app)
        XCTAssertTrue(waitForText("移除协作者署名", in: app))
        guard clickVisible(app.buttons["review-apply"], in: app, scrollingUp: false) else { return }
        XCTAssertTrue(app.buttons["execute-apply"].waitForExistence(timeout: 10)); app.buttons["execute-apply"].click()
        XCTAssertTrue(waitForText("候选已应用", in: app)); app.windows.buttons["完成"].firstMatch.click(); waitForIdle(app)
        let finalHead = try await source.oid("HEAD")!
        let removed = try await GitObjects.commit(finalHead, in: source)
        XCTAssertTrue(removed.coAuthors.entries.isEmpty); XCTAssertEqual(removed.parents, [importedHead])
        let preserved = try await GitObjects.commit(importedHead, in: source); XCTAssertEqual(preserved.coAuthors.identities, imported.coAuthors.identities)
        let afterConfig = try await source.checked(["config", "--local", "--null", "--list"]).stdout; XCTAssertEqual(afterConfig, beforeConfig)
    }

    func testNewEpochAfterSourceReplacementShowsRecoveryGuidanceAndDisablesPush() async throws {
        let seed = try await seed()
        defer { try? FileManager.default.removeItem(at: seed.root) }
        let engine = try BridgeEngine(root: seed.state, gitExecutable: gitPath)
        let initial = try await engine.preparePublish(repositoryIDs: [seed.repositoryID], targetIDs: [seed.targetID])
        let initialTasks = try await engine.executePublish(initial)
        XCTAssertEqual(initialTasks.first?.state, .succeeded)
        let replacement = seed.root.appendingPathComponent("旧历史克隆")
        let other = seed.root.appendingPathComponent("协作者克隆")
        let git = GitClient(path: seed.root.path, runner: runner, managed: true)
        _ = try await git.checked(["clone", "--no-local", "--no-hardlinks", "--", seed.source.path, replacement.path])
        _ = try await git.checked(["clone", "--no-local", "--", seed.remote.path, other.path])
        let collaborator = GitClient(path: other.path, runner: runner, managed: true, environment: ["GIT_AUTHOR_NAME": "Remote Author", "GIT_AUTHOR_EMAIL": "remote@test.invalid", "GIT_COMMITTER_NAME": "Remote Committer", "GIT_COMMITTER_EMAIL": "remote-c@test.invalid"])
        _ = try await seedCoAuthorCommit([Identity(name: "Claude Opus 5.5", email: "noreply@anthropic.com")], file: "远端.txt", git: collaborator, directory: other)
        _ = try await collaborator.checked(["push", "--", seed.remote.path, "HEAD:refs/heads/main"])
        let sync = try await engine.analyzeSync(targetID: seed.targetID)
        let applied = try await engine.applySync(planID: sync.id)
        XCTAssertEqual(applied.task.state, .succeeded)
        let checkpoint = try await engine.store.checkpoint(seed.targetID)
        var target = try await engine.store.target(seed.targetID)
        target.rules.coAuthors = .remove; target.rules.importCoAuthors = .remove
        let current = try await engine.saveTarget(target)
        try await engine.shutdown()
        try FileManager.default.moveItem(at: seed.source, to: seed.root.appendingPathComponent("应用后的源工作区"))
        try FileManager.default.moveItem(at: replacement, to: seed.source)
        let source = GitClient(path: seed.source.path, runner: runner, managed: true)
        let sourceHasBaseline = try await source.oid(try XCTUnwrap(checkpoint).localHeadAtSync)
        XCTAssertNil(sourceHasBaseline)
        let beforeRefs = try await source.checked(["for-each-ref", "--format=%(refname) %(objectname)"]).stdout
        let beforeConfig = try await source.checked(["config", "--local", "--null", "--list"]).stdout
        let beforeIndex = try Data(contentsOf: seed.source.appendingPathComponent(".git/index"))
        let remote = GitClient(path: seed.remote.path, runner: runner, managed: true)
        let beforeRemote = try await remote.oid("refs/heads/main")
        let app = launch(seed); defer { app.terminate() }
        targetTab(in: app).click()
        app.buttons["prepare-group-\(seed.targetID.uuidString)"].click()
        XCTAssertTrue(app.buttons["execute-push"].waitForExistence(timeout: 30))
        XCTAssertTrue(waitForText("源分支已不再包含上次同步后的本机历史", in: app))
        XCTAssertTrue(waitForText("任务与恢复", in: app))
        XCTAssertFalse(app.buttons["execute-push"].isEnabled)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Git 退出 128")).firstMatch.exists)
        let attachment = XCTAttachment(screenshot: app.screenshot()); attachment.name = "源历史变化在发布预览中给出恢复说明并禁止 Push"; attachment.lifetime = .keepAlways; add(attachment)
        let store = try BridgeStore(path: seed.state.appendingPathComponent("state.sqlite").path)
        let afterCheckpoint = try await store.checkpoint(seed.targetID)
        let newMaps = try await store.mappings(epochID: current.epochID)
        let afterRefs = try await source.checked(["for-each-ref", "--format=%(refname) %(objectname)"]).stdout
        let afterConfig = try await source.checked(["config", "--local", "--null", "--list"]).stdout
        let afterRemote = try await remote.oid("refs/heads/main")
        XCTAssertEqual(afterCheckpoint, checkpoint); XCTAssertTrue(newMaps.isEmpty)
        XCTAssertEqual(afterRefs, beforeRefs); XCTAssertEqual(afterConfig, beforeConfig)
        XCTAssertEqual(try Data(contentsOf: seed.source.appendingPathComponent(".git/index")), beforeIndex)
        XCTAssertEqual(afterRemote, beforeRemote)
        app.buttons["取消"].click()
        let direct = app.buttons["prepare-replacement-group-\(seed.targetID.uuidString)"]
        XCTAssertTrue(waitForEnabled(direct)); direct.click()
        XCTAssertTrue(waitForText("远端文件将如何变化", in: app))
        XCTAssertFalse(app.buttons["execute-push"].isEnabled)
        let cancelAttachment = XCTAttachment(screenshot: app.screenshot()); cancelAttachment.name = "现有目标的独立覆盖预览与取消"; cancelAttachment.lifetime = .keepAlways; add(cancelAttachment)
        app.buttons["取消"].click(); waitForIdle(app)
        let cancelledTarget = try await store.target(seed.targetID)
        let cancelledCheckpoint = try await store.checkpoint(seed.targetID)
        let cancelledRemote = try await remote.oid("refs/heads/main")
        let cancelledRefs = try await source.checked(["for-each-ref", "--format=%(refname) %(objectname)"]).stdout
        XCTAssertEqual(cancelledTarget, current); XCTAssertEqual(cancelledCheckpoint, checkpoint)
        XCTAssertEqual(cancelledRemote, beforeRemote); XCTAssertEqual(cancelledRefs, beforeRefs)
    }

    func testDirtyWorkspaceBlocksUIBatchBeforeRemoteWrite() async throws {
        let seed = try await seed()
        defer { try? FileManager.default.removeItem(at: seed.root) }
        try FileSystem.write(Data("dirty\n".utf8), to: seed.source.appendingPathComponent("未提交.txt"))
        let app = launch(seed); defer { app.terminate() }
        app.buttons["prepare-push"].firstMatch.click()
        XCTAssertTrue(waitForText("操作未完成", in: app, timeout: 20))
        XCTAssertTrue(waitForText("untracked", in: app, timeout: 20))
        XCTAssertFalse(app.buttons["execute-push"].exists)
        let oid = try await GitClient(path: seed.remote.path, runner: runner, managed: true).oid("refs/heads/main"); XCTAssertNil(oid)
    }

    @discardableResult
    func clickStorageElement(_ element: XCUIElement, in app: XCUIApplication, backupRow: Bool = false) -> Bool {
        guard element.waitForExistence(timeout: 20) else { XCTFail("空间管理操作入口没有出现"); return false }
        let outer = app.scrollViews["storage-management-scroll"]
        for _ in 0..<12 {
            let frame = element.frame, viewport = outer.frame
            if element.isHittable && frame.minY >= viewport.minY + 6 && frame.maxY <= viewport.maxY - 6 { element.click(); return true }
            if backupRow {
                let inner = app.scrollViews["recovery-backup-list"]
                let innerFrame = inner.frame
                if innerFrame.minY >= viewport.minY, innerFrame.maxY <= viewport.maxY {
                    inner.scroll(byDeltaX: 0, deltaY: frame.minY < innerFrame.minY ? 150 : -150)
                    continue
                }
            }
            outer.scroll(byDeltaX: 0, deltaY: frame.minY < viewport.minY ? 220 : -220)
        }
        XCTFail("滚动后空间管理入口仍无法点击：\(element.identifier)")
        return false
    }

    func openStorageManagement(in app: XCUIApplication) {
        let settings = app.buttons["设置与恢复"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 15)); settings.click()
        let open = app.buttons["open-storage-management"]
        XCTAssertTrue(open.waitForExistence(timeout: 15)); open.click()
        XCTAssertTrue(waitForText("应用状态总计", in: app))
    }

    func testStoragePreviewPinCleanupCompactionAndRestartKeepGitHistory() async throws {
        let seed = try await seed(); defer { try? FileManager.default.removeItem(at: seed.root) }
        let engine = try BridgeEngine(root: seed.state, gitExecutable: gitPath); try await engine.startup()
        let target = try await engine.store.target(seed.targetID)
        let initial = try await engine.preparePublish(repositoryIDs: [seed.repositoryID], targetIDs: [target.id])
        let initialTasks = try await engine.executePublish(initial); XCTAssertEqual(initialTasks.first?.state, .succeeded)
        let other = seed.root.appendingPathComponent("另一电脑")
        let rootGit = GitClient(path: seed.root.path, runner: runner, managed: true)
        _ = try await rootGit.checked(["clone", "--no-local", "--", seed.remote.path, other.path])
        let collaborator = GitClient(path: other.path, runner: runner, managed: true, environment: ["GIT_AUTHOR_NAME": "Remote", "GIT_AUTHOR_EMAIL": "r@remote.test", "GIT_COMMITTER_NAME": "Remote", "GIT_COMMITTER_EMAIL": "r@remote.test"])
        var recoveries: [RecoveryRecord] = []
        for index in 0..<4 {
            try FileSystem.write(Data("remote \(index)\n".utf8), to: other.appendingPathComponent("new-\(index).txt"))
            _ = try await collaborator.checked(["add", "--", "new-\(index).txt"])
            _ = try await collaborator.checked(["commit", "--no-gpg-sign", "-m", "remote \(index)"])
            _ = try await collaborator.checked(["push", "--", seed.remote.path, "HEAD:refs/heads/main"])
            let plan = try await engine.analyzeSync(targetID: target.id)
            let result = try await engine.applySync(planID: plan.id); XCTAssertEqual(result.task.state, .succeeded)
            recoveries.append(result.recovery)
        }
        let checkpoint = try await engine.store.checkpoint(target.id)
        let maps = try await engine.store.mappings(epochID: target.epochID)
        try await engine.shutdown()
        let source = GitClient(path: seed.source.path, runner: runner, managed: true)
        let beforeRefs = try await source.checked(["for-each-ref"]).stdout
        let beforeConfig = try await source.checked(["config", "--local", "--null", "--list"]).stdout
        let beforeIndex = try Data(contentsOf: seed.source.appendingPathComponent(".git/index"))
        let app = launch(seed); defer { app.terminate() }
        openStorageManagement(in: app)
        XCTAssertTrue(waitForText("最近 3 份成功应用", in: app))
        let oldestPin = app.checkBoxes["pin-backup-\(recoveries[0].id.uuidString)"]
        XCTAssertTrue(clickStorageElement(oldestPin, in: app, backupRow: true)); waitForIdle(app)
        XCTAssertTrue(waitForText("手动固定，长期保留", in: app))
        XCTAssertTrue(clickStorageElement(app.buttons["prepare-storage-cleanup"], in: app)); waitForIdle(app)
        XCTAssertTrue(waitForText("没有符合当前保留策略", in: app))
        XCTAssertTrue(clickStorageElement(oldestPin, in: app, backupRow: true)); waitForIdle(app)
        XCTAssertTrue(clickStorageElement(app.buttons["prepare-storage-cleanup"], in: app)); waitForIdle(app)
        XCTAssertTrue(app.buttons["execute-storage-cleanup"].waitForExistence(timeout: 20))
        let preview = XCTAttachment(screenshot: app.screenshot()); preview.name = "空间清理预览与恢复能力说明"; preview.lifetime = .keepAlways; add(preview)
        XCTAssertTrue(clickStorageElement(app.buttons["execute-storage-cleanup"], in: app)); waitForIdle(app)
        XCTAssertTrue(waitForText("清理完成", in: app))
        XCTAssertFalse(FileManager.default.fileExists(atPath: seed.state.appendingPathComponent(recoveries[0].bundle).path))
        for record in recoveries.dropFirst() { XCTAssertTrue(FileManager.default.fileExists(atPath: seed.state.appendingPathComponent(record.bundle).path)) }
        XCTAssertTrue(clickStorageElement(app.buttons["prepare-storage-compaction"], in: app)); waitForIdle(app)
        XCTAssertTrue(clickStorageElement(app.buttons["execute-storage-compaction"], in: app)); waitForIdle(app)
        XCTAssertTrue(waitForText("压缩完成", in: app))
        let result = XCTAttachment(screenshot: app.screenshot()); result.name = "空间管理完成与保留记录"; result.lifetime = .keepAlways; add(result)
        app.terminate()
        let restart = launch(seed); defer { restart.terminate() }
        openStorageManagement(in: restart)
        XCTAssertTrue(waitForText("已按保留策略释放", in: restart))
        let store = try BridgeStore(path: seed.state.appendingPathComponent("state.sqlite").path)
        let afterCheckpoint = try await store.checkpoint(target.id), afterMaps = try await store.mappings(epochID: target.epochID)
        XCTAssertEqual(afterCheckpoint, checkpoint); XCTAssertEqual(afterMaps, maps)
        let afterRefs = try await source.checked(["for-each-ref"]).stdout, afterConfig = try await source.checked(["config", "--local", "--null", "--list"]).stdout
        XCTAssertEqual(beforeRefs, afterRefs); XCTAssertEqual(beforeConfig, afterConfig); XCTAssertEqual(beforeIndex, try Data(contentsOf: seed.source.appendingPathComponent(".git/index")))
    }

    func testHistoryReplacementSuccessShowsOtherComputerCommandAfterRestart() async throws {
        let seed = try await seed(); defer { try? FileManager.default.removeItem(at: seed.root) }
        let engine = try BridgeEngine(root: seed.state, gitExecutable: gitPath); try await engine.startup()
        let original = try await engine.store.target(seed.targetID)
        let first = try await engine.preparePublish(repositoryIDs: [seed.repositoryID], targetIDs: [original.id])
        let firstTasks = try await engine.executePublish(first); XCTAssertEqual(firstTasks.first?.state, .succeeded)
        let oldCheckpoint = try await engine.store.checkpoint(original.id)
        let oldMaps = try await engine.store.mappings(epochID: original.epochID)
        let source = GitClient(path: seed.source.path, runner: runner, managed: true, environment: ["GIT_AUTHOR_NAME": "Rewritten Local", "GIT_AUTHOR_EMAIL": "rw@local.test", "GIT_COMMITTER_NAME": "Local C", "GIT_COMMITTER_EMAIL": "c@local.test"])
        _ = try await source.checked(["commit", "--amend", "--no-gpg-sign", "-m", "rewritten local history"])
        let before = try await source.checked(["for-each-ref"]).stdout
        let beforeIndex = try Data(contentsOf: seed.source.appendingPathComponent(".git/index"))
        try await engine.shutdown()
        let app = launch(seed); defer { app.terminate() }
        targetTab(in: app).click(); app.buttons["prepare-group-\(original.id.uuidString)"].click()
        XCTAssertTrue(app.buttons["execute-push"].waitForExistence(timeout: 30))
        XCTAssertTrue(waitForText("源分支已不再包含上次同步后的本机历史", in: app))
        XCTAssertFalse(app.buttons["execute-push"].isEnabled)
        let replace = app.buttons["replace-failed-target-\(original.id.uuidString)"]
        XCTAssertTrue(waitForEnabled(replace)); replace.click()
        XCTAssertTrue(waitForText("远端文件将如何变化", in: app))
        XCTAssertFalse(app.buttons["execute-push"].isEnabled)
        waitForIdle(app)
        app.buttons["重新生成计划"].click()
        XCTAssertTrue(waitForText("远端文件将如何变化", in: app))
        XCTAssertFalse(app.buttons["execute-push"].isEnabled)
        let approve = app.checkBoxes["approve-migration"]
        for _ in 0..<12 { if approve.isHittable { break }; app.scrollViews["publish-preview-scroll"].scroll(byDeltaX: 0, deltaY: -250) }
        XCTAssertTrue(approve.isHittable); approve.click(); app.buttons["execute-push"].click()
        XCTAssertTrue(waitForText("已核验成功", in: app)); waitForIdle(app)
        XCTAssertTrue(app.staticTexts["remote-refresh-hint"].waitForExistence(timeout: 20))
        let command = app.staticTexts["remote-refresh-command"]
        XCTAssertTrue(command.waitForExistence(timeout: 20))
        XCTAssertEqual(command.value as? String, RemoteRefreshGuidance(target: original).command)
        XCTAssertTrue(app.buttons["copy-remote-refresh"].exists)
        XCTAssertTrue(waitForText("也可能覆盖挡路的未跟踪文件", in: app))
        let attachment = XCTAttachment(screenshot: app.screenshot()); attachment.name = "同一目标从历史拦截进入覆盖预览并发布成功"; attachment.lifetime = .keepAlways; add(attachment)
        let store = try BridgeStore(path: seed.state.appendingPathComponent("state.sqlite").path)
        let checkpoint = try await store.checkpoint(original.id)
        let currentTarget = try await store.target(original.id)
        let preservedMaps = try await store.mappings(epochID: original.epochID)
        let plans = try await store.plans(PublishPlan.self, kind: "publish")
        let remote = try await GitClient(path: seed.remote.path, runner: runner, managed: true).oid("refs/heads/main")
        XCTAssertEqual(remote, checkpoint?.remoteHead)
        XCTAssertNotEqual(currentTarget.epochID, original.epochID)
        XCTAssertEqual(currentTarget.id, original.id)
        XCTAssertEqual(checkpoint?.epochID, currentTarget.epochID)
        XCTAssertEqual(preservedMaps, oldMaps)
        XCTAssertTrue(plans.contains { $0.target.epochID == currentTarget.epochID && $0.expectedCheckpoint == oldCheckpoint && $0.historyReplacement != nil })
        let after = try await source.checked(["for-each-ref"]).stdout; XCTAssertEqual(before, after); XCTAssertEqual(beforeIndex, try Data(contentsOf: seed.source.appendingPathComponent(".git/index")))
        app.terminate()
        let restart = launch(seed); defer { restart.terminate() }
        let tasks = restart.radioButtons["任务与恢复"].exists ? restart.radioButtons["任务与恢复"] : restart.buttons["任务与恢复"]
        tasks.click()
        XCTAssertTrue(restart.staticTexts["remote-refresh-command"].waitForExistence(timeout: 20))
        XCTAssertEqual(restart.staticTexts["remote-refresh-command"].value as? String, RemoteRefreshGuidance(target: original).command)
    }

    func testHistoryScanShowsProgressKeepsNavigationResponsiveAndCancels() async throws {
        let seed = try await seed()
        defer { try? FileManager.default.removeItem(at: seed.root) }
        let app = launch(seed)
        defer { app.terminate() }
        let source = GitClient(path: seed.source.path, runner: runner, managed: true,
                               environment: ["GIT_AUTHOR_NAME": "Local Author", "GIT_AUTHOR_EMAIL": "a@local.test", "GIT_COMMITTER_NAME": "Local Committer", "GIT_COMMITTER_EMAIL": "c@local.test"])
        let initial = try await source.oid("HEAD")!
        var stream = Data()
        for commit in 1...24_000 {
            let message = "history change \(commit)\n"
            let content = "revision \(commit)\n"
            stream.append(Data("commit refs/heads/main\nmark :\(commit)\nauthor Local Author <a@local.test> \(1700000000 + commit) +0800\ncommitter Local Committer <c@local.test> \(1700000000 + commit) +0800\ndata \(message.utf8.count)\n\(message)from \(commit == 1 ? initial : ":\(commit - 1)")\nM 100644 inline history-\(commit % 24).txt\ndata \(content.utf8.count)\n\(content)\n".utf8))
        }
        _ = try await source.checked(["fast-import", "--quiet"], input: stream)
        _ = try await source.checked(["read-tree", "--reset", "-u", "HEAD"])
        let head = try await source.oid("HEAD")
        let index = try Data(contentsOf: seed.source.appendingPathComponent(".git/index"))
        let config = try await source.checked(["config", "--local", "--null", "--list"]).stdout
        app.buttons["check-batch"].firstMatch.click()
        XCTAssertTrue(waitForText("历史", in: app))
        XCTAssertTrue(app.staticTexts["task-stage"].firstMatch.exists)
        XCTAssertTrue(app.descendants(matching: .any)["task-elapsed"].firstMatch.exists)
        let scanning = XCTAttachment(screenshot: app.screenshot())
        scanning.name = "真实大历史扫描的阶段与用时"; scanning.lifetime = .keepAlways; add(scanning)
        app.buttons["active-task-history"].firstMatch.click()
        XCTAssertTrue(app.staticTexts["持久任务 / 逐目标 checkpoint"].firstMatch.waitForExistence(timeout: 3))
        let started = ContinuousClock.now
        app.buttons["cancel-task"].firstMatch.click()
        waitForIdle(app)
        XCTAssertLessThan(started.duration(to: .now), .seconds(10))
        XCTAssertTrue(waitForText("已取消", in: app))
        let afterHead = try await source.oid("HEAD")
        let afterConfig = try await source.checked(["config", "--local", "--null", "--list"]).stdout
        XCTAssertEqual(head, afterHead)
        XCTAssertEqual(index, try Data(contentsOf: seed.source.appendingPathComponent(".git/index")))
        XCTAssertEqual(config, afterConfig)
        XCTAssertEqual(try String(contentsOf: seed.source.appendingPathComponent("history-0.txt"), encoding: .utf8), "revision 24000\n")
        let remoteHead = try await GitClient(path: seed.remote.path, runner: runner, managed: true).oid("refs/heads/main")
        XCTAssertNil(remoteHead)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "历史检查取消后仍可浏览任务"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testCollaboratorNewRemoteBranchDiscoveredPreviewedCreatedLocallyAndRepublished() async throws {
        let seed = try await seed()
        defer { try? FileManager.default.removeItem(at: seed.root) }
        let sourceGit = GitClient(path: seed.source.path, runner: runner, managed: true)
        let app = launch(seed)
        defer { app.terminate() }

        // Step 1: Computer A publishes initial main
        app.buttons["prepare-push"].firstMatch.click()
        XCTAssertTrue(app.buttons["execute-push"].waitForExistence(timeout: 30))
        app.buttons["execute-push"].click()
        XCTAssertTrue(waitForText("已核验成功", in: app))
        waitForIdle(app)

        // Step 2: Computer B clones remote, creates new branch feature/from-b, pushes all branches
        let otherDir = seed.root.appendingPathComponent("电脑B克隆")
        let rootGit = GitClient(path: seed.root.path, runner: runner, managed: true)
        _ = try await rootGit.checked(["clone", "--no-local", "--", seed.remote.path, otherDir.path])
        let otherGit = GitClient(
            path: otherDir.path,
            runner: runner,
            managed: true,
            environment: ["GIT_AUTHOR_NAME": "Computer B", "GIT_AUTHOR_EMAIL": "b@remote.test", "GIT_COMMITTER_NAME": "Computer B", "GIT_COMMITTER_EMAIL": "b@remote.test"]
        )
        _ = try await otherGit.checked(["switch", "-c", "feature/from-b"])
        try FileSystem.write(Data("new branch on B\n".utf8), to: otherDir.appendingPathComponent("from-b.txt"))
        _ = try await otherGit.checked(["add", "from-b.txt"])
        _ = try await otherGit.checked(["commit", "--no-gpg-sign", "-m", "commit on new branch"])
        _ = try await otherGit.checked(["push", "--all", "--", seed.remote.path])

        // Step 3: Computer A scans remote branches from Targets page, pulls & creates local branch
        targetTab(in: app).click()
        let discover = app.buttons["discover-branches-\(seed.targetID.uuidString)"]
        XCTAssertTrue(discover.waitForExistence(timeout: 10))
        discover.click()
        waitForIdle(app)

        let pullNewBranch = app.buttons["pull-remote-branch-feature/from-b"]
        XCTAssertTrue(pullNewBranch.waitForExistence(timeout: 15))
        pullNewBranch.click()

        let reviewApply = app.buttons["review-apply"]
        XCTAssertTrue(reviewApply.waitForExistence(timeout: 30))
        waitForIdle(app)
        XCTAssertTrue(waitForText("可创建本机新分支", in: app))
        XCTAssertTrue(waitForText("from-b.txt", in: app))

        reviewApply.click()
        let executeApply = app.buttons["execute-apply"]
        XCTAssertTrue(executeApply.waitForExistence(timeout: 10))
        executeApply.click()
        XCTAssertTrue(waitForText("候选已应用", in: app))
        app.windows.buttons["完成"].firstMatch.click()
        waitForIdle(app)

        let createdBranchOID = try await sourceGit.oid("refs/heads/feature/from-b")
        XCTAssertNotNil(createdBranchOID)
    }
}

private enum WorkspaceTabLabel { static let targets = "发布目标与 SSH" }
