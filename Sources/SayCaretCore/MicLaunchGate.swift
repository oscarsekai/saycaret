import Foundation

/// 麥克風啟動失敗的原因。`MicRecorder` 丟出、回報、寫 log 都用這個（`setDevice` 帶 Core Audio 的 OSStatus）。
public enum MicLaunchFailure: Error, Equatable, Sendable {
    case deviceGone
    case setDevice(Int32)
    case noInputFormat
    case formatMismatch
    case noConverter
    /// `AVAudioEngine.start()` 丟的錯，帶 NSError code。
    case engineStart(Int)
    /// 背景啟動超過 `MicLaunchGate.timeout` 還沒回來（系統音訊卡住）。
    case timedOut
    /// 上一次啟動卡在系統音訊超過時限還沒回來，這次不再送新的啟動進去。
    case previousStuck
}

/// 麥克風在背景佇列啟動、主執行緒不等的規則（.workstreams/mic-hang）。
///
/// 為什麼：音訊系統出狀況時 `AVAudioEngine.inputNode` 會在 HAL 裡打轉不回來（sample 實測），在主執行緒上等就整個
/// app 卡死。改成背景啟動，超過 `timeout` 就當無法啟動；卡住的那次回來之前再按不另外送新的啟動（會排在後面一起卡），
/// 立刻回報；回來之後照常重試。
///
/// 外殼（`MicRecorder`）的接法：每次 `start` 先 `request`；背景做完 `returned`；在 `deadline` 呼叫 `advance(to:)`；
/// 呼叫端停掉麥克風時 `cancel`。回傳非 nil 的 `Report` 才交給呼叫端，每次啟動最多一次。
/// 純邏輯，時間（秒，不含睡眠的時鐘）從參數進來。錯誤：無。副作用：無。
public struct MicLaunchGate: Sendable {
    public static let timeout: TimeInterval = 2

    public enum Decision: Equatable, Sendable {
        case launch(id: Int)
        /// 有還沒回來、已經超過時限的啟動。
        case refuse
    }

    public enum Report: Equatable, Sendable {
        case started
        case failed(MicLaunchFailure)
    }

    private var lastID = 0
    /// 呼叫端還在等結果的那次。
    private var waiting: (id: Int, deadline: TimeInterval)?
    /// 送進背景還沒回來的啟動（含已逾時、已取消的）與送出時間。
    private var inFlight: [Int: TimeInterval] = [:]

    public init() {}

    /// 呼叫端在等的那次的時限；沒有在等時是 nil。
    public var deadline: TimeInterval? { waiting?.deadline }

    public mutating func request(at t: TimeInterval) -> Decision {
        if let oldest = inFlight.values.min(), t - oldest >= Self.timeout { return .refuse }
        lastID += 1
        inFlight[lastID] = t
        waiting = (lastID, t + Self.timeout)
        return .launch(id: lastID)
    }

    /// 背景那次做完了；`failure` nil＝成功。逾時、取消、被新的取代的那次回來時回傳 nil（不再回報）。
    public mutating func returned(id: Int, failure: MicLaunchFailure?) -> Report? {
        inFlight[id] = nil
        guard waiting?.id == id else { return nil }
        waiting = nil
        return failure.map { .failed($0) } ?? .started
    }

    public mutating func advance(to t: TimeInterval) -> Report? {
        guard let w = waiting, t >= w.deadline else { return nil }
        waiting = nil
        return .failed(.timedOut)
    }

    /// 呼叫端不等了（放開、停掉）；背景那次照樣算在 `inFlight` 裡，直到回來。
    public mutating func cancel() {
        waiting = nil
    }

    /// setDevice 失敗（實機 log 是 'nope'）清乾淨、換新引擎再試一次；其他失敗不再試。
    public static func retries(after failure: MicLaunchFailure, attempt: Int) -> Bool {
        if case .setDevice = failure { return attempt == 1 }
        return false
    }
}
