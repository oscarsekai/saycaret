import Foundation

/// 兩軌的時間軸（CONTRACT 決策 17）。每一軌的時間＝自己寫入的樣本數；
/// 某一軌沒資料、另一軌有資料時，用有資料那一軌的進度補靜音；兩軌都沒資料（睡眠）時不補；結束時把短的那一軌補齊。
///
/// 「沒資料」＝落後另一軌超過 `stallThreshold`（預設 1 秒；兩支裝置的資料塊到達本來就會錯開 0.2–0.5 秒，
/// 門檻以內不算停住，規格未定，見 DECISIONS-b1）。
/// 錯誤：無。副作用：無。不是執行緒安全，由呼叫端排隊。
public struct NoteTimeline: Sendable {
    public struct Pad: Equatable, Sendable {
        public let track: Note.Track
        public let samples: Int
    }

    public let stallSamples: Int
    public private(set) var meSamples = 0
    public private(set) var themSamples = 0

    public init(stallThreshold: Double = 1.0) {
        stallSamples = Int(stallThreshold * Double(WAV.sampleRate))
    }

    public func samples(_ track: Note.Track) -> Int { track == .me ? meSamples : themSamples }

    /// 時間軸的長度（秒）＝兩軌較長的那一軌（`duration_sec`、計時用）。
    public var durationSec: Double { Double(max(meSamples, themSamples)) / Double(WAV.sampleRate) }

    /// 某一軌寫入了 `samples` 個樣本（含補的靜音）。回傳另一軌需要補的靜音；不用補回 nil。
    /// 呼叫端要把回傳的 `Pad` 也寫進那一軌的檔案（時間軸已經把它算進去了）。
    public mutating func wrote(_ track: Note.Track, samples: Int) -> Pad? {
        add(track, samples)
        let other: Note.Track = track == .me ? .them : .me
        let lag = self.samples(track) - self.samples(other)
        guard lag > stallSamples else { return nil }
        add(other, lag)
        return Pad(track: other, samples: lag)
    }

    /// 結束：把短的那一軌尾端補齊。
    public mutating func finish() -> Pad? {
        let lag = abs(meSamples - themSamples)
        guard lag > 0 else { return nil }
        let short: Note.Track = meSamples < themSamples ? .me : .them
        add(short, lag)
        return Pad(track: short, samples: lag)
    }

    private mutating func add(_ track: Note.Track, _ n: Int) {
        if track == .me { meSamples += n } else { themSamples += n }
    }
}

/// 聽寫期間「我」那一軌的暫存（CONTRACT 決策 3、T16）。
///
/// 聽寫的第一下按下 `begin()`，到這次按壓有結果為止，「我」的音訊先放這裡，不寫檔、不送轉錄程序：
/// `.discard`（被丟掉，例如 ⌘C）→ 交回真實音訊補寫補送；`.finish`（送出）→ 交回等長的靜音。
/// 暫存最多 20 分鐘（約 38MB）；超過的部分不再保留，交回時補成靜音（長度對得上，規格未定，見 DECISIONS-b1）。
/// 錯誤：無。副作用：無。不是執行緒安全，由呼叫端排隊。
public struct DictationHoldBuffer: Sendable {
    public enum Resolution: Sendable { case discard, finish }

    public static let maxBytes = 20 * 60 * WAV.sampleRate * 2

    private let limit: Int
    private var held = Data()
    private var overflowBytes = 0
    public private(set) var isHolding = false

    public init(maxBytes: Int = DictationHoldBuffer.maxBytes) { limit = maxBytes }

    /// 目前暫存的長度（含超過上限的那一段）。
    public var heldBytes: Int { held.count + overflowBytes }

    /// 聽寫開始。已經在暫存就不重來（同一時間只有一次聽寫）。
    public mutating func begin() { isHolding = true }

    /// 麥克風來了一塊。沒在暫存時原樣交回（照常寫檔、送轉錄程序）；暫存中回 nil。
    public mutating func push(_ pcm16: Data) -> Data? {
        guard isHolding else { return pcm16 }
        let room = max(0, limit - held.count)
        held.append(pcm16.prefix(room))
        overflowBytes += pcm16.count - min(room, pcm16.count)
        return nil
    }

    /// 這次聽寫有結果了；交回要補寫（補送）的音訊，暫存清空。
    public mutating func resolve(_ resolution: Resolution) -> Data {
        defer { held = Data(); overflowBytes = 0; isHolding = false }
        switch resolution {
        case .discard: return held + Data(count: overflowBytes)
        case .finish: return Data(count: held.count + overflowBytes)
        }
    }
}
