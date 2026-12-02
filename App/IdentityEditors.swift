import SwiftUI
import GitBridgeCore

struct TransformEditor: View {
    let title: String
    @Binding var draft: TransformDraft
    var identifier = "identity"
    var isImport = false
    var isCoAuthor = false

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))

                Picker("模式", selection: $draft.mode) {
                    Text("统一身份").tag("unify")
                    Text("保留").tag("preserve")
                    Text("指定映射").tag("mapping")
                    if isCoAuthor { Text("移除协作者").tag("remove") }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityIdentifier("\(identifier)-mode")

                if draft.mode == "unify" {
                    TextField("姓名", text: $draft.name)
                        .accessibilityIdentifier("\(identifier)-name")
                    TextField("邮箱", text: $draft.email)
                        .font(.system(.body, design: .monospaced))
                        .accessibilityIdentifier("\(identifier)-email")
                    if isCoAuthor {
                        Text("只替换已有协作者署名；没有署名的提交保持原样。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if draft.mode == "mapping" {
                    Text(isImport ? "候选包含当前发布身份和已分析的远端身份；其他电脑的新身份可另加。" : "历史姓名和邮箱已列出；修改右侧的新姓名或新邮箱。未改的行保留原身份。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack {
                        TextField("批量新姓名（可留空）", text: $draft.name)
                            .accessibilityIdentifier("\(identifier)-bulk-name")
                        TextField("批量新邮箱（可留空）", text: $draft.email)
                            .font(.system(.body, design: .monospaced))
                            .accessibilityIdentifier("\(identifier)-bulk-email")
                        Button("填充所有行") { draft.fill() }
                            .disabled(draft.rows.isEmpty || (draft.name.isEmpty && draft.email.isEmpty))
                            .accessibilityIdentifier("\(identifier)-fill")
                    }
                    Text("批量栏留空时保留该列；填充后仍可逐项修改。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if draft.rows.isEmpty {
                        Text("所选分支尚未发现此角色的身份。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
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
                    Label(isImport ? "移除远端新增提交中的所有 Co-Author 署名。" : "移除所选发布历史中的所有 Co-Author 署名。", systemImage: "person.crop.circle.badge.minus")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Text("Author / Committer 使用各自的规则；确认计划时会列出移除的署名。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text(isCoAuthor ? "保留提交说明中的协作者姓名与邮箱；与 Author / Committer 独立配置。" : "此角色保留对象中的原姓名、邮箱。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(minHeight: 38, alignment: .topLeading)
                }
            }
            .textFieldStyle(.roundedBorder)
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
                    Text(row.count > 0 ? "\(row.count) 个提交" : "未在当前候选中出现")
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

                if row.editableSource {
                    Button(action: remove) { Image(systemName: "minus.circle") }
                        .help("移除此手动映射")
                }
            }
            Divider()
        }
        .padding(.top, 4)
    }
}

