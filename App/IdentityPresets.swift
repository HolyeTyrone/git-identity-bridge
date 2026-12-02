import SwiftUI
import AppKit
import GitBridgeCore

struct IdentityPreset: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var title: String
    var name: String
    var email: String
    var sshKeyPath: String?
    var sshFingerprint: String?

    init(id: UUID = UUID(), title: String, name: String, email: String, sshKeyPath: String? = nil, sshFingerprint: String? = nil) {
        self.id = id
        self.title = title
        self.name = name
        self.email = email
        self.sshKeyPath = sshKeyPath
        self.sshFingerprint = sshFingerprint
    }
}

@MainActor
@Observable final class IdentityPresetStore {
    private(set) var saved: [IdentityPreset] = []
    @ObservationIgnored private let storageKey = "GitIdentityBridge.IdentityPresets.v1"

    init() {
        load()
    }

    func load() {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([IdentityPreset].self, from: data) else {
            saved = []
            return
        }
        saved = decoded
    }

    func savePreset(title: String, name: String, email: String, sshKeyPath: String?, sshFingerprint: String?) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !trimmedEmail.isEmpty else { return }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = cleanTitle.isEmpty ? trimmedName : cleanTitle
        if let index = saved.firstIndex(where: { $0.name == trimmedName && $0.email == trimmedEmail }) {
            saved[index].title = resolvedTitle
            saved[index].sshKeyPath = sshKeyPath
            saved[index].sshFingerprint = sshFingerprint
        } else {
            saved.insert(IdentityPreset(title: resolvedTitle, name: trimmedName, email: trimmedEmail, sshKeyPath: sshKeyPath, sshFingerprint: sshFingerprint), at: 0)
        }
        persist()
    }

    func removePreset(_ id: UUID) {
        saved.removeAll { $0.id == id }
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    func availablePresets(targets: [PublishTarget], repository: RepositoryRecord?, inspection: RepositoryInspection?) -> [IdentityPreset] {
        var result = saved
        var seen = Set(saved.map { "\($0.name.lowercased())|\($0.email.lowercased())" })

        for target in targets {
            if case .unify(let identity) = target.rules.author, !identity.name.isEmpty, !identity.email.isEmpty {
                let key = "\(identity.name.lowercased())|\(identity.email.lowercased())"
                if seen.insert(key).inserted {
                    result.append(IdentityPreset(
                        title: target.name,
                        name: identity.name,
                        email: identity.email,
                        sshKeyPath: target.ssh.mode == .fixed ? target.ssh.keyPath : nil,
                        sshFingerprint: target.ssh.mode == .fixed ? target.ssh.publicFingerprint : nil
                    ))
                }
            }
        }

        if let local = repository?.localAuthor ?? inspection?.author, !local.name.isEmpty, !local.email.isEmpty {
            let key = "\(local.name.lowercased())|\(local.email.lowercased())"
            if seen.insert(key).inserted {
                result.append(IdentityPreset(title: "本机默认身份", name: local.name, email: local.email))
            }
        }
        return Array(result.prefix(8))
    }
}

