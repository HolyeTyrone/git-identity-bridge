import XCTest
@testable import GitBridgeCore

final class ObjectSecurityTests: XCTestCase, @unchecked Sendable {
    func testHTTPSCredentialHelperShellCommandsAreRefusedBeforeNetwork() async throws {
        let f = try await GitFixture.make()
        var target = try await f.target(); target.url = "https://example.invalid/repository.git"
        let marker = f.root.appendingPathComponent("helper-executed")
        func configure(_ helper: String) async throws {
            _ = try await f.git(f.source).run(["config", "--local", "--unset-all", "credential.helper"])
            _ = try await f.git(f.source).checked(["config", "--local", "--add", "credential.helper", ""])
            _ = try await f.git(f.source).checked(["config", "--local", "--add", "credential.helper", helper])
        }
        for helper in ["!touch \(marker.path)/git-credential-osxkeychain", "/tmp/$(touch helper-executed)/git-credential-osxkeychain"] {
            try await configure(helper)
            do { _ = try await f.engine.ssh.prepare(target: target, source: f.repository, runner: GitRunner()); XCTFail("credential shell command 不能被当作 Keychain helper") }
            catch { XCTAssertTrue(error.localizedDescription.contains("osxkeychain")) }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        try await configure("osxkeychain")
        let prepared = try await f.engine.ssh.prepare(target: target, source: f.repository, runner: GitRunner())
        XCTAssertEqual(prepared.config, ["credential.helper=osxkeychain"])
    }
    func testBinaryCommitMessageParentOrderAndSignaturePolicy() async throws {
        let f = try await GitFixture.make(), target = try await f.target()
        let base = try await f.git(f.source).oid("HEAD")!
        let baseObject = try await GitObjects.commit(base, in: f.git(f.source))
        func child(_ name: String, _ message: String) -> Data {
            Data("tree \(baseObject.tree)\nparent \(base)\nauthor \(name) <\(name.lowercased())@history.test> 1700001000 +1245\ncommitter Historical C <c@history.test> 1700001100 -0330\n\n\(message)\n".utf8)
        }
        let a = try await GitObjects.writeCommit(child("Alice", "A"), in: f.git(f.source))
        let b = try await GitObjects.writeCommit(child("Bob", "B"), in: f.git(f.source))
        var bytes = Data("tree \(baseObject.tree)\nparent \(b)\nparent \(a)\nauthor Merge Author <merge@history.test> 1700001200 +0800\ncommitter Merge Committer <c@history.test> 1700001210 -0530\nencoding ISO-8859-1\ngpgsig -----BEGIN PGP SIGNATURE-----\n fake-signature\n -----END PGP SIGNATURE-----\ngpgsig-sha256 fake\n continuation\nmergetag object \(b)\n type commit\n tag parent-tag\n tagger Signer <signer@history.test> 1700000000 +0800\n \n tag message\n\n".utf8)
        let message = Data([255, 128, 10, 65, 13, 10]); bytes.append(message)
        let merge = try await GitObjects.writeCommit(bytes, in: f.git(f.source))
        _ = try await f.git(f.source).checked(["update-ref", "refs/heads/main", merge, base])
        let before = try await f.sourceFingerprint()
        let batch = try await f.engine.preparePublish(repositoryIDs: [f.repository.id])
        XCTAssertTrue(batch.failures.isEmpty, batch.failures.map(\.reason).joined())
        let plan = batch.plans[0]
        XCTAssertEqual(plan.rewrite.signaturesRemoved, 3)
        let publish = GitClient(path: f.state.appendingPathComponent("repositories/\(f.repository.id.uuidString)/targets/\(target.id.uuidString)/\(target.epochID.uuidString)/publish.git").path, managed: true)
        let object = try await GitObjects.commit(plan.rewrite.head, in: publish)
        let maps = try await f.engine.store.mappings(epochID: target.epochID)
        XCTAssertEqual(object.parents, [maps.first { $0.canonical == b }!.published, maps.first { $0.canonical == a }!.published])
        XCTAssertEqual(object.message, message); XCTAssertEqual(object.tree, baseObject.tree)
        XCTAssertFalse(object.headers.contains { ["gpgsig", "gpgsig-sha256", "mergetag"].contains($0.key) })
        XCTAssertTrue(object.headers.contains { $0.key == "encoding" && String(decoding: $0.value, as: UTF8.self) == "ISO-8859-1" })
        let source = try await GitObjects.commit(merge, in: f.git(f.source)); XCTAssertEqual(source.raw, bytes)
        let unchanged = try await f.sourceFingerprint(); XCTAssertEqual(unchanged, before)
    }
    func testIdentityCollisionBlocksPublishingRatherThanGuessing() async throws {
        let f = try await GitFixture.make(), target = try await f.target()
        let base = try await f.git(f.source).oid("HEAD")!, tree = try await f.git(f.source).text(["rev-parse", "HEAD^{tree}"])
        func child(_ identity: String) -> Data { Data("tree \(tree)\nparent \(base)\nauthor \(identity) <\(identity)@history.test> 1700001000 +0800\ncommitter Same <same@history.test> 1700001000 +0800\n\nsame bytes\n".utf8) }
        let a = try await GitObjects.writeCommit(child("A"), in: f.git(f.source)), b = try await GitObjects.writeCommit(child("B"), in: f.git(f.source))
        let merge = try await GitObjects.writeCommit(Data("tree \(tree)\nparent \(a)\nparent \(b)\nauthor Merge <merge@history.test> 1700002000 +0800\ncommitter Merge <merge@history.test> 1700002000 +0800\n\nmerge\n".utf8), in: f.git(f.source))
        _ = try await f.git(f.source).checked(["update-ref", "refs/heads/main", merge, base])
        let batch = try await f.engine.preparePublish(repositoryIDs: [f.repository.id])
        XCTAssertTrue(batch.plans.isEmpty); XCTAssertTrue(batch.failures[0].reason.contains("多对一"))
        let remote = try await f.git(f.remoteA).oid("refs/heads/main"); XCTAssertNil(remote)
        let checkpoint = try await f.engine.store.checkpoint(target.id); XCTAssertNil(checkpoint)
    }
    func testLostMapObjectIsBlockedAndCanBeRecoveredFromBackup() async throws {
        let f = try await GitFixture.make(), target = try await f.target()
        _ = try await f.publish(target)
        let publish = f.state.appendingPathComponent("repositories/\(f.repository.id.uuidString)/targets/\(target.id.uuidString)/\(target.epochID.uuidString)/publish.git")
        try FileManager.default.removeItem(at: publish)
        let blocked = try await f.engine.preparePublish(repositoryIDs: [f.repository.id])
        XCTAssertTrue(blocked.plans.isEmpty); XCTAssertTrue(blocked.failures[0].reason.contains("对象"))
    }
    func testShallowLFSReplaceAndCustomDriversDetected() async throws {
        let f = try await GitFixture.make()
        _ = try await f.commit(at: f.source, file: ".gitattributes", content: "*.asset filter=lfs diff=lfs merge=lfs -text\n")
        _ = try await f.git(f.source).checked(["config", "merge.custom.driver", "/usr/bin/true"])
        let head = try await f.git(f.source).oid("HEAD")!
        let parent = try await f.git(f.source).text(["rev-parse", "HEAD^"])
        _ = try await f.git(f.source).checked(["replace", head, parent])
        let inspection = try await f.engine.inspect(f.repository.id)
        XCTAssertTrue(inspection.capabilities.contains { $0.contains("filter") })
        XCTAssertTrue(inspection.capabilities.contains { $0.contains("replace") })
        XCTAssertTrue(inspection.capabilities.contains { $0.contains("merge driver") })
        let shallow = f.root.appendingPathComponent("浅克隆")
        _ = try await f.git(f.root).checked(["clone", "--no-local", "--depth", "1", "--", f.source.path, shallow.path])
        let repo = try await f.engine.addRepository(path: shallow.path)
        let scanned = try await f.engine.inspect(repo.id); XCTAssertTrue(scanned.capabilities.contains { $0.contains("shallow") })
    }
    func testShellCharactersArePassedAsDataAndNormalSpacesAccepted() async throws {
        let f = try await GitFixture.make()
        let path = f.root.appendingPathComponent("仓库 $(touch PWNED); ' \" 空格")
        _ = try await f.git(f.root).checked(["init", "-b", "main", path.path])
        _ = try await f.commit(at: path, file: "文字\nfile.txt", content: "data\n")
        let repo = try await f.engine.addRepository(path: path.path)
        let scan = try await f.engine.inspect(repo.id); XCTAssertTrue(scan.issues.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("PWNED").path))
        XCTAssertNoThrow(try TargetURL.parse(f.remoteA.path))
        XCTAssertThrowsError(try TargetURL.parse("ext::sh -c malicious"))
        XCTAssertThrowsError(try TargetURL.parse("https://user:secret@example.test/repo.git"))
        XCTAssertThrowsError(try TargetURL.parse("https://example.test/repo.git?token=secret"))
    }
    func testLogAndStateRedaction() async throws {
        let f = try await GitFixture.make()
        let secret = "token=abc-secret https://user:password@example.test/repo Authorization: Bearer abcdef ghp_abc123xyz"
        let text = Redactor.clean(secret)
        XCTAssertFalse(text.contains("abc-secret")); XCTAssertFalse(text.contains("password@example")); XCTAssertFalse(text.contains("ghp_abc"))
        let id = UUID(), log = TaskLog(root: f.state, taskID: id, sink: nil)
        log.emit(ProgressEvent(taskID: id, stage: "server", message: secret))
        let file = try String(contentsOf: f.state.appendingPathComponent("logs/\(id.uuidString).jsonl"), encoding: .utf8)
        XCTAssertFalse(file.contains("abc-secret")); XCTAssertFalse(file.contains("ghp_abc"))
        try await f.engine.store.saveTask(BridgeTask(id: id, repositoryID: f.repository.id, targetID: nil, kind: "diagnostic", detail: secret))
        let task = try await f.engine.store.task(id); XCTAssertFalse(task.detail.contains("abc-secret"))
    }
    func testFixedSSHProfileExcludesOtherIdentityFilesAndRespectsAliasPort() async throws {
        let f = try await GitFixture.make()
        let keyA = f.root.appendingPathComponent("key A"), keyB = f.root.appendingPathComponent("key B")
        for key in [keyA, keyB] { _ = try await GitRunner(executable: "/usr/bin/ssh-keygen").run(["-q", "-t", "ed25519", "-N", "", "-f", key.path]).checked() }
        let systemConfig = f.root.appendingPathComponent("SSH 原配置")
        try FileSystem.write(Data("Host fixture-alias\n  HostName git.example.test\n  User git\n  Port 2222\n  IdentityFile \"\(keyA.path)\"\n  IdentityFile \"\(keyB.path)\"\n".utf8), to: systemConfig)
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let helper = package.appendingPathComponent(".build/debug/GitBridgeSSH")
        let service = SSHProfileService(root: f.state, sshHelper: helper.path, systemConfiguration: systemConfig.path)
        let candidate = try await service.publicCandidate(path: keyA.path)
        var target = try await f.target(); target.url = "fixture-alias:project.git"; target.ssh = SSHProfile(mode: .fixed, keyPath: keyA.path, publicFingerprint: candidate.fingerprint)
        let prepared = try await service.prepare(target: target, source: f.repository, runner: GitRunner())
        let profile = prepared.environment["GIB_SSH_CONFIG"]!
        let actual = try await GitRunner(executable: "/usr/bin/ssh").run(["-G", "-F", profile, "fixture-alias"]).checked().text
        let identities = actual.split(separator: "\n").filter { $0.hasPrefix("identityfile ") }
        XCTAssertEqual(identities.count, 1); XCTAssertTrue(identities[0].contains(keyA.path)); XCTAssertFalse(actual.contains(keyB.path))
        XCTAssertTrue(actual.contains("port 2222")); XCTAssertTrue(actual.contains("identitiesonly yes")); XCTAssertTrue(actual.contains("stricthostkeychecking true"))
        let publicText = try String(contentsOf: URL(fileURLWithPath: keyA.path + ".pub"), encoding: .utf8)
        XCTAssertFalse((try String(contentsOf: URL(fileURLWithPath: profile), encoding: .utf8)).contains(publicText))
        let helperResult = try await GitRunner(executable: helper.path).run(["-G", "fixture-alias"], environment: prepared.environment).checked().text
        XCTAssertTrue(helperResult.contains("port 2222"))
    }
    func testFixedSSHComplexProxyRefusedInsteadOfDropped() async throws {
        let f = try await GitFixture.make()
        let config = f.root.appendingPathComponent("复杂 config")
        try FileSystem.write(Data("Host fixture\n  ProxyJump jump.example.test\n".utf8), to: config)
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let service = SSHProfileService(root: f.state, sshHelper: package.appendingPathComponent(".build/debug/GitBridgeSSH").path, systemConfiguration: config.path)
        var target = try await f.target(); target.url = "git@fixture:repo.git"; target.ssh = SSHProfile(mode: .fixed, keyPath: "/unused")
        do { _ = try await service.prepare(target: target, source: f.repository, runner: GitRunner()); XCTFail("ProxyJump 不应被静默移除") } catch { XCTAssertTrue(error.localizedDescription.contains("proxyjump")) }
    }
}
