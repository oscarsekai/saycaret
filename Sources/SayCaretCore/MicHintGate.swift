import Foundation

/// 麥克風提示卡（找不到麥克風、選的麥克風不在、藍牙）的顯示時機（決策 19、T10）。純邏輯，時間（systemUptime 秒）從參數進來。
///
/// 鎖定錄音立刻顯示；按住講話等按下後 0.3 秒，按著的還是只有按住講話那組才顯示，按過其他鍵或被丟掉就不顯示。
/// 點一下放開、等第二下的期間先留著，轉成鎖定時顯示（DECISIONS 13）。回傳的卡依優先順序排好，呼叫端一次只顯示一張。
public struct MicHintGate: Sendable {
    public static let delay = HotkeyEngine.tapThreshold

    private var pending: [Hint] = []
    /// 外殼在這個時間呼叫 `check`；沒有排著的卡時是 nil。
    public private(set) var deadline: TimeInterval?

    public init() {}

    /// 開始錄音（或被擋下）時的卡，取代上一次排著的。`since` 是這次按下的時間。回傳現在就要顯示的卡。
    public mutating func queue(_ hints: [Hint], locked: Bool, since: TimeInterval) -> [Hint] {
        pending = hints.sorted { Self.rank($0) < Self.rank($1) }
        deadline = nil
        if locked { return take() }
        if !pending.isEmpty { deadline = since + Self.delay }
        return []
    }

    /// 到 `deadline` 時呼叫。
    public mutating func check(pureHoldPress: Bool, awaitingSecondTap: Bool) -> [Hint] {
        deadline = nil
        if pureHoldPress { return take() }
        if !awaitingSecondTap { pending = [] }
        return []
    }

    /// 轉成鎖定錄音（`.lock`，或按兩下的第二下）：確定是聽寫。
    public mutating func lock() -> [Hint] { take() }

    /// 這次被丟掉（按到其他鍵、只點一下）。
    public mutating func clear() {
        pending = []
        deadline = nil
    }

    private mutating func take() -> [Hint] {
        defer { clear() }
        return pending
    }

    /// 擋下錄音的優先；「選的麥克風不在」比藍牙重要（帶出門時預設常是 AirPods，兩張都會排進來）。
    private static func rank(_ h: Hint) -> Int {
        switch h {
        case .noMic: 0
        case .micUnavailable: 1
        default: 2
        }
    }
}
