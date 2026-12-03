import SwiftUI
import GitBridgeCore
import GitBridgeWorkflow

/// Changing a source repository's remote is its own operation: edit → review old and new values → apply.
struct RemoteEditSheet: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    let repositoryID: UUID
    let remotes: [RemoteInfo]
    @State private var remoteName = "origin"
    @State private var fetchURLs: [String] = [""]
    @State private var pushURLs: [String] = []
    @State private var plan: RemoteEditPlan?
    @State private var error: String?
    @State private var working = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(
                title: plan == nil ? "修改源仓库远端" : "确认修改远端",
                systemImage: "arrow.left.arrow.right",
                tone: plan == nil ? .incoming : .warning,
                scopePill: remoteName
            )
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                if let plan { review(plan) } else { editor }
                ErrorLine(text: error)
            }
            .padding(20)
            Divider()
            HStack {
                ShieldNote("仅修改 remote.\(remoteName) 地址配置")
                Spacer()
                if plan != nil { Button("上一步") { plan = nil }.disabled(working) }
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction).disabled(working)
                if let plan {
                    Button("应用") { apply(plan) }
                        .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                        .disabled(working)
                        .accessibilityIdentifier("remote-apply")
                } else {
                    Button("下一步") { prepare() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .disabled(working || cleaned(fetchURLs).isEmpty)
                        .accessibilityIdentifier("remote-review")
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            .background(.bar)
        }
        .frame(width: 680)
        .onAppear { select(remotes.first?.name ?? "origin") }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 10) {
            if remotes.count > 1 {
                Picker("remote", selection: Binding(get: { remoteName }, set: { select($0) })) {
                    ForEach(remotes) { Text($0.name).tag($0.name) }
                }
                .accessibilityIdentifier("remote-name")
            } else if remotes.isEmpty {
                TextField("remote 名", text: $remoteName).textFieldStyle(.roundedBorder).accessibilityIdentifier("remote-name")
            } else {
                LabeledContent("remote", value: remoteName)
            }
            Text("fetch 地址").font(.headline)
            urlRows($fetchURLs, identifier: "remote-fetch", minimum: 1)
            Button("添加 fetch 地址") { fetchURLs.append("") }
            Text("push 地址").font(.headline).help("留空则使用 fetch 地址")
            urlRows($pushURLs, identifier: "remote-push", minimum: 0)
            Button("添加 push 地址") { pushURLs.append("") }
        }
    }

    private func urlRows(_ list: Binding<[String]>, identifier: String, minimum: Int) -> some View {
        ForEach(Array(list.wrappedValue.indices), id: \.self) { index in
            HStack {
                TextField("地址", text: Binding(get: { index < list.wrappedValue.count ? list.wrappedValue[index] : "" },
                                               set: { if index < list.wrappedValue.count { list.wrappedValue[index] = $0 } }))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("\(identifier)-\(index)")
                if list.wrappedValue.count > minimum {
                    Button { if index < list.wrappedValue.count { list.wrappedValue.remove(at: index) } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                }
            }
        }
    }

    private func review(_ plan: RemoteEditPlan) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 8) {
                GridRow { Text(""); Text("当前").font(.headline); Text("修改后").font(.headline) }
                GridRow { Text("fetch"); urls(plan.oldFetchURLs, empty: "无"); urls(plan.newFetchURLs, empty: "无") }
                GridRow { Text("push"); urls(plan.oldPushURLs, empty: "同 fetch"); urls(plan.newPushURLs, empty: "同 fetch") }
            }
            Text("影响范围：\(plan.snapshots.map(\.path).joined(separator: "、"))").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func urls(_ values: [String], empty: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if values.isEmpty { Text(empty).foregroundStyle(.secondary) }
            ForEach(values, id: \.self) { Text(Redactor.clean($0)).font(.callout.monospaced()).textSelection(.enabled) }
        }
    }

    private func cleaned(_ values: [String]) -> [String] {
        values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private func select(_ name: String) {
        remoteName = name
        let remote = remotes.first { $0.name == name }
        fetchURLs = remote.map { $0.fetchConfigured.isEmpty ? [""] : $0.fetchConfigured } ?? [""]
        pushURLs = remote?.pushConfigured ?? []
    }

    /// Step 1 → 2: validates and records the plan; nothing is written to the repository.
    private func prepare() {
        working = true; error = nil
        let name = remoteName.trimmingCharacters(in: .whitespaces), fetch = cleaned(fetchURLs), push = cleaned(pushURLs), id = repositoryID
        Task {
            do { plan = try await app.engine.prepareRemoteEdit(repositoryID: id, remoteName: name, fetchURLs: fetch, pushURLs: push) }
            catch { self.error = Redactor.clean(error.localizedDescription) }
            working = false
        }
    }

    private func apply(_ plan: RemoteEditPlan) {
        working = true; error = nil
        let id = repositoryID
        Task {
            let ok = await app.tasks.perform("修改源仓库远端") {
                let task = try await app.engine.applyRemoteEdit(planID: plan.id)
                guard task.state == .succeeded else { throw BridgeError.invalid(task.detail) }
                try await app.library.inspect(id)
            }
            working = false
            if ok { dismiss() } else { error = app.tasks.lastError; app.tasks.clearError() }
        }
    }
}
