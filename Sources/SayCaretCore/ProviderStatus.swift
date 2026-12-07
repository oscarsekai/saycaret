import Foundation

/// 設定 › 模型提供者每一家的狀態標籤（T38）。
public enum ProviderStatus: Equatable, Sendable {
    case notFound
    case foundUntested
    /// `since` 是開始測試的 `systemUptime`；標籤顯示已經等了幾秒（驗收修正 1-C：三家 CLI 回一句話要 10～70 秒，
    /// 只寫「測試中…」看起來像卡住）。
    case testing(since: TimeInterval)
    case testSucceeded
    case testFailed(String)

    public var isTesting: Bool {
        if case .testing = self { return true }
        return false
    }

    public func text(now: TimeInterval) -> String {
        switch self {
        case .notFound: "找不到執行檔"
        case .foundUntested: "找到，尚未測試"
        case .testing(let since): "測試中… \(Int(max(0, now - since))) 秒"
        case .testSucceeded: "測試成功"
        case .testFailed(let reason): "測試失敗：\(reason)"
        }
    }
}

/// 三家的狀態與測試的先後。改了路徑或模型（`configChanged`）或執行檔不見時，進行中那次測試的結果作廢，
/// 不會晚回來蓋掉新設定的狀態（驗收修正 1-C 查到的情況）。
public struct ProviderStatusBoard: Sendable {
    private var statuses: [ProviderKind: ProviderStatus] = [:]
    /// 每家目前有效的測試編號；結果帶的編號不同就不理。
    private var current: [ProviderKind: Int] = [:]
    private var counter = 0

    public init() {}

    public func status(_ kind: ProviderKind) -> ProviderStatus { statuses[kind] ?? .notFound }

    /// 檢查完執行檔。找不到 → 「找不到執行檔」（蓋過測試結果）；找得到 → 保留先前的結果與進行中的測試，沒有就「找到，尚未測試」；
    /// `configChanged` → 清掉測試結果（T38）。
    public mutating func checked(_ kind: ProviderKind, found: Bool, configChanged: Bool) {
        if !found {
            current[kind] = nil
            statuses[kind] = .notFound
        } else if configChanged || statuses[kind] == nil || statuses[kind] == .notFound {
            current[kind] = nil
            statuses[kind] = .foundUntested
        }
    }

    /// 開始測試；已經在測就回 nil。回傳的編號交給 `finishTest`。
    public mutating func beginTest(_ kind: ProviderKind, at now: TimeInterval) -> Int? {
        if status(kind).isTesting { return nil }
        counter += 1
        current[kind] = counter
        statuses[kind] = .testing(since: now)
        return counter
    }

    public mutating func finishTest(_ kind: ProviderKind, token: Int, _ result: Result<String, ProviderError>) {
        guard current[kind] == token else { return }
        current[kind] = nil
        switch result {
        case .success: statuses[kind] = .testSucceeded
        case .failure(.notFound): statuses[kind] = .notFound
        case .failure(let e): statuses[kind] = .testFailed(e.reason)
        }
    }
}
