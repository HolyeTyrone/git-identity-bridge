import Foundation

public struct RemoteRefreshGuidance: Codable, Sendable {
    public var branch: String
    public var url: String
    public var command: String
    public var explanation: String

    public init(target: PublishTarget) {
        branch = target.targetBranch; url = target.url
        func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        command = "git switch -- \(quote(branch)) &&\n" +
            "git fetch --no-tags -- \(quote(url)) \(quote(target.targetRef)) &&\n" +
            "git reset --hard FETCH_HEAD"
        explanation = "在另一台电脑的已有克隆目录执行，可将 \(branch) 强制更新到线上历史。会丢弃该分支的本地提交和已跟踪文件改动，也可能覆盖挡路的未跟踪文件；先备份需要保留的本地内容。"
    }
}

extension PublishPlan {
    public var remoteRefreshGuidance: RemoteRefreshGuidance? {
        mode == .migration ? RemoteRefreshGuidance(target: target) : nil
    }
}
