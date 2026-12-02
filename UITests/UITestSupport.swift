import XCTest
import Foundation
import GitBridgeCore

let localAuthor = Identity(name: "Local Author", email: "a@local.test")
let localCommitter = Identity(name: "Local Committer", email: "c@local.test")
let peerAuthor = Identity(name: "B Person", email: "b@peer.test")

/// Temporary source repositories, bare peer remotes under `bRoot`, and an isolated app state directory.
struct UIWorkspace: Sendable {
    var root: URL
    var state: URL
    var bRoot: URL
    var sources: [String: URL]
    var gitPath: String
    func source(_ name: String) -> URL { sources[name]! }
    func bRemote(_ name: String) -> URL { bRoot.appendingPathComponent("\(name).git") }
    var template: String { bRoot.path + "/{repoName}.git" }
}

@MainActor
class BridgeUITestCase: XCTestCase {
    override func setUp() { super.setUp(); continueAfterFailure = false }

    // XCTest's macOS runner is sandboxed. Call the selected developer directory's
    // Git directly instead of /usr/bin/git, whose xcrun wrapper rejects a sandbox.
    var gitPath: String { ProcessInfo.processInfo.environment["GIB_UI_GIT_PATH"] ?? "/usr/bin/git" }
    var runner: GitRunner { GitRunner(executable: gitPath) }
    private var localEnvironment: [String: String] {
        ["GIT_AUTHOR_NAME": localAuthor.name, "GIT_AUTHOR_EMAIL": localAuthor.email, "GIT_COMMITTER_NAME": localCommitter.name, "GIT_COMMITTER_EMAIL": localCommitter.email]
    }
    private var peerEnvironment: [String: String] {
        ["GIT_AUTHOR_NAME": peerAuthor.name, "GIT_AUTHOR_EMAIL": peerAuthor.email, "GIT_COMMITTER_NAME": peerAuthor.name, "GIT_COMMITTER_EMAIL": peerAuthor.email]
    }
    func git(_ directory: URL, peer: Bool = false) -> GitClient {
        GitClient(path: directory.path, runner: runner, managed: true, environment: peer ? peerEnvironment : localEnvironment)
    }

    // MARK: Seeding through the engine (the app is not running yet)

    func makeWorkspace(_ names: [String], branches: [String] = []) async throws -> UIWorkspace {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("GitBridge UI 中文-\(UUID().uuidString)")
        let bRoot = root.appendingPathComponent("B"), state = root.appendingPathComponent("state")
        try FileSystem.directory(bRoot)
        var sources: [String: URL] = [:]
        for name in names {
            let source = root.appendingPathComponent(name)
            _ = try await git(root).checked(["init", "-b", "main", source.path])
            _ = try await git(root).checked(["init", "--bare", "-b", "main", bRoot.appendingPathComponent("\(name).git").path])
            let repository = git(source)
            for (key, value) in [("user.name", localCommitter.name), ("user.email", localCommitter.email), ("author.name", localAuthor.name),
                                 ("author.email", localAuthor.email), ("committer.name", localCommitter.name), ("committer.email", localCommitter.email)] {
                _ = try await repository.checked(["config", key, value])
            }
            try FileSystem.write(Data("base\n".utf8), to: source.appendingPathComponent("base.txt"))
            _ = try await repository.checked(["add", "base.txt"])
            _ = try await repository.checked(["commit", "--no-gpg-sign", "-m", "initial"])
            for branch in branches { _ = try await repository.checked(["branch", branch]) }
            sources[name] = source
        }
        let workspace = UIWorkspace(root: root, state: state, bRoot: bRoot, sources: sources, gitPath: gitPath)
        try await withEngine(workspace) { engine in
            for name in names { _ = try await engine.addRepository(path: sources[name]!.path) }
        }
        return workspace
    }

    func withEngine<T>(_ workspace: UIWorkspace, _ body: (BridgeEngine) async throws -> T) async throws -> T {
        let engine = try BridgeEngine(root: workspace.state, gitExecutable: gitPath)
        do {
            let value = try await body(engine)
            try await engine.shutdown()
            return value
        } catch {
            try? await engine.shutdown()
            throw error
        }
    }

    func repositoryID(_ engine: BridgeEngine, _ name: String) async throws -> UUID {
        let all = try await engine.store.repositories()
        return try XCTUnwrap(all.first { $0.name == name }, "没有仓库 \(name)").id
    }

    @discardableResult
    func seedProject(_ workspace: UIWorkspace, name: String, repositories: [String]) async throws -> UUID {
        try await withEngine(workspace) { engine in
            var ids: Set<UUID> = []
            for repository in repositories { ids.insert(try await repositoryID(engine, repository)) }
            return try await engine.saveProject(ProjectRecord(name: name), repositoryIDs: ids).id
        }
    }

    @discardableResult
    func seedPeer(_ workspace: UIWorkspace, name: String = "B 电脑") async throws -> UUID {
        try await withEngine(workspace) { engine in
            try await engine.savePeer(PeerProfile(name: name, initial: HandoffSettings(author: peerAuthor, urlTemplate: workspace.template))).id
        }
    }

    /// Saves the scope's handoff settings with every repository on its current branch; publishes when asked.
    func seedHandoff(_ workspace: UIWorkspace, project: UUID, peer: UUID, publish: Bool = true) async throws {
        try await withEngine(workspace) { engine in
            let scope = HandoffScope.project(project)
            let defaults = try await engine.handoffDefaults(scope: scope, peerID: peer)
            var drafts: [HandoffRepositoryDraft] = []
            for repository in try await engine.repositories(in: scope) { drafts.append(try await engine.handoffDraft(repositoryID: repository.id, peerID: peer)) }
            _ = try await engine.saveHandoff(scope: scope, peerID: peer, defaults: defaults, repositories: drafts)
            guard publish else { return }
            let send = try await engine.prepareSend(scope: scope, peerID: peer)
            let batch = try XCTUnwrap(send.publish, "\(send.blocked)")
            let tasks = try await engine.executePublish(batch)
            XCTAssertTrue(tasks.allSatisfy { $0.state == .succeeded }, "\(tasks.map(\.detail))")
        }
    }

    /// A commit made on the other computer and pushed to the peer remote.
    @discardableResult
    func collaboratorCommit(_ workspace: UIWorkspace, _ repository: String, branch: String = "main", file: String, content: String) async throws -> String {
        let directory = workspace.root.appendingPathComponent("B 克隆 \(UUID().uuidString)")
        _ = try await git(workspace.root, peer: true).checked(["clone", "--no-local", "--", workspace.bRemote(repository).path, directory.path])
        let clone = git(directory, peer: true)
        let exists = try await clone.run(["rev-parse", "--verify", "--quiet", "refs/remotes/origin/\(branch)"]).exitCode == 0
        _ = try await clone.checked(exists ? ["switch", branch] : ["switch", "-c", branch])
        try FileSystem.write(Data(content.utf8), to: directory.appendingPathComponent(file))
        _ = try await clone.checked(["add", "--", file])
        _ = try await clone.checked(["commit", "--no-gpg-sign", "-m", "B: \(file)"])
        _ = try await clone.checked(["push", "--", workspace.bRemote(repository).path, "HEAD:refs/heads/\(branch)"])
        return try await clone.oid("HEAD")!
    }

    @discardableResult
    func localCommit(_ workspace: UIWorkspace, _ repository: String, file: String, content: String) async throws -> String {
        let directory = workspace.source(repository), source = git(directory)
        try FileSystem.write(Data(content.utf8), to: directory.appendingPathComponent(file))
        _ = try await source.checked(["add", "--", file])
        _ = try await source.checked(["commit", "--no-gpg-sign", "-m", "本机：\(file)"])
        return try await source.oid("HEAD")!
    }

    /// Refs, HEAD, index bytes, local config and working-tree state of a source repository.
    func sourceFingerprint(_ directory: URL) async throws -> String {
        let index = try Data(contentsOf: directory.appendingPathComponent(".git/index")).base64EncodedString()
        let source = git(directory)
        let refs = try await source.text(["for-each-ref", "--format=%(refname) %(objectname)"])
        let head = try await source.run(["symbolic-ref", "-q", "HEAD"]).text
        let config = try await source.checked(["config", "--local", "--null", "--list"]).text
        let status = try await source.checked(["status", "--porcelain=v2", "-z", "--untracked-files=all"]).text
        return [index, refs, head, config, status].joined(separator: "\n--\n")
    }

    // MARK: Driving the app

    func launch(_ workspace: UIWorkspace) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["GIB_DATA_ROOT"] = workspace.state.path
        app.launchEnvironment["GIB_GIT_PATH"] = workspace.gitPath
        app.launch()
        XCTAssertTrue(element("sidebar", in: app).waitForExistence(timeout: 30), "主窗口没有出现")
        waitIdle(app)
        return app
    }

    func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    func button(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        let byIdentifier = app.buttons.matching(identifier: identifier).firstMatch
        return byIdentifier.exists ? byIdentifier : element(identifier, in: app)
    }

    func waitIdle(_ app: XCUIApplication, timeout: TimeInterval = 60) {
        let busy = element("busy-indicator", in: app)
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: busy)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: timeout), .completed, "操作没有结束")
    }

    func waitEnabled(_ element: XCUIElement, timeout: TimeInterval = 60) -> Bool {
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND isEnabled == true"), object: element)
        return XCTWaiter.wait(for: [enabled], timeout: timeout) == .completed
    }

    func waitForText(_ text: String, in app: XCUIApplication, timeout: TimeInterval = 40) -> Bool {
        // debugDescription truncates long Text values; query the full label and value first.
        let predicate = NSPredicate { object, _ in
            guard let application = object as? XCUIApplication else { return false }
            let label = application.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
            // Splitters and progress indicators carry numeric values; CONTAINS on a number throws inside the app and stalls
            // the query for 60 s, so values are only matched on text elements.
            let value = [application.staticTexts, application.textViews, application.textFields].contains { query in
                query.matching(NSPredicate(format: "value CONTAINS %@", text)).firstMatch.exists
            }
            return label.exists || value || application.debugDescription.contains(text)
        }
        let found = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: app)], timeout: timeout) == .completed
        if !found {
            let attachment = XCTAttachment(string: app.debugDescription)
            attachment.name = "缺少界面文本：\(text)"; attachment.lifetime = .keepAlways; add(attachment)
        }
        return found
    }

    func replaceText(_ field: XCUIElement, with value: String) {
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText(value)
    }

    func screenshot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
}
