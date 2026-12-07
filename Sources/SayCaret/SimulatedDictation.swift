import AVFoundation
import Foundation
import SayCaretCore

/// 模擬模式的一次聽寫：照麥克風的節奏把錄音檔餵進去、送 `end`、等結果（筆記模擬與計畫式模擬共用）。
/// `transcriber.onOutcome` 要在主執行緒轉呼叫 `received(_:)`。錯誤：讀不了錄音檔就照參數錯誤結束（exit 2）。
@MainActor
final class SimulatedDictation {
    private var waiting: [String: CheckedContinuation<Transcriber.Outcome, Never>] = [:]
    private var early: [String: Transcriber.Outcome] = [:]

    /// 送出 `end`、還在等結果的次數。
    var pending: Int { waiting.count }

    func received(_ o: Transcriber.Outcome) {
        if let c = waiting.removeValue(forKey: o.id) { c.resume(returning: o) } else { early[o.id] = o }
    }

    func run(_ wav: URL, on transcriber: Transcriber) async -> Transcriber.Outcome {
        let id = await Self.feed(wav, into: transcriber)
        return await withCheckedContinuation { c in
            if let o = early.removeValue(forKey: id) { c.resume(returning: o) } else { waiting[id] = c }
            transcriber.finish(id, frontApp: nil)
        }
    }

    /// 開始一次聽寫，照麥克風的節奏（0.1 秒一塊、即時速度）把錄音檔餵完，回傳聽寫 id；還沒送 `end`。
    private static func feed(_ wav: URL, into transcriber: Transcriber) async -> String {
        guard let input = try? NoteSimulator.read48kMono(wav) else { NoteSimulator.die("讀不了錄音檔：\(wav.path)") }
        let pipe = AudioPipeline(inputFormat: input.format)!
        let id = transcriber.begin(mode: .simulate)
        let block = AVAudioFrameCount(4800)
        let start = ContinuousClock.now
        var offset: AVAudioFrameCount = 0
        var k = 0
        while offset < input.frameLength {
            let n = min(block, input.frameLength - offset)
            let piece = AVAudioPCMBuffer(pcmFormat: input.format, frameCapacity: n)!
            piece.frameLength = n
            memcpy(piece.floatChannelData![0], input.floatChannelData![0] + Int(offset), Int(n) * 4)
            k += 1
            try? await Task.sleep(until: start + .milliseconds(100 * k), clock: .continuous)
            offset += n
            for c in pipe.push(piece) { transcriber.append(id, pcm16: c) }
        }
        if let rest = pipe.flush() { transcriber.append(id, pcm16: rest) }
        return id
    }
}
