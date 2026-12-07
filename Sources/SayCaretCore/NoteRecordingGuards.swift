import Foundation

/// 筆記錄音中「15 分鐘沒聲音」的判斷（CONTRACT 2.3、T27）。純邏輯，時間都是筆記時間軸的毫秒。
///
/// 外殼每隔幾秒用兩軌 `VoiceActivityTracker` 的 `audioMs`／`lastVoicedMs` 呼叫 `check`：回傳 true 就跳 `Hint.noteIdle`，
/// 卡上「繼續錄」不用做什麼（已經從跳卡的時間點重新算），「結束筆記」照一般結束。
/// 錯誤：無。副作用：無。
public struct NoteIdleWatch: Sendable {
    public static let limitMs = 15 * 60 * 1000

    private var lastPromptMs: Int?

    public init() {}

    /// - Parameters:
    ///   - timelineMs: 目前筆記時間軸（不含睡眠）。
    ///   - lastVoicedMe, lastVoicedThem: 兩軌最後一個有聲段的結束時間；那一軌還沒有有聲段是 nil。
    /// - Returns: 兩軌較晚的有聲時間（都沒有就從筆記開始 0 起算，且不早於上次跳卡的時間點）距今 ≥ 15 分鐘時回傳 true，並從現在重新算。
    public mutating func check(timelineMs: Int, lastVoicedMe: Int?, lastVoicedThem: Int?) -> Bool {
        let reference = max(lastVoicedMe ?? 0, lastVoicedThem ?? 0, lastPromptMs ?? 0)
        guard timelineMs - reference >= Self.limitMs else { return false }
        lastPromptMs = timelineMs
        return true
    }
}

/// 磁碟空間規則（CONTRACT 2.3、T28）：筆記資料夾所在磁碟每 30 秒檢查一次可用空間，< 1GB 就照「結束」處理並跳卡。純函式。
public enum NoteDiskRule {
    public static let checkInterval: TimeInterval = 30
    /// 1GB（十進位，跟 Finder 顯示一致）。
    public static let minimumBytes: Int64 = 1_000_000_000

    /// - Parameter availableBytes: `volumeAvailableCapacityForImportantUsage`；讀不到是 nil（不結束，外殼 log 一行）。
    public static func shouldStop(availableBytes: Int64?) -> Bool {
        guard let availableBytes else { return false }
        return availableBytes < minimumBytes
    }
}
