import Foundation

/// 一次錄音裡「有沒有在講話」（CONTRACT 決策 3、4）：吃 `AudioPipeline` 輸出的 16kHz 單聲道 int16，
/// 照 `worker/segmenter.py` 的有聲遮罩判斷，時間一律是音訊時間（已處理的樣本數），跟轉錄程序無關。
///
/// 跟 segmenter 的差別：門檻用「到這一格為止」的百分位數（segmenter 用全部音訊重算），每格判一次之後不改判；
/// 有聲段一確定有 5 格就計入，不等尾端的延伸格。結果只增不減。
/// 錯誤：無。副作用：無。不是執行緒安全，由呼叫端排隊。
public struct VoiceActivityTracker: Sendable {
    // 常數照抄 worker/segmenter.py
    static let frameSamples = 480  // WIN：30ms 一格
    static let hang = 6  // HANG：有聲格前後各延伸 6 格
    static let minCore = 5  // MIN_CORE：扣掉延伸後 ≥ 150ms 才算有聲段
    static let absFloor = 0.004  // ABS_FLOOR

    /// 已處理的音訊長度。
    public private(set) var audioMs = 0
    /// 有聲段（扣掉前後延伸）的總長。
    public private(set) var voicedMs = 0
    /// 最後一個有聲段（扣掉延伸）的結束時間；還沒有任何有聲段時是 nil。
    public private(set) var lastVoicedMs: Int?

    private var samples = 0
    private var tail: [Float] = []
    private var frameIndex = 0
    private var histogram = LogHistogram()
    /// 目前這段（延伸後連在一起的有聲格）的第一格與最後一格。
    private var region: (first: Int, last: Int)?
    private var closedVoicedFrames = 0

    public init() {}

    public mutating func push(pcm16: Data) {
        let count = pcm16.count / 2
        samples += count
        audioMs = samples * 1000 / WAV.sampleRate
        pcm16.withUnsafeBytes { raw in
            let s = raw.bindMemory(to: Int16.self)
            for i in 0..<count {
                tail.append(Float(Int16(littleEndian: s[i])) / 32768)
                if tail.count == Self.frameSamples {
                    frame(tail)
                    tail.removeAll(keepingCapacity: true)
                }
            }
        }
    }

    private mutating func frame(_ x: [Float]) {
        var sum = 0.0
        for v in x { sum += Double(v) * Double(v) }
        let rms = (sum / Double(x.count)).squareRoot()
        histogram.add(rms)
        let threshold = max(histogram.percentile(0.1) * 6, histogram.percentile(0.9) * 0.08, Self.absFloor)
        defer { frameIndex += 1 }
        guard rms > threshold else { return }
        let v = frameIndex
        // 兩格有聲之間隔 ≤ 2×HANG＋1 格時，前後延伸的範圍相接，在 segmenter 的遮罩裡是同一段
        if let r = region, v - r.last <= 2 * Self.hang + 1 {
            region = (r.first, v)
        } else {
            if let r = region, r.last - r.first + 1 >= Self.minCore { closedVoicedFrames += r.last - r.first + 1 }
            region = (v, v)
        }
        let r = region!
        let core = r.last - r.first + 1
        guard core >= Self.minCore else { return }
        voicedMs = (closedVoicedFrames + core) * 30
        lastVoicedMs = (r.last + 1) * 30
    }
}

/// RMS 的對數直方圖：不保留全部格也能算百分位數（決策 4）。1e-6 到 1 之間每十倍分 100 格，誤差約 2%。
private struct LogHistogram: Sendable {
    private static let binsPerDecade = 100.0
    private static let minLog = -6.0
    private var bins = [Int](repeating: 0, count: 601)
    private var total = 0

    mutating func add(_ v: Double) {
        let b = v <= 1e-6 ? 0 : Int(((log10(v) - Self.minLog) * Self.binsPerDecade).rounded(.down))
        bins[min(max(b, 0), bins.count - 1)] += 1
        total += 1
    }

    /// 同 numpy 的位置 p×(n−1)，取那一格的中心值。
    func percentile(_ p: Double) -> Double {
        let rank = Int((p * Double(total - 1)).rounded(.down))
        var seen = 0
        for (b, n) in bins.enumerated() {
            seen += n
            if seen > rank { return b == 0 ? 0 : pow(10, (Double(b) + 0.5) / Self.binsPerDecade + Self.minLog) }
        }
        return 0
    }
}
