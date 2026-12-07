import Foundation

/// 一次聽寫錄音的有聲判斷與自動停（決策 3、5）：音訊塊在麥克風（或模擬模式）的佇列上餵進來，主執行緒讀 `voicedMs`。
/// app 與模擬模式共用。錯誤：無。副作用：無。執行緒安全。
public final class DictationSession: @unchecked Sendable {
    public let id: String
    private let lock = NSLock()
    private var tracker = VoiceActivityTracker()
    private var lockedAtAudioMs: Int?
    private var stopped = false

    /// - Parameter locked: 一開始就是鎖定錄音（含按兩下轉鎖定，決策 20：「進入鎖定時的 audioMs」＝0）。
    public init(id: String, locked: Bool) {
        self.id = id
        lockedAtAudioMs = locked ? 0 : nil
    }

    /// 回傳該停的原因（只回報一次）；時鐘是已餵進來的音訊長度。app 只處理 `.silence`，上限以熱鍵狀態機的 `.finish(.limit)` 為準。
    public func push(_ pcm16: Data) -> DictationPolicy.StopReason? {
        lock.withLock {
            tracker.push(pcm16: pcm16)
            guard !stopped, case .stop(let reason) = DictationPolicy.evaluate(
                elapsedMs: tracker.audioMs, lockedAtAudioMs: lockedAtAudioMs, tracker: tracker)
            else { return nil }
            stopped = true
            return reason
        }
    }

    /// 按住講話轉成鎖定錄音的那一刻。
    public func markLocked() {
        lock.withLock { if lockedAtAudioMs == nil { lockedAtAudioMs = tracker.audioMs } }
    }

    public var voicedMs: Int { lock.withLock { tracker.voicedMs } }
    public var lastVoicedMs: Int? { lock.withLock { tracker.lastVoicedMs } }
}
