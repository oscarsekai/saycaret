import Foundation

/// 筆記錄音中麥克風（「我」那一軌）的規則（CONTRACT 2.3、T17、T18）：開始 5 秒沒資料、中斷後用系統預設重建、
/// 連續快速中斷就停止自動重建。純邏輯，時間（秒，不含睡眠的時鐘）從參數進來，輸出動作。
///
/// 外殼（C1-2）的接法：
/// - 每建好一個筆記麥克風實例（開始時、每次重建、使用者按「重試」後）呼叫 `micStarted`；實例收到第一塊資料前不套用
///   MicRecorder 的 1 秒看門狗（`startupTimeout` 設成不觸發），改由這裡的 5 秒規則；收到第一塊之後 MicRecorder 的
///   1 秒規則照舊，中斷從 `onInterrupted` 回報成 `interrupted`。
/// - 每塊資料 `chunkReceived`；在 `nextDeadline` 呼叫 `advance(to:)`。
/// - 沒有任何輸入裝置 → `noInputDevice`；有新裝置接上 → `inputDeviceAppeared`。
/// 錯誤：無。副作用：無。
public struct NoteMicRules: Sendable {
    /// 開始（或重建）後這麼久一筆資料都沒有 → 跳 T18 的卡。
    public static let noDataTimeout: TimeInterval = 5
    /// 重建後這麼快就又中斷算「連續快速中斷」。
    public static let rapidWindow: TimeInterval = 1
    /// 連續幾次快速中斷後停止自動重建。
    public static let rapidLimit = 3

    public enum Action: Equatable, Sendable {
        /// 用系統預設的輸入裝置重建實例；`announce`＝同時跳 `Hint.noteMicInterrupted`（名稱由外殼填）。
        case rebuildWithSystemDefault(announce: Bool)
        /// 停止自動重建：「我」那一軌補靜音，跳 `Hint.noteMicSilent`（T18，按鈕「重試」）。
        case giveUp
        /// 開始後 5 秒沒資料：跳 `Hint.noteMicSilent`。實例還在等資料，不重建。
        case showNoDataHint
        /// 沒有任何輸入裝置：「我」那一軌補靜音，跳 `Hint.noteNoMic`，等 `inputDeviceAppeared`。
        case noInputDevice
    }

    private var startedAt: TimeInterval?
    /// `micStarted` 呼叫過幾次；第 2 次起的實例是重建出來的。
    private var starts = 0
    private var gotData = false
    private var hintedNoData = false
    private var rapidFailures = 0
    private var givenUp = false
    private var waitingForDevice = false

    public init() {}

    /// 停止自動重建後，除非使用者按「重試」（`retry`）否則不再建。
    public var isGivenUp: Bool { givenUp }
    /// 沒有輸入裝置、等新裝置接上。
    public var isWaitingForDevice: Bool { waitingForDevice }

    /// 一個新的麥克風實例開始了。
    public mutating func micStarted(at t: TimeInterval) {
        startedAt = t
        starts += 1
        gotData = false
        hintedNoData = false
        waitingForDevice = false
    }

    public mutating func chunkReceived() {
        gotData = true
    }

    /// 在這個時間呼叫 `advance(to:)`；沒有要等的是 nil。
    public var nextDeadline: TimeInterval? {
        guard let startedAt, !gotData, !hintedNoData, !givenUp, !waitingForDevice else { return nil }
        return startedAt + Self.noDataTimeout
    }

    public mutating func advance(to t: TimeInterval) -> [Action] {
        guard let startedAt, !gotData, !hintedNoData, !givenUp, !waitingForDevice,
              t - startedAt >= Self.noDataTimeout - 1e-6 else { return [] }
        hintedNoData = true
        return [.showNoDataHint]
    }

    /// 麥克風實例回報中斷（裝置消失、設定變更、收到資料後 1 秒沒有下一塊…）。
    /// 重建後 1 秒內又中斷連續 3 次 → 停止自動重建；中間隔過 1 秒以上就重新算。
    public mutating func interrupted(at t: TimeInterval) -> [Action] {
        guard !givenUp else { return [] }
        if let startedAt, starts >= 2, t - startedAt <= Self.rapidWindow + 1e-6 {
            rapidFailures += 1
        } else {
            rapidFailures = 0
        }
        if rapidFailures >= Self.rapidLimit {
            givenUp = true
            return [.giveUp]
        }
        return [.rebuildWithSystemDefault(announce: true)]
    }

    /// 使用者按了 T18 卡的「重試」：解除放棄、歸零，外殼重建後再 `micStarted`。
    public mutating func retry() {
        givenUp = false
        rapidFailures = 0
        hintedNoData = false
    }

    /// 重建因為沒有輸入裝置而做不了。
    public mutating func noInputDevice() -> [Action] {
        waitingForDevice = true
        return [.noInputDevice]
    }

    /// 有新的輸入裝置接上：等裝置的話自動接回（不跳中斷卡）。
    public mutating func inputDeviceAppeared() -> [Action] {
        guard waitingForDevice, !givenUp else { return [] }
        waitingForDevice = false
        return [.rebuildWithSystemDefault(announce: false)]
    }
}
