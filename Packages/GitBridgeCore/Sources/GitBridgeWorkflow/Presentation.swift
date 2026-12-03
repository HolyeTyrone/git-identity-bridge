import Foundation
import GitBridgeCore

public enum Tone: Hashable, Sendable { case neutral, incoming, outgoing, warning, danger, success, override }

/// A small tinted capsule: status text plus its tone.
public struct Pill: Hashable, Sendable {
    public var text: String
    public var tone: Tone
    public init(_ text: String, _ tone: Tone) { self.text = text; self.tone = tone }
}

/// Status and label text shown by the views. Pure functions only.
public enum Presentation {
    public static let templatePlaceholder = "{仓库名}"

    public static func branch(_ ref: String) -> String {
        ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : ref
    }

    public static func displayTemplate(_ stored: String) -> String {
        stored.replacingOccurrences(of: HandoffSettings.repositoryNamePlaceholder, with: templatePlaceholder)
    }

    public static func storedTemplate(_ display: String) -> String {
        display.replacingOccurrences(of: templatePlaceholder, with: HandoffSettings.repositoryNamePlaceholder)
    }

    /// 「本机」 column: the checked-out branch, or what keeps the workspace from being clean.
    public static func local(_ status: RepositoryHandoffStatus?) -> Pill {
        guard let status else { return Pill("—", .neutral) }
        if status.issues.isEmpty { return Pill(status.currentBranch.map(branch) ?? "分离 HEAD", .success) }
        if status.issues.allSatisfy({ $0.file != nil }) { return Pill("\(status.issues.count) 个未提交", .warning) }
        return Pill((status.issues.first { $0.file == nil } ?? status.issues[0]).reason, .warning)
    }

    /// The peer column: every handed-off branch summed up. Ignored and stopped branches are already left out by Core.
    public static func peer(_ status: RepositoryHandoffStatus?, peerName: String) -> [Pill] {
        guard let status, status.groupID != nil else { return [Pill("未设置交接", .neutral)] }
        if status.connectionError != nil { return [Pill("连接失败", .danger)] }
        var incoming = 0, outgoing = 0, diverged: [Pill] = []
        var notPublished = false, remoteRewritten = false, localRewritten = false, failed = false
        var remoteDeleted: [String] = [], localDeleted: [String] = []
        for item in status.branches {
            switch item.state {
            case .synced: break
            case .remoteAhead(let count): incoming += count
            case .localAhead(let count): outgoing += count
            case .diverged(let remote, let local): diverged.append(Pill("需合并 · \(peerName) \(remote) / 本机 \(local)", .warning))
            case .notPublished: notPublished = true
            case .remoteRewritten: remoteRewritten = true
            case .localRewritten: localRewritten = true
            case .remoteDeleted: remoteDeleted.append(branch(item.targetRef))
            case .localDeleted: localDeleted.append(branch(item.sourceRef))
            case .error: failed = true
            }
        }
        var pills: [Pill] = []
        if incoming > 0 { pills.append(Pill("↓ \(incoming) 个新提交", .incoming)) }
        pills += diverged
        if outgoing > 0 { pills.append(Pill("↑ \(outgoing) 个待交出", .outgoing)) }
        if notPublished { pills.append(Pill("未交给过 \(peerName)", .outgoing)) }
        if remoteRewritten { pills.append(Pill("远端历史已变化", .danger)) }
        if localRewritten { pills.append(Pill("本机历史不连续", .danger)) }
        if !remoteDeleted.isEmpty { pills.append(Pill("\(peerName) 上已删除 \(remoteDeleted.joined(separator: "、"))", .neutral)) }
        if !localDeleted.isEmpty { pills.append(Pill("本机已删除 \(localDeleted.joined(separator: "、"))", .neutral)) }
        if failed { pills.append(Pill("检查失败", .danger)) }
        if !status.newRemoteBranches.isEmpty { pills.append(Pill("新分支 \(status.newRemoteBranches.map(branch).joined(separator: "、"))", .incoming)) }
        if !status.newLocalBranches.isEmpty { pills.append(Pill("本机新分支 \(status.newLocalBranches.map(branch).joined(separator: "、"))", .outgoing)) }
        return pills.isEmpty ? [Pill("已同步", .success)] : pills
    }

    public static func outcome(_ outcome: SyncOutcome) -> Pill {
        switch outcome {
        case .fastForward: Pill("快进", .incoming)
        case .mergeReady: Pill("合并 · 无冲突", .incoming)
        case .conflicts: Pill("冲突", .danger)
        case .createBranch: Pill("新分支", .incoming)
        case .alreadyIntegrated: Pill("已包含", .neutral)
        case .noChanges, .localOnly: Pill("无新内容", .neutral)
        }
    }

    public static func mode(_ mode: PublishMode) -> Pill {
        switch mode {
        case .incremental: Pill("追加", .outgoing)
        case .initial: Pill("首次推送", .outgoing)
        case .migration: Pill("覆盖历史", .danger)
        }
    }

    public static func failure(_ kind: PlanningFailureKind?) -> Pill {
        switch kind {
        case .remoteAhead: Pill("需先取回", .warning)
        case .localHistoryChanged: Pill("历史不连续", .danger)
        case .remoteHistoryChanged: Pill("远端历史已变化", .danger)
        case .baselineMissing: Pill("缺少同步基线", .danger)
        case .authentication: Pill("认证失败", .danger)
        case .other, nil: Pill("无法推送", .danger)
        }
    }

    public static func restore(_ mode: RestoreMode?) -> String {
        switch mode {
        case nil: "跟随默认"
        case .localDefault: "本机默认"
        case .reverseMapping: "按映射反向"
        case .preserve: "保留原样"
        case .identity(let identity): "指定：\(identity.name)"
        case .explicit: "单独设置"
        }
    }

    /// 「作者」 column: the local name and what the peer sees.
    public static func author(local: Identity?, target: PublishTarget?) -> String {
        guard let target else { return local?.name ?? "—" }
        let exported: String
        switch target.rules.author {
        case .unify(let identity): exported = identity.name
        case .mapping: exported = "映射"
        case .preserve: exported = "保留"
        }
        return "\(local?.name ?? "—") → \(exported)"
    }

    /// A branch that cannot be received, in plain words: what happened and what to do. The raw message stays
    /// available as technical detail.
    public static func receiveFailure(_ raw: String, peerName: String) -> (cause: String, advice: String) {
        func has(_ parts: String...) -> Bool { parts.contains { raw.localizedCaseInsensitiveContains($0) } }
        if has("历史被改写", "force push") {
            return ("\(peerName) 上这个分支的历史被改写过（force push / rebase）",
                    "在 \(peerName) 上恢复原来的历史后重新检查；如果以本机为准，可以在仓库详情里用「覆盖 \(peerName) 上的历史」重新交出。")
        }
        if has("不连续", "reset / rebase", "reset/rebase") {
            return ("本机这个分支做过 reset / rebase，和上次交接的历史接不上",
                    "如果是有意修改，在仓库详情里用「覆盖 \(peerName) 上的历史」重新交出；否则先把本机分支恢复到包含上次交接的提交。")
        }
        if has("映射歧义", "同步记录不一致") {
            return ("这个分支和本机其他分支对同一个提交的同步记录对不上",
                    "其他分支可以照常合入。点「重新检查」再试；仍然出现时，在仓库详情查看各分支状态，必要时重新交出相关分支。")
        }
        if has("还没有交接成功", "尚无已同步的基准分支") {
            return ("这个仓库还没有交接成功过的分支", "先「交给 \(peerName)」完成一次推送，再取回 \(peerName) 上的新分支。")
        }
        if has("未知 parent") {
            return ("\(peerName) 上这个分支包含本机不认识的提交",
                    "它不是从已交接的分支拉出来的。请在 \(peerName) 上基于已交接的分支重新创建，再取回。")
        }
        if has("已不存在", "被删除") {
            return ("\(peerName) 上这个分支已经不存在", "点「重新检查」刷新；如果确实删除了，可以停止交接这个分支。")
        }
        if has("ssh", "connect", "Permission denied", "Could not read from remote", "认证", "timed out", "超时") {
            return ("连接 \(peerName) 的远端失败", "检查网络和 SSH key（交接设置 › 检查连接），然后点「重新检查」。")
        }
        if has("变化", "已失效", "stale") {
            return ("检查期间仓库或远端有变化", "点「重新检查」再试一次。")
        }
        return ("检查这个分支时出错", "可以先合入其他分支；展开「技术细节」查看原因，或点「重新检查」再试。")
    }
}
