import Foundation

/// 電腦聲音（tap，「對方」那一軌）的健康檢查狀態機（CONTRACT 2.3、T12、T52）。
///
/// 純邏輯，時間（秒，用不含睡眠的時鐘）從參數進來，輸出動作；不碰 Core Audio。外殼（C1-1、C1-2）的接法：
/// - 筆記開始、tap 建好時 `init(startedAt:)`；每塊「對方」音訊進來呼叫 `chunk(allZero:at:)`（整塊每個樣本都是 0.0 才傳 true）。
/// - 預設輸出裝置改變（`kAudioHardwarePropertyDefaultOutputDevice` 的 listener）→ `outputDeviceChanged`；
///   aggregate device 的主裝置 `DeviceIsAlive` 變成 0 → `mainDeviceDied`。
/// - 輪詢 `kAudioProcessPropertyIsRunningOutput`（有別的 process 在播聲音）→ `setOthersPlaying`。
/// - 在 `nextDeadline` 呼叫 `advance(to:)`。
/// - 回傳 `.rebuild`：照完整順序拆掉重建（停 IOProc → 銷毀 IOProc → 銷毀 aggregate → 銷毀 tap → 重建），
///   重建期間「對方」補靜音（決策 17），建好後呼叫 `rebuilt(at:)`；不跳卡。
/// - 回傳 `.showSilentHint`：跳 `Hint.noteTapSilent`（只會一次）。
/// 錯誤：無。副作用：無。
public struct TapHealth: Sendable {
    /// 連續全 0 多久、而且有別的 process 在播，就重建。
    public static let silentLimit: TimeInterval = 30
    /// 開始起一直是 0、這樣重建幾次還是 0，就跳卡。
    public static let rebuildsBeforeHint = 2
    /// 跳卡之後，因為全 0 而重建的最短間隔。
    public static let throttledRebuildInterval: TimeInterval = 600

    public enum Reason: Equatable, Sendable {
        case outputDeviceChanged
        case mainDeviceDied
        /// 連續 30 秒全 0 而且有別的 process 在播。
        case silentTooLong
    }

    public enum Action: Equatable, Sendable {
        case rebuild(Reason)
        case showSilentHint
    }

    /// 這份筆記收過非 0 的樣本。
    private var heardSound = false
    /// 這一段全 0 的開始時間；目前有聲是 nil。筆記開始時視為從開始就是 0。
    private var zeroSince: TimeInterval?
    private var othersPlaying = false
    /// 因為全 0 而重建的連續次數；收到非 0 就歸零。
    private var silentRebuilds = 0
    private var lastRebuildAt: TimeInterval?
    /// 已經跳過「聽不到電腦聲音」：整份筆記只跳一次。
    private var hintShown = false
    /// 跳卡之後到收到聲音為止：全 0 的重建改成每 10 分鐘最多一次。
    private var throttled = false
    /// 已經回傳 `.rebuild`、外殼還沒回報 `rebuilt`：這段期間不重複要求。
    private var rebuilding = false

    public init(startedAt: TimeInterval) { zeroSince = startedAt }

    /// 預設輸出裝置改變：立刻重建，不跳卡。
    public mutating func outputDeviceChanged() -> [Action] { requestRebuild(.outputDeviceChanged) }

    /// aggregate device 的主裝置不 alive 了：立刻重建，不跳卡。
    public mutating func mainDeviceDied() -> [Action] { requestRebuild(.mainDeviceDied) }

    /// 一塊「對方」音訊進來。
    public mutating func chunk(allZero: Bool, at t: TimeInterval) -> [Action] {
        if allZero {
            if zeroSince == nil { zeroSince = t }
        } else {
            heardSound = true
            zeroSince = nil
            silentRebuilds = 0
            throttled = false
        }
        return evaluate(at: t)
    }

    /// 有別的 process 在播聲音的狀態改變。
    public mutating func setOthersPlaying(_ playing: Bool, at t: TimeInterval) -> [Action] {
        othersPlaying = playing
        return evaluate(at: t)
    }

    public mutating func advance(to t: TimeInterval) -> [Action] { evaluate(at: t) }

    /// 外殼完成重建（不管是哪種原因）：全 0 的 30 秒從現在重新算；有聲的話不影響。
    public mutating func rebuilt(at t: TimeInterval) {
        rebuilding = false
        lastRebuildAt = t
        if zeroSince != nil { zeroSince = t }
    }

    /// 下一個需要呼叫 `advance` 的時間；沒有就是 nil。
    public var nextDeadline: TimeInterval? {
        guard let zeroSince, othersPlaying, !rebuilding else { return nil }
        var due = zeroSince + Self.silentLimit
        if throttled, let last = lastRebuildAt { due = max(due, last + Self.throttledRebuildInterval) }
        return due
    }

    private mutating func requestRebuild(_ reason: Reason) -> [Action] {
        rebuilding = true
        return [.rebuild(reason)]
    }

    private mutating func evaluate(at t: TimeInterval) -> [Action] {
        guard !rebuilding, let zeroSince, othersPlaying, t - zeroSince >= Self.silentLimit - 1e-6 else { return [] }
        if throttled {
            guard t - (lastRebuildAt ?? -.infinity) >= Self.throttledRebuildInterval - 1e-6 else { return [] }
            return requestRebuild(.silentTooLong)
        }
        if !heardSound && silentRebuilds >= Self.rebuildsBeforeHint {
            // 從開始一直是 0、重建 2 次還是 0、有 app 在播：可能權限被拒。跳一次卡，之後每 10 分鐘最多重建一次
            throttled = true
            guard !hintShown else { return [] }
            hintShown = true
            return [.showSilentHint]
        }
        silentRebuilds += 1
        return requestRebuild(.silentTooLong)
    }
}
