import Foundation

/// 聽寫的時間上限、倒數、鎖定錄音沒聲音自動停（CONTRACT 決策 1、2、5，2.1、2.2）。純判斷，時間從參數進來。
///
/// app 端的上限只來自 `HotkeyEngine` 的 `.finish(.limit)`，收到 `.stop(.limit)` 要忽略；模擬模式沒有熱鍵，兩種 `.stop` 都處理。
public enum DictationPolicy {
    public static let maxDurationMs = Int(HotkeyEngine.maxRecording * 1000)
    public static let silenceStopMs = 120_000
    public static let countdownSec = 60

    public enum StopReason: Equatable, Sendable { case limit, silence }

    public enum Decision: Equatable, Sendable {
        case `continue`
        /// 剩下的秒數（無條件進位），最後 60 秒才有。
        case countdown(Int)
        case stop(StopReason)
    }

    /// - Parameters:
    ///   - elapsedMs: 從最初按下算起的錄音時間（模擬模式是已餵出的音訊長度）。
    ///   - lockedAtAudioMs: 進入鎖定錄音那一刻 tracker 的 `audioMs`；按住講話傳 nil（不會因沒聲音停）。
    public static func evaluate(elapsedMs: Int, lockedAtAudioMs: Int?, tracker: VoiceActivityTracker) -> Decision {
        if elapsedMs >= maxDurationMs { return .stop(.limit) }
        if let lockedAt = lockedAtAudioMs {
            // 從「最後有聲音」和「進入鎖定」兩者較晚的那一刻算：按住時講過話、很久之後才轉鎖定，不會一轉就停
            let since = max(tracker.lastVoicedMs ?? lockedAt, lockedAt)
            if tracker.audioMs - since >= silenceStopMs { return .stop(.silence) }
        }
        let remainingMs = maxDurationMs - elapsedMs
        if remainingMs <= countdownSec * 1000 { return .countdown((remainingMs + 999) / 1000) }
        return .continue
    }

    /// 膠囊上的倒數，格式 `m:ss`；剩 60 秒以上或已到上限時是 nil。
    public static func countdownText(elapsedSec: Double) -> String? {
        let remaining = Double(maxDurationMs) / 1000 - elapsedSec
        guard remaining > 0, remaining <= Double(countdownSec) else { return nil }
        let s = Int(remaining.rounded(.up))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
