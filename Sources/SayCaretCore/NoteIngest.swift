import Foundation

/// 一份筆記的音訊匯流（CONTRACT 2.3、決策 3、9、17）：兩軌各一個 `WAVWriter`、`NoteTimeline` 補靜音、
/// 聽寫暫存 `DictationHoldBuffer`、兩軌各一個 `VoiceActivityTracker`，並把寫進檔的每一塊同時交給 `send`（送轉錄程序）。
/// 真的錄音（`NoteRecorder`）和模擬模式（`NoteSimulator`）共用，所以格式轉換之後的路徑是同一條。
///
/// 所有方法可以從任何執行緒呼叫：內部用一個序列佇列，`push` 等寫入類方法非同步排進去，`finish`／`status` 同步等前面做完。
/// 錯誤：某一軌寫檔失敗 → 那一軌之後不再寫檔、從 `onWriteError` 回報一次（另一軌不受影響，轉錄照送）；不丟例外。
/// 副作用：建立並寫入 `folder` 下的 `me.wav`、`them.wav`。
public final class NoteIngest: @unchecked Sendable {
    public struct Summary: Equatable, Sendable {
        public let durationSec: Double
        public let meSamples: Int
        public let themSamples: Int
    }

    public struct Status: Equatable, Sendable {
        public let timelineSec: Double
        public let lastVoicedMeMs: Int?
        public let lastVoicedThemMs: Int?
    }

    /// 某一軌寫檔失敗（每軌最多一次），在內部佇列上呼叫。
    public var onWriteError: (@Sendable (Note.Track, String) -> Void)?

    private let q = DispatchQueue(label: "saycaret.note.ingest")
    private let send: @Sendable (Note.Track, Data) -> Void
    private var writers: [Note.Track: WAVWriter] = [:]
    private var failed: Set<Note.Track> = []
    private var timeline = NoteTimeline()
    private var hold = DictationHoldBuffer()
    private var meTracker = VoiceActivityTracker()
    private var themTracker = VoiceActivityTracker()
    private var finished = false
    private static let resendPiece = 10 * WAV.sampleRate * 2

    /// - Parameters:
    ///   - tracks: 要錄的軌，各建一個音檔（`me.wav`、`them.wav`）。
    ///   - send: 每一塊寫進檔的音訊（含補的靜音、聽寫暫存補送的部分）也交給它；不送轉錄的場合傳空實作。
    public init(folder: URL, tracks: Set<Note.Track>, stallThreshold: Double = 1.0,
                send: @escaping @Sendable (Note.Track, Data) -> Void) throws {
        self.send = send
        timeline = NoteTimeline(stallThreshold: stallThreshold)
        for t in tracks.sorted(by: { $0.rawValue < $1.rawValue }) {
            writers[t] = try WAVWriter(url: folder.appendingPathComponent("\(t.rawValue).wav"))
        }
    }

    /// 該軌丟掉（建不起來）：關檔並刪掉那個檔案。之後那一軌的資料與補的靜音都不寫。
    public func dropTrack(_ track: Note.Track) {
        q.sync {
            guard let w = writers.removeValue(forKey: track) else { return }
            try? w.close()
            try? FileManager.default.removeItem(at: w.url)
        }
    }

    /// 一塊 16kHz 單聲道 int16。
    public func push(_ track: Note.Track, _ pcm16: Data) {
        q.async { [self] in handle(track, pcm16) }
    }

    /// 聽寫的第一下按下（決策 3）：「我」那一軌開始暫存。
    public func dictationBegan() {
        q.async { [self] in
            guard !finished else { return }
            hold.begin()
        }
    }

    /// 這次聽寫有結果：被丟掉 → 補寫真實音訊；送出 → 補寫等長靜音。
    public func dictationEnded(discarded: Bool) {
        q.async { [self] in
            guard !finished, hold.isHolding else { return }
            writeHeld(hold.resolve(discarded ? .discard : .finish))
        }
    }

    /// 結束：還在暫存的聽寫換成等長靜音（不管之後送出或丟掉；US9 聽寫內容不進筆記優先，DECISIONS 主控第 10 條）、
    /// 兩軌補齊、寫完檔頭。呼叫後不再收資料。
    @discardableResult
    public func finish() -> Summary {
        q.sync {
            if !finished {
                if hold.isHolding { writeHeld(hold.resolve(.finish)) }
                if let pad = timeline.finish() { writeData(pad.track, Data(count: pad.samples * 2)) }
                for (t, w) in writers {
                    do { try w.close() } catch { reportFailure(t, error) }
                }
                finished = true
            }
            return Summary(durationSec: timeline.durationSec, meSamples: timeline.meSamples,
                           themSamples: timeline.themSamples)
        }
    }

    public func status() -> Status {
        q.sync {
            Status(timelineSec: timeline.durationSec, lastVoicedMeMs: meTracker.lastVoicedMs,
                   lastVoicedThemMs: themTracker.lastVoicedMs)
        }
    }

    // MARK: - 內部（在 q 上）

    private func handle(_ track: Note.Track, _ pcm16: Data) {
        guard !finished, !pcm16.isEmpty else { return }
        // VoiceActivityTracker 吃暫存前的真實音訊，15 分鐘沒聲音的判斷才不會被聽寫取代成靜音而誤觸發（決策 3）
        if track == .me { meTracker.push(pcm16: pcm16) } else { themTracker.push(pcm16: pcm16) }
        if track == .me, hold.isHolding {
            _ = hold.push(pcm16)
            // 暫存的這段已經佔了時間軸；補寫時只寫檔，不再算一次
            advance(.me, samples: pcm16.count / 2)
            return
        }
        writeData(track, pcm16)
        advance(track, samples: pcm16.count / 2)
    }

    private func advance(_ track: Note.Track, samples: Int) {
        if let pad = timeline.wrote(track, samples: samples) { writeData(pad.track, Data(count: pad.samples * 2)) }
    }

    /// 聽寫結果交回的音訊：時間軸在暫存時已經算過，這裡只寫檔、送轉錄。
    private func writeHeld(_ data: Data) {
        var offset = 0
        while offset < data.count {
            let n = min(Self.resendPiece, data.count - offset)
            writeData(.me, data.subdata(in: offset..<offset + n))
            offset += n
        }
    }

    private func writeData(_ track: Note.Track, _ data: Data) {
        guard let w = writers[track] else { return }  // 這一軌沒建起來或已丟掉
        if !failed.contains(track) {
            do { try w.append(data) } catch { reportFailure(track, error) }
        }
        send(track, data)
    }

    private func reportFailure(_ track: Note.Track, _ error: Error) {
        guard failed.insert(track).inserted else { return }
        onWriteError?(track, error.localizedDescription)
    }
}
