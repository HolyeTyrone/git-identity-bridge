import SwiftUI
import GitBridgeCore

struct TransformEditor: View {
    let title: String
    @Binding var draft: TransformDraft
    var identifier = "identity"
    var isImport = false
    var isCoAuthor = false

    var body: some View {
        Card(tone: .subtle, padding: 12) {
            HStack {
                Text(title).font(.subheadline.weight(.semibold))
                Spacer()
                Picker("模式", selection: $draft.mode) {
                    Text("统一身份").tag("unify")
                    Text("保留").tag("preserve")
                    Text("指定映射").tag("mapping")
                    if isCoAuthor { Text("移除协作者").tag("remove") }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier("\(identifier)-mode")
            }

            if draft.mode == "unify" {
                HStack {
                    TextField("姓名", text: $draft.name).accessibilityIdentifier("\(identifier)-name")
                    TextField("邮箱", text: $draft.email)
                        .font(.system(.body, design: .monospaced))
                        .accessibilityIdentifier("\(identifier)-email")
                }
                .textFieldStyle(.roundedBorder)
            } else if draft.mode == "mapping" {
                HStack {
                    TextField("批量新姓名", text: $draft.name)
                        .help("留空时保留该列原值")
                        .accessibilityIdentifier("\(identifier)-bulk-name")
                    TextField("批量新邮箱", text: $draft.email)
                        .font(.system(.body, design: .monospaced))
                        .help("留空时保留该列原值")
                        .accessibilityIdentifier("\(identifier)-bulk-email")
                    Button("填充所有行") { draft.fill() }
                        .disabled(draft.rows.isEmpty || (draft.name.isEmpty && draft.email.isEmpty))
                        .accessibilityIdentifier("\(identifier)-fill")
                }
                .textFieldStyle(.roundedBorder)

                if draft.rows.isEmpty {
                    Text("暂无候选身份").font(.caption).foregroundStyle(.secondary)
                }
                ForEach($draft.rows) { $row in
                    IdentityMappingRow(row: $row, identifier: identifier) {
                        draft.rows.removeAll { $0.id == row.id }
                    }
                }
                HStack {
                    Button("恢复所有原身份") { draft.reset() }
                        .disabled(draft.rows.isEmpty)
                    Spacer()
                    if isImport {
                        Button("添加其他远端身份") {
                            draft.rows.append(IdentityMappingDraft(source: Identity(name: "", email: ""), editableSource: true))
                        }
                    }
                }
                .font(.caption)
            } else if isCoAuthor && draft.mode == "remove" {
                Label("移除全部 Co-Author 署名", systemImage: "person.crop.circle.badge.minus")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .help("Author 与 Committer 使用各自规则，推送预览时会列出被移除的协作者署名")
            }
        }
    }
}

struct IdentityMappingRow: View {
    @Binding var row: IdentityMappingDraft
    let identifier: String
    let remove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    if row.editableSource {
                        TextField("原姓名", text: $row.fromName)
                        TextField("原邮箱", text: $row.fromEmail)
                    } else {
                        Text(row.fromName).font(.caption.bold()).textSelection(.enabled)
                        Text(row.fromEmail).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    Text(row.count > 0 ? "\(row.count) 个提交" : "手动添加")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: "arrow.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 7)

                VStack(spacing: 5) {
                    TextField("新姓名", text: $row.name)
                        .accessibilityIdentifier("\(identifier)-\(row.id)-name")
                    TextField("新邮箱", text: $row.email)
                        .font(.system(.body, design: .monospaced))
                        .accessibilityIdentifier("\(identifier)-\(row.id)-email")
                }
                .frame(maxWidth: .infinity)
                .textFieldStyle(.roundedBorder)

                if row.editableSource {
                    Button(action: remove) { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .help("移除此手动映射")
                }
            }
            Divider()
        }
        .padding(.top, 4)
    }
}
