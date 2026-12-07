import Foundation

/// 模型提供者（CONTRACT 決策 12）：本機已安裝、已登入的 CLI。
public enum ProviderKind: String, Codable, CaseIterable, Sendable {
    case codex, claude, antigravity

    /// 畫面與 Markdown 用的名稱。
    public var displayName: String {
        switch self {
        case .codex: "Codex CLI"
        case .claude: "Claude Code CLI"
        case .antigravity: "Antigravity CLI"
        }
    }

    /// 執行檔名稱（3.3）。
    public var executableName: String {
        switch self {
        case .codex: "codex"
        case .claude: "claude"
        case .antigravity: "agy"
        }
    }
}
