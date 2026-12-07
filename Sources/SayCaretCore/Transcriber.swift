import Foundation

/// Swift 這端的轉錄流程（CONTRACT 2.3、3.2），app 和模擬模式共用。
///
/// 管轉錄程序的生命週期（啟動、ready、當掉重啟、連續 3 次啟動失敗就停）、每次錄音的完整音訊，
/// 以及逾時判斷。呼叫端只說「開始／送音訊／鎖定／結束／丟掉」，結果從 `onOutcome` 回來。
///
/// 錯誤怎麼表現：轉錄失敗（程序結束、逾時、程序回 error、程序無法使用）一律變成 `Outcome.error` 不是 nil 的結果，
/// 音訊照樣附上；程序的狀態從 `onState` 回報。
/// 副作用：啟動 Python 子程序；程序的 stderr 寫到 `workerLog`（nil 時寫到自己的 stderr）。
/// 筆記（CONTRACT 2.4、3.2）：同一個程序同時處理多個串流。筆記的音訊不留在記憶體（決策 5），
/// 程序重啟時對還在錄的串流重送 `start`，`offset_sec` 是那一軌目前收到的秒數；會後整理（`note_finalize`）
/// 120 秒沒有進度算失敗，聽寫進行中的時間不計，重啟後重送一次，第二次又失敗就回報 `NoteEvent.finalizeFailed`。
/// 所有逾時一律用 `SuspendingClock`（決策 18，不含睡眠時間）。
/// 閒置重開（lean-memory 第 1、3 條）：可以重開的程序就緒且沒有任何工作，連續 `idleRecycleAfter` 就結束它，
/// 等它結束後以輕量模式開新程序；這段期間狀態是 `.recycling`，介面當成就緒（規則在 `AppStatus`、`CapsuleState`）。
/// 所有公開方法可以從任何執行緒呼叫；回呼在 `callbackQueue` 上執行。
public final class Transcriber: @unchecked Sendable {
    public enum WorkerState: Equatable, Sendable {
        case loading
        case ready
        /// 閒置重開中：從決定重開到新程序就緒（lean-memory 第 2 條）。介面當成就緒，只有膠囊在錄音中顯示載入中。
        case recycling
        /// 連續 3 次在 ready 前就結束；要呼叫 `retry()` 才會再啟動。
        case failed

        /// 膠囊錄音中要不要顯示「載入中」（lean-memory 第 2 條：重開中照載入中的樣子）。
        public var capsuleLoading: Bool { self == .loading || self == .recycling }
    }

    /// 轉錄程序的生命週期事件（模擬模式、app.log 用）。`light`＝輕量模式。
    public enum WorkerEvent: Equatable, Sendable {
        case started(pid: Int32)
        case ready(pid: Int32, light: Bool)
        /// 決定閒置重開（舊程序 pid）；之後會有新程序的 `started`、`ready`。
        case idleRecycle(pid: Int32)
        /// 輕量程序收到要用語音模型的工作後載完模型（lean-memory 第 4 條的「需要時」）。
        case asrLoaded(pid: Int32)

        /// 寫進 app.log 的一行；`started` 不記（緊接著會有 `ready`，啟動失敗看 worker.log）。
        public var logLine: String? {
            switch self {
            case .started: nil
            case .ready(let pid, let light): "轉錄程序就緒（\(light ? "輕量" : "完整")模式，\(pid)）"
            case .idleRecycle(let pid): "閒置重開（舊轉錄程序 \(pid)）"
            case .asrLoaded(let pid): "轉錄程序載入語音模型（需要時，\(pid)）"
            }
        }
    }

    public struct Final: Codable, Equatable, Sendable {
        public let text: String
        public let segments: [HistoryEntry.Segment]
        public let prompt: String
        public let vocabWordCount: Int
        public let vocabTruncated: Bool
        public let releaseLatencyMs: Int

        enum CodingKeys: String, CodingKey {
            case text, segments, prompt
            case vocabWordCount = "vocab_word_count", vocabTruncated = "vocab_truncated"
            case releaseLatencyMs = "release_latency_ms"
        }

        /// 轉錄程序回的文字去掉空白後是空的＝轉不出字（lean-memory 第 16 條）。
        public var isBlank: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    public struct Outcome: Sendable {
        public let id: String
        public let createdAt: Date
        public let mode: HistoryEntry.Mode
        public let pcm16: Data
        public let frontApp: String?
        public let final: Final?
        /// app 端延遲：送出 `end` 到收到 `final`。
        public let appLatencyMs: Int?
        public let error: String?

        public var text: String { final?.text ?? "" }
        public var durationSec: Double { WAV.duration(ofPCM16: pcm16.count) }

        /// 寫進 app.log 的一行：失敗，或轉不出字（不貼、不存歷史、不提示，使用者只覺得沒有效果）；成功不記。
        public var logLine: String? {
            let detail = "（\(id)，錄音 \(String(format: "%.1f", durationSec)) 秒）"
            if let error { return "聽寫失敗：\(error)\(detail)" }
            return final?.isBlank ?? true ? "聽寫沒有文字\(detail)" : nil
        }

        public func entry(pasted: Bool) -> HistoryEntry {
            HistoryEntry(
                createdAt: createdAt, status: error == nil ? .ok : .failed, mode: mode, durationSec: durationSec,
                text: text, segments: final?.segments ?? [], prompt: final?.prompt,
                vocabWordCount: final?.vocabWordCount, vocabTruncated: final?.vocabTruncated,
                releaseLatencyMs: appLatencyMs, workerLatencyMs: final?.releaseLatencyMs,
                frontApp: frontApp, pasted: pasted, error: error)
        }
    }

    /// 逾時但沒殺程序的那次聽寫，之後轉錄程序送來的同一個 `id` 的 final（lean-memory 第 16 條「晚到的結果」）。
    /// 不貼上；呼叫端補寫歷史那一筆。
    /// 格式不對或程序對那個 id 回 error 時 `final` 是 nil、`error` 帶原因：那筆維持「失敗」，只留 log（不吞，DECISIONS 55）。
    public struct LateFinal: Sendable {
        public let id: String
        public let final: Final?
        public let error: String?

        public var logLine: String {
            guard let final else { return "聽寫晚到的結果無法使用：\(error ?? "")（\(id)）" }
            return "聽寫晚到的結果（\(id)，\(final.isBlank ? "沒有文字" : "\(final.text.count) 字")）"
        }
    }

    /// 筆記相關的事件（3.2 程序 → app）。`noteID` 是筆記 id，不含 `/me`、`/them`。
    public enum NoteEvent: Sendable {
        case segment(noteID: String, track: Note.Track, segment: Note.Segment)
        /// 灰字（還沒定稿）；同一軌收到任何 `segment` 就該清掉那一軌的灰字（2.5）。
        /// `inferMs`：這次灰字 ASR 花的毫秒數（模擬模式量 T20 用）；程序沒帶就是 nil。
        case partial(noteID: String, track: Note.Track, startSec: Double, text: String, inferMs: Int?)
        case liveGap(noteID: String, track: Note.Track, gap: Note.Gap)
        /// 會後整理的進度；收到第一個就代表輪到這份整理了（清單從「整理中（排隊）」變「整理中」）。
        case progress(noteID: String, doneSec: Double, totalSec: Double)
        /// `speakers`：分說話者的結果（speakers 第 7 條）；轉錄程序沒帶（這次整理沒送說話者資料）是 nil。
        case finalized(noteID: String, segments: [Note.Segment], echoDropped: Int, latencyMs: Int,
                       speakers: SpeakerFinalizeResult?)
        /// 整理失敗：第二次逾時、程序連續結束、或程序回報整理錯誤。呼叫端寫 `finalize_error`（決策 8）。
        case finalizeFailed(noteID: String, message: String)
        /// 某一軌的串流出錯（例如那一段轉不出來）；錄音不受影響。
        case streamError(noteID: String, track: Note.Track, message: String)
    }

    /// 聲紋相關的回覆（speakers 第 1 條）。
    public enum SpeakerEvent: Equatable, Sendable {
        /// 一段聽寫錄音的聲紋：成功有 `voiceprint`；有聲音不足 1 秒 `skipped`；算不出 `error`（固定中文原因）。
        case voiceSample(id: String, voiceprint: [Float]?, voicedSec: Double, skipped: Bool, error: String?)
        /// 「我」的聲紋與學習狀態（前三種）。
        case meProfile(id: String, MeProfile)
        /// 重算「我」的聲紋失敗（程序內部錯誤或回覆格式不對）：`reason` 是固定中文（設定「沒辦法學你的聲音：{原因}」），
        /// `detail` 是給 log 的原文。
        case meProfileFailed(id: String, reason: String, detail: String)
    }

    public var onState: (@Sendable (WorkerState) -> Void)?
    public var onOutcome: (@Sendable (Outcome) -> Void)?
    public var onNote: (@Sendable (NoteEvent) -> Void)?
    public var onSpeaker: (@Sendable (SpeakerEvent) -> Void)?
    public var onWorker: (@Sendable (WorkerEvent) -> Void)?
    public var onLateFinal: (@Sendable (LateFinal) -> Void)?

    private struct Session {
        let id: String
        let createdAt: Date
        var mode: HistoryEntry.Mode
        var pcm = Data()
        var frontApp: String?
        var endSentAt: SuspendingClock.Instant?  // nil＝還在錄
        /// 送出 end 之後最後一次收到整理進度或整理結果（lean-memory 第 16 條：聽寫逾時的第三個起點）。
        var noteActivityAt: SuspendingClock.Instant?
    }

    private struct NoteStream {
        var samples = 0  // 這一軌已收到的樣本數，也就是下次重啟時的 offset_sec
        var started = false  // `start` 已送給目前這個程序
    }

    private struct NoteState {
        var streams: [Note.Track: NoteStream]
        var partialsOn = false
    }

    private struct FinalizeJob {
        let tracks: [(track: Note.Track, path: String)]
        let speakers: FinalizeSpeakers?
        var attempts = 1
        var sent = false  // `note_finalize` 已送給目前這個程序
        var progressSeen = false
        var idle: Duration = .zero  // 沒進度的時間，聽寫進行中不計
    }

    private let finalizeTimeout: Duration
    private let idleRecycleAfter: Duration
    private let tickInterval: TimeInterval
    private let python: URL
    private let script: URL
    private let vocabPath: URL
    private let workerLog: URL?
    private let callbackQueue: DispatchQueue
    private let q = DispatchQueue(label: "saycaret.transcriber")
    private var process: WorkerProcess?
    private var generation = 0
    private var state: WorkerState = .loading
    private let now: @Sendable () -> SuspendingClock.Instant
    private var readyAt: SuspendingClock.Instant?
    /// 語音模型載好的時刻：完整模式＝`ready`；輕量模式＝`ready` 時已留著模型，或收到 `asr_loaded`。
    /// 載好之前聽寫與整理都不算逾時（saycaret-mvp CONTRACT 2.3「模型載入中不算逾時」；lean-memory 第 5 條把
    /// `ready` 改成「可以收工作」後，輕量程序的 `ready` 不再代表模型載好）。
    private var asrLoadedAt: SuspendingClock.Instant?
    /// 目前這個程序是輕量模式。
    private var light = false
    /// 目前這個程序可以閒置重開：完整模式，或收過 `start`／`note_finalize` 的輕量程序（第 1 條）。
    private var recyclable = false
    /// 就緒且沒有工作的起點；有工作、沒就緒時是 nil。
    private var idleSince: SuspendingClock.Instant?
    /// 閒置重開中、還沒結束的舊程序（不再送訊息給它，它的結束不算當掉）。
    private var retiring: WorkerProcess?
    private var retiringGeneration = -1
    private var startFailures = 0
    private var sessions: [String: Session] = [:]
    private var order: [String] = []
    private var timer: DispatchSourceTimer?
    private var notes: [String: NoteState] = [:]
    private var finalizes: [String: FinalizeJob] = [:]
    private var finalizeOrder: [String] = []
    /// 還沒收到回覆的聲紋要求（程序重啟後重送）：id → 訊息。
    private var speakerRequests: [(id: String, msg: [String: Any])] = []
    private var lastTick: SuspendingClock.Instant
    private var restartAfterDictation = false  // 整理逾時時還有聽寫在等 final：等它回來才重啟
    /// 逾時但沒殺程序的聽寫（整理正在進行，第 16 條）：之後同 id 的 final 是晚到的結果。不算工作；
    /// 程序結束或閒置重開就不收了。
    private var lateIDs: Set<String> = []
    private var killedForTimeout = false

    public static let maxStartFailures = 3
    /// 聲紋要求被程序內部錯誤擋下時給使用者看的原因（同轉錄程序取樣出錯時回的字）。
    static let voiceprintError = "算聲紋時出錯"
    public static let defaultFinalizeTimeout: Duration = .seconds(120)
    /// lean-memory 第 1 條：連續 10 分鐘沒有工作就閒置重開。
    public static let defaultIdleRecycleAfter: Duration = .seconds(600)
    /// 聽寫逾時：30 秒＋錄音長度×0.5（saycaret-mvp CONTRACT 2.3）。
    static let dictationTimeoutBase: Double = 30
    /// 整理進度能把聽寫逾時往後延，但從送出 end 起最多等這麼久（lean-memory 第 16 條）。
    static let maxDictationWait: Duration = .seconds(300)
    /// 閒置重開送 SIGTERM 後等這麼久還沒結束就 SIGKILL（第 1 條）。
    static let retireGrace: TimeInterval = 5

    /// `finalizeTimeout`、`idleRecycleAfter`、`tickInterval`、`now` 只有測試與模擬模式會改
    /// （決策 18、2.4：120 秒做成可注入參數；lean-memory 第 1 條：時鐘與門檻可以注入）。
    public init(python: URL = Paths.venvPython, script: URL = Paths.workerScript, vocabPath: URL = Paths.vocab,
                workerLog: URL?, callbackQueue: DispatchQueue,
                finalizeTimeout: Duration = Transcriber.defaultFinalizeTimeout,
                idleRecycleAfter: Duration = Transcriber.defaultIdleRecycleAfter, tickInterval: TimeInterval = 0.5,
                now: @escaping @Sendable () -> SuspendingClock.Instant = { SuspendingClock().now }) {
        self.python = python
        self.script = script
        self.vocabPath = vocabPath
        self.workerLog = workerLog
        self.callbackQueue = callbackQueue
        self.finalizeTimeout = finalizeTimeout
        self.idleRecycleAfter = idleRecycleAfter
        self.tickInterval = tickInterval
        self.now = now
        lastTick = now()
        signal(SIGPIPE, SIG_IGN)  // 程序當掉時寫 stdin 會收到 SIGPIPE；改成寫入失敗，交給結束處理
    }

    public func launch() {
        q.async { [self] in
            let t = DispatchSource.makeTimerSource(queue: q)
            t.schedule(deadline: .now() + tickInterval, repeating: tickInterval)
            t.setEventHandler { [weak self] in self?.checkTimeouts() }
            t.resume()
            timer = t
            startProcess()
        }
    }

    /// 選單「重試」：計數歸零再啟動。
    public func retry() {
        q.async { [self] in
            guard state == .failed else { return }
            startFailures = 0
            startProcess()
        }
    }

    public func begin(mode: HistoryEntry.Mode, at date: Date = Date()) -> String {
        let id = HistoryEntry.makeID(date)
        q.async { [self] in
            sessions[id] = Session(id: id, createdAt: date, mode: mode)
            order.append(id)
            idleSince = nil
            send(["type": "start", "id": id, "vocab_path": vocabPath.path])
        }
        return id
    }

    public func append(_ id: String, pcm16: Data) {
        q.async { [self] in
            guard sessions[id]?.endSentAt == nil, sessions[id] != nil else { return }
            sessions[id]!.pcm.append(pcm16)
            send(["type": "audio", "id": id, "pcm16": pcm16.base64EncodedString()])
        }
    }

    public func markLocked(_ id: String) {
        q.async { [self] in sessions[id]?.mode = .locked }
    }

    public func finish(_ id: String, frontApp: String?) {
        q.async { [self] in
            guard sessions[id] != nil, sessions[id]!.endSentAt == nil else { return }
            sessions[id]!.frontApp = frontApp
            sessions[id]!.endSentAt = now()
            if state == .failed {
                fail(id, "轉錄程序無法啟動")
                return
            }
            send(["type": "end", "id": id])
        }
    }

    public func cancel(_ id: String) {
        q.async { [self] in
            guard sessions.removeValue(forKey: id) != nil else { return }
            order.removeAll { $0 == id }
            send(["type": "cancel", "id": id])
        }
    }

    /// 模擬模式 `--kill-worker-after-end` 用：強制結束轉錄程序（T12）。
    public func killWorker() {
        q.async { [self] in process?.kill() }
    }

    // MARK: - 筆記（CONTRACT 2.3、2.4、3.2）

    /// 開筆記串流（兩軌 id 是 `<note id>/me`、`<note id>/them`）。程序 ready 後才送 `start`，
    /// 之前收到的音訊只計時間，由會後整理補上（2.3 表第一列）。`tracks` 是這份筆記實際有的軌。
    public func beginNote(_ noteID: String, tracks: Set<Note.Track> = [.me, .them]) {
        q.async { [self] in
            notes[noteID] = NoteState(streams: Dictionary(uniqueKeysWithValues: tracks.map { ($0, NoteStream()) }))
            idleSince = nil
            sendPendingNoteWork()
        }
    }

    /// 送一塊音訊（16kHz 單聲道 int16）。串流還沒 `start`（程序載入中、重啟中）時只計入時間。
    public func appendNote(_ noteID: String, track: Note.Track, pcm16: Data) {
        q.async { [self] in
            guard var stream = notes[noteID]?.streams[track] else { return }
            stream.samples += pcm16.count / 2
            notes[noteID]!.streams[track] = stream
            if stream.started {
                send(["type": "audio", "id": Self.streamID(noteID, track), "pcm16": pcm16.base64EncodedString()])
            }
        }
    }

    /// 打開或關掉這份筆記的灰字（決策 7：視窗開著而且看得到才開）。
    public func setNotePartials(_ noteID: String, on: Bool) {
        q.async { [self] in
            guard notes[noteID] != nil else { return }
            notes[noteID]!.partialsOn = on
            if notes[noteID]!.streams.values.contains(where: \.started) {
                send(["type": "partials", "id": noteID, "on": on])
            }
        }
    }

    /// 結束錄音時取消兩個串流（丟掉還沒定稿的音訊；不影響已排隊的整理，2.3 結束的步驟）。
    public func endNoteStreams(_ noteID: String) {
        q.async { [self] in
            guard let note = notes.removeValue(forKey: noteID) else { return }
            for (track, stream) in note.streams where stream.started {
                send(["type": "cancel", "id": Self.streamID(noteID, track)])
            }
        }
    }

    /// 取消這份筆記的一切（兩個串流和會後整理，例如刪除筆記）。
    public func cancelNote(_ noteID: String) {
        q.async { [self] in
            notes.removeValue(forKey: noteID)
            finalizes.removeValue(forKey: noteID)
            finalizeOrder.removeAll { $0 == noteID }
            send(["type": "cancel", "id": noteID])
        }
    }

    /// 送出會後整理。前面有別份在整理時由轉錄程序排隊。程序沒 ready（載入中、起不來）時先記著，
    /// ready 後才送（`retry()` 後也是）；整理結果與失敗從 `onNote` 回來。
    /// `speakers`：分說話者要的資料（speakers 第 7 條：用送出這一刻的資料）；nil＝不分說話者。
    public func finalizeNote(_ noteID: String, tracks: [(track: Note.Track, url: URL)], speakers: FinalizeSpeakers? = nil) {
        q.async { [self] in
            if finalizes[noteID] == nil { finalizeOrder.append(noteID) }
            finalizes[noteID] = FinalizeJob(tracks: tracks.map { ($0.track, $0.url.path) }, speakers: speakers)
            idleSince = nil
            sendPendingNoteWork()
        }
    }

    // MARK: - 聲紋（speakers 第 1 條）

    /// 算一段聽寫錄音的聲紋；結果從 `onSpeaker` 的 `.voiceSample` 回來。程序沒 ready 時先記著，重啟後重送。
    public func sampleVoice(id: String, path: URL) {
        request(id, ["type": "voice_sample", "id": id, "path": path.path])
    }

    /// 用「我」的樣本集重算「我」的聲紋與學習狀態；結果從 `.meProfile` 回來。
    public func computeMeProfile(id: String, samples: [VoiceSample]) {
        request(id, ["type": "me_profile", "id": id, "samples": samples.map(FinalizeSpeakers.sampleJSON)])
    }

    private func request(_ id: String, _ msg: [String: Any]) {
        q.async { [self] in
            speakerRequests.append((id, msg))
            idleSince = nil
            if readyAt != nil { send(msg) }
        }
    }

    static func streamID(_ noteID: String, _ track: Note.Track) -> String { "\(noteID)/\(track.rawValue)" }

    private static func parseStreamID(_ id: String) -> (noteID: String, track: Note.Track)? {
        guard let slash = id.lastIndex(of: "/"), let track = Note.Track(rawValue: String(id[id.index(after: slash)...]))
        else { return nil }
        return (String(id[..<slash]), track)
    }

    /// ready 之後（或有新的筆記工作時）把還沒送給目前這個程序的 `start`、`partials`、`note_finalize` 補送。
    private func sendPendingNoteWork() {
        guard readyAt != nil else { return }
        for (noteID, note) in notes {
            var started = false
            for (track, stream) in note.streams where !stream.started {
                send(["type": "start", "id": Self.streamID(noteID, track), "kind": "note",
                      "vocab_path": vocabPath.path, "offset_sec": Double(stream.samples) / Double(WAV.sampleRate)])
                notes[noteID]!.streams[track]!.started = true
                started = true
            }
            if started && note.partialsOn { send(["type": "partials", "id": noteID, "on": true]) }
        }
        for noteID in finalizeOrder {
            guard var job = finalizes[noteID], !job.sent else { continue }
            var msg: [String: Any] = ["type": "note_finalize", "id": noteID, "vocab_path": vocabPath.path,
                                      "tracks": job.tracks.map { ["track": $0.track.rawValue, "path": $0.path] }]
            if let speakers = job.speakers { msg["speakers"] = speakers.json }
            send(msg)
            job.sent = true
            finalizes[noteID] = job
        }
    }

    // MARK: - 程序

    private func setState(_ s: WorkerState) {
        guard state != s else { return }
        state = s
        let cb = onState
        callbackQueue.async { cb?(s) }
    }

    /// `light`：只有閒置重開用輕量模式，狀態維持 `.recycling`；其他（第一次、當掉、逾時、重試）用完整模式並顯示載入中（第 3 條）。
    private func startProcess(light: Bool = false) {
        generation += 1
        let gen = generation
        readyAt = nil
        asrLoadedAt = nil
        idleSince = nil
        killedForTimeout = false
        self.light = light
        recyclable = !light
        for noteID in notes.keys {
            for track in notes[noteID]!.streams.keys { notes[noteID]!.streams[track]!.started = false }
        }
        for noteID in finalizeOrder { finalizes[noteID]?.sent = false }
        setState(light ? .recycling : .loading)
        do {
            process = try WorkerProcess(
                python: python, script: script, light: light, log: workerLog, queue: q,
                onLine: { [weak self] line in if self?.generation == gen { self?.handle(line) } },
                onExit: { [weak self] in self?.exited(generation: gen) })
        } catch {
            process = nil
            processExited()
            return
        }
        emit(.started(pid: process!.pid))
        // 這次程序還沒收到的聽寫：還在錄的重送 start 和到目前為止的全部音訊，繼續錄（2.3）；
        // 閒置重開等舊程序結束那幾秒裡已放開的也一樣補上 end（當掉時已送 end 的在 `processExited` 就算失敗了，不會到這裡）
        for id in order {
            guard let s = sessions[id] else { continue }
            send(["type": "start", "id": id, "vocab_path": vocabPath.path])
            if !s.pcm.isEmpty { send(["type": "audio", "id": id, "pcm16": s.pcm.base64EncodedString()]) }
            if s.endSentAt != nil { send(["type": "end", "id": id]) }
        }
    }

    private func exited(generation gen: Int) {
        if gen == generation {
            processExited()
        } else if gen == retiringGeneration {
            // 閒置重開的舊程序結束了：這時才開新程序，不讓兩份模型同時在記憶體裡（第 1 條）
            retiring = nil
            retiringGeneration = -1
            startProcess(light: true)
        }
    }

    /// 閒置重開（第 1 條）：舊程序標成退休（不再送訊息、結束不算當掉），SIGTERM，5 秒內沒結束就 SIGKILL。
    private func recycle() {
        guard let old = process else { return }
        let pid = old.pid
        retiring = old
        retiringGeneration = generation
        generation += 1  // 舊程序的輸出從此不處理
        process = nil
        readyAt = nil
        asrLoadedAt = nil
        idleSince = nil
        lateIDs.removeAll()  // 第 16 條：閒置重開之後才到的晚到結果不收
        setState(.recycling)
        emit(.idleRecycle(pid: pid))
        old.terminate()
        q.asyncAfter(deadline: .now() + Self.retireGrace) { [weak old] in old?.kill() }
    }

    private func processExited() {
        let wasReady = readyAt != nil
        process = nil
        readyAt = nil
        asrLoadedAt = nil
        lateIDs.removeAll()  // 第 16 條：程序結束後晚到的結果不會來了
        for id in order where sessions[id]?.endSentAt != nil {
            fail(id, wasReady ? "轉錄程序結束" : "轉錄程序啟動失敗")
        }
        if wasReady && !killedForTimeout { chargeCrashToFinalizes() }
        restartAfterDictation = false
        if !wasReady { startFailures += 1 }
        if startFailures >= Self.maxStartFailures {
            setState(.failed)
        } else {
            startProcess()
        }
    }

    private func send(_ msg: [String: Any]) {
        guard let process else { return }
        // 輕量程序收到需要語音模型的工作就會載入，之後閒置要重開才還得回去（第 1 條）
        if let type = msg["type"] as? String, type == "start" || type == "note_finalize" { recyclable = true }
        let data = try! JSONSerialization.data(withJSONObject: msg) + Data("\n".utf8)
        process.write(data)
    }

    private func handle(_ line: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let type = obj["type"] as? String else { return }
        switch type {
        case "ready":
            readyAt = now()
            // 沒帶 `asr_loaded`（舊版程序）照舊當成模型已載好
            if !light || obj["asr_loaded"] as? Bool ?? true { asrLoadedAt = readyAt }
            lastTick = now()
            startFailures = 0
            setState(.ready)
            if let pid = process?.pid { emit(.ready(pid: pid, light: light)) }
            sendPendingNoteWork()
            for r in speakerRequests { send(r.msg) }
        case "asr_loaded":
            asrLoadedAt = now()
            // 載入期間整理沒有進度是在等模型，不算（同 CONTRACT 2.3）；從載好起重新算
            for key in finalizeOrder { finalizes[key]?.idle = .zero }
            if let pid = process?.pid { emit(.asrLoaded(pid: pid)) }
        case "voice_sample":
            guard let id = obj["id"] as? String, takeRequest(id) != nil else { return }
            emit(.voiceSample(id: id, voiceprint: (obj["voiceprint"] as? [NSNumber])?.map(\.floatValue),
                              voicedSec: (obj["voiced_sec"] as? NSNumber)?.doubleValue ?? 0,
                              skipped: obj["skipped"] as? Bool ?? false, error: obj["error"] as? String))
        case "me_profile":
            guard let id = obj["id"] as? String, takeRequest(id) != nil else { return }
            do {
                emit(.meProfile(id: id, try JSONDecoder().decode(MeProfile.self, from: line)))
            } catch {
                emit(.meProfileFailed(id: id, reason: Self.voiceprintError, detail: "回覆格式不對：\(error)"))
            }
        case "final":
            guard let id = obj["id"] as? String else { return }
            if lateIDs.remove(id) != nil {
                // 第 16 條：照 id 對到逾時的那一次，不會被當成之後別次聽寫的結果
                do {
                    emit(LateFinal(id: id, final: try JSONDecoder().decode(Final.self, from: line), error: nil))
                } catch {
                    emit(LateFinal(id: id, final: nil, error: "轉錄結果格式不對"))
                }
                break
            }
            guard let s = sessions[id], let sent = s.endSentAt else { return }
            do {
                let final = try JSONDecoder().decode(Final.self, from: line)
                complete(s, final: final, latency: (now() - sent).milliseconds, error: nil)
            } catch {
                fail(id, "轉錄結果格式不對")
            }
        case "error":
            guard let id = obj["id"] as? String else { return }
            let message = (obj["message"] as? String) ?? "轉錄失敗"
            if let kind = takeRequest(id) {
                // 聲紋要求被回 error 是程序內部錯誤：當成這次沒算出來（呼叫端計入失敗次數，DECISIONS 41）
                if kind == "me_profile" {
                    emit(.meProfileFailed(id: id, reason: Self.voiceprintError, detail: message))
                } else {
                    emit(.voiceSample(id: id, voiceprint: nil, voicedSec: 0, skipped: false, error: Self.voiceprintError))
                }
            } else if sessions[id] != nil {
                fail(id, message)
            } else if lateIDs.remove(id) != nil {
                emit(LateFinal(id: id, final: nil, error: message))  // 逾時的那次後來也轉不出來：那筆維持「失敗」
            } else if finalizes[id] != nil {
                failFinalize(id, message)  // 程序明確回報整理錯誤：不重試（規格未定，見 DECISIONS-b1）
            } else if let (noteID, track) = Self.parseStreamID(id), notes[noteID] != nil {
                emit(.streamError(noteID: noteID, track: track, message: message))
            } else {
                fail(id, message)
            }
        case "segment":
            guard let id = obj["id"] as? String, let (noteID, track) = Self.parseStreamID(id),
                  let start = (obj["start_sec"] as? NSNumber)?.doubleValue,
                  let end = (obj["end_sec"] as? NSNumber)?.doubleValue, let text = obj["text"] as? String else { return }
            emit(.segment(noteID: noteID, track: track, segment: .init(track: track, startSec: start, endSec: end, text: text)))
        case "partial":
            guard let id = obj["id"] as? String, let (noteID, track) = Self.parseStreamID(id),
                  let start = (obj["start_sec"] as? NSNumber)?.doubleValue, let text = obj["text"] as? String else { return }
            emit(.partial(noteID: noteID, track: track, startSec: start, text: text,
                          inferMs: (obj["infer_ms"] as? NSNumber)?.intValue))
        case "live_gap":
            guard let id = obj["id"] as? String, let (noteID, track) = Self.parseStreamID(id),
                  let start = (obj["start_sec"] as? NSNumber)?.doubleValue,
                  let end = (obj["end_sec"] as? NSNumber)?.doubleValue else { return }
            emit(.liveGap(noteID: noteID, track: track, gap: .init(startSec: start, endSec: end)))
        case "note_progress":
            guard let id = obj["id"] as? String, let done = (obj["done_sec"] as? NSNumber)?.doubleValue,
                  let total = (obj["total_sec"] as? NSNumber)?.doubleValue else { return }
            // 任何一份的進度都代表程序活著；排隊中的整理不能因為前一份很久而被當成沒回應（規格未定，見 DECISIONS-b1）
            for key in finalizeOrder { finalizes[key]?.idle = .zero }
            finalizes[id]?.progressSeen = true
            noteActivityAfterEnd()
            emit(.progress(noteID: id, doneSec: done, totalSec: total))
        case "note_final":
            guard let id = obj["id"] as? String, finalizes[id] != nil else { return }
            struct Wire: Decodable {
                struct Group: Decodable {
                    let id: String
                    let personID: String?
                    enum CodingKeys: String, CodingKey { case id, personID = "person_id" }
                }
                struct Print: Decodable {
                    let voiceprint: [Float]
                    let voicedSec: Double
                    enum CodingKeys: String, CodingKey { case voiceprint, voicedSec = "voiced_sec" }
                }
                let segments: [Note.Segment]
                let echoDropped: Int?
                let latencyMs: Int?
                let speakerGroups: [Group]?
                let voiceprints: [Print?]?
                /// 有 `speaker_error` 這個 key（值可以是 null）才算這次有分說話者。
                let hasSpeakers: Bool
                let speakerError: String?
                enum CodingKeys: String, CodingKey {
                    case segments, echoDropped = "echo_dropped", latencyMs = "latency_ms"
                    case speakerGroups = "speaker_groups", voiceprints, speakerError = "speaker_error"
                }

                // 自動產生的解碼把 `"speaker_error": null` 跟沒有這個 key 都解成 nil，分不出「分說話者成功」與「沒分」，所以自己解
                init(from decoder: Decoder) throws {
                    let c = try decoder.container(keyedBy: CodingKeys.self)
                    segments = try c.decode([Note.Segment].self, forKey: .segments)
                    echoDropped = try c.decodeIfPresent(Int.self, forKey: .echoDropped)
                    latencyMs = try c.decodeIfPresent(Int.self, forKey: .latencyMs)
                    speakerGroups = try c.decodeIfPresent([Group].self, forKey: .speakerGroups)
                    voiceprints = try c.decodeIfPresent([Print?].self, forKey: .voiceprints)
                    hasSpeakers = c.contains(.speakerError)
                    speakerError = try c.decodeIfPresent(String.self, forKey: .speakerError)
                }

                var speakers: SpeakerFinalizeResult? {
                    guard hasSpeakers else { return nil }
                    let error = speakerError
                    let prints = zip(segments, voiceprints ?? []).map { seg, p in
                        NoteVoiceprints.Entry(track: seg.track, startSec: seg.startSec, endSec: seg.endSec,
                                              voiceprint: p?.voiceprint, voicedSec: p?.voicedSec ?? 0)
                    }
                    return SpeakerFinalizeResult(
                        groups: (speakerGroups ?? []).map { .init(id: $0.id, personID: $0.personID) },
                        voiceprints: prints, error: error)
                }
            }
            for key in finalizeOrder { finalizes[key]?.idle = .zero }
            noteActivityAfterEnd()
            guard let wire = try? JSONDecoder().decode(Wire.self, from: line) else {
                failFinalize(id, "整理結果格式不對")
                return
            }
            removeFinalize(id)
            emit(.finalized(noteID: id, segments: wire.segments, echoDropped: wire.echoDropped ?? 0,
                            latencyMs: wire.latencyMs ?? 0, speakers: wire.speakers))
        default:
            break
        }
        retryDeferredRestartIfIdle()
    }

    private func emit(_ event: NoteEvent) {
        let cb = onNote
        callbackQueue.async { cb?(event) }
    }

    private func emit(_ event: SpeakerEvent) {
        let cb = onSpeaker
        callbackQueue.async { cb?(event) }
    }

    private func emit(_ event: WorkerEvent) {
        let cb = onWorker
        callbackQueue.async { cb?(event) }
    }

    private func emit(_ late: LateFinal) {
        let cb = onLateFinal
        callbackQueue.async { cb?(late) }
    }

    /// 整理的進度或結果：已送出 end、在等 final 的聽寫從這一刻重新算逾時（第 16 條；送出 end 之前收到的不算）。
    private func noteActivityAfterEnd() {
        let t = now()
        for id in order where sessions[id]?.endSentAt != nil { sessions[id]!.noteActivityAt = t }
    }

    /// 收到回覆的聲紋要求從待送清單拿掉，回傳那個要求的訊息種類；不是等著的 id 回 nil。
    private func takeRequest(_ id: String) -> String? {
        guard let i = speakerRequests.firstIndex(where: { $0.id == id }) else { return nil }
        return speakerRequests.remove(at: i).msg["type"] as? String ?? ""
    }

    private func removeFinalize(_ id: String) {
        finalizes.removeValue(forKey: id)
        finalizeOrder.removeAll { $0 == id }
    }

    private func failFinalize(_ id: String, _ message: String) {
        removeFinalize(id)
        emit(.finalizeFailed(noteID: id, message: message))
    }

    /// 程序在整理中途結束（當掉）：算在已經開始整理的那幾份頭上，沒有就算在最早送出的那份（規格未定，見 DECISIONS-b1）。
    /// 第二次還是失敗就回報；其他排隊中的照樣重送。
    private func chargeCrashToFinalizes() {
        var charged = finalizeOrder.filter { finalizes[$0]?.progressSeen == true }
        if charged.isEmpty, let first = finalizeOrder.first(where: { finalizes[$0]?.sent == true }) { charged = [first] }
        for id in charged { retryOrFail(id, "轉錄程序結束") }
    }

    private func retryOrFail(_ id: String, _ message: String) {
        guard var job = finalizes[id] else { return }
        if job.attempts >= 2 {
            failFinalize(id, message)
        } else {
            job.attempts += 1
            job.idle = .zero
            job.progressSeen = false
            finalizes[id] = job
        }
    }

    /// 整理逾時要重啟程序時，如果有聽寫已送出 `end` 還沒收到 `final`，等那次 `final` 回來才重啟（2.4）。
    private func retryDeferredRestartIfIdle() {
        guard restartAfterDictation, !sessions.values.contains(where: { $0.endSentAt != nil }) else { return }
        restartAfterDictation = false
        killedForTimeout = true
        process?.kill()
    }

    private func checkTimeouts() {
        let now = self.now()
        let dt = now - lastTick
        lastTick = now
        guard readyAt != nil else { return }
        defer { checkIdle(now) }
        // 輕量程序按需載入期間沒有上限，跟完整模式啟動載入一樣；載入卡死只能靠程序結束（CONTRACT 2.3）
        guard let asrLoadedAt else { return }
        // 第 16 條：逾時那一刻有整理正在進行（已送出、還沒結果）就不殺程序，整理照常做；只在排隊、還沒送出的不算
        let finalizeRunning = finalizes.values.contains(where: \.sent)
        for id in order {
            guard let s = sessions[id], let sent = s.endSentAt,
                  dictationTimedOut(s, sent: sent, asrLoadedAt: asrLoadedAt, now: now) else { continue }
            fail(id, "轉錄逾時")
            guard finalizeRunning else {
                process?.kill()  // 結束處理會把其他已送出 end 的也算失敗，並重啟
                return
            }
            lateIDs.insert(id)  // 不殺程序：之後同 id 的 final 當晚到的結果
        }
        retryDeferredRestartIfIdle()  // 整理逾時正等這次聽寫回來才重啟：聽寫算失敗了，現在就重啟
        checkFinalizeTimeouts(elapsed: dt)
    }

    /// 錄音中、模型載入中不算逾時：從「送出 end」「語音模型載好」「送出 end 後最後一次整理進度或結果」三者最晚的那一刻
    /// 起算 30 秒＋錄音長度×0.5（CONTRACT 2.3、lean-memory 第 16 條）。整理進度最多延到送出 end 後 5 分鐘。
    private func dictationTimedOut(_ s: Session, sent: SuspendingClock.Instant, asrLoadedAt: SuspendingClock.Instant,
                                   now: SuspendingClock.Instant) -> Bool {
        let limit = Self.dictationTimeoutBase + WAV.duration(ofPCM16: s.pcm.count) * 0.5
        guard (now - max(sent, asrLoadedAt)).seconds > limit else { return false }
        if let activity = s.noteActivityAt, (now - activity).seconds <= limit, now - sent < Self.maxDictationWait {
            return false
        }
        return true
    }

    /// 工作＝聽寫（開始到結果回來，含「點一下、等第二下」）、開著的筆記串流、排隊或進行中的整理、等回覆的聲紋要求（第 1 條）。
    private var hasWork: Bool { !sessions.isEmpty || !notes.isEmpty || !finalizes.isEmpty || !speakerRequests.isEmpty }

    /// 就緒、可以重開、沒有工作時開始算；有工作就停，等全部結果回來再從頭算（第 1 條）。
    private func checkIdle(_ now: SuspendingClock.Instant) {
        guard readyAt != nil, recyclable, !hasWork, !restartAfterDictation else {
            idleSince = nil
            return
        }
        guard let since = idleSince else {
            idleSince = now
            return
        }
        if now - since >= idleRecycleAfter { recycle() }
    }

    /// 整理逾時（2.4）：沒進度的時間累加，聽寫進行中（`start` 到 `final`）的時間不計。
    private func checkFinalizeTimeouts(elapsed: Duration) {
        guard !restartAfterDictation else { return }
        if sessions.isEmpty {
            for id in finalizeOrder where finalizes[id]?.sent == true { finalizes[id]!.idle += elapsed }
        }
        let timedOut = finalizeOrder.filter { (finalizes[$0]?.idle ?? .zero) >= finalizeTimeout }
        guard !timedOut.isEmpty else { return }
        for id in timedOut { retryOrFail(id, "整理逐字稿逾時") }
        if sessions.values.contains(where: { $0.endSentAt != nil }) {
            restartAfterDictation = true
        } else {
            killedForTimeout = true
            process?.kill()
        }
    }

    private func fail(_ id: String, _ message: String) {
        guard let s = sessions[id] else { return }
        complete(s, final: nil, latency: nil, error: message)
    }

    private func complete(_ s: Session, final: Final?, latency: Int?, error: String?) {
        sessions.removeValue(forKey: s.id)
        order.removeAll { $0 == s.id }
        let outcome = Outcome(id: s.id, createdAt: s.createdAt, mode: s.mode, pcm16: s.pcm, frontApp: s.frontApp,
                              final: final, appLatencyMs: latency, error: error)
        let cb = onOutcome
        callbackQueue.async { cb?(outcome) }
    }
}

/// 一個轉錄程序子程序。stdout 一行一行回呼，結束時回呼一次；回呼都在指定的 queue 上。
private final class WorkerProcess: @unchecked Sendable {
    private let proc = Process()
    private let stdin: FileHandle
    /// 寫 stdin 用自己的佇列：程序卡住不讀時，管道（64KB）一滿寫入就會卡住；
    /// 在 Transcriber 的佇列上寫會連逾時判斷一起卡住，逾時就永遠不觸發（lean-memory DECISIONS 81）。
    private let writer = DispatchQueue(label: "saycaret.worker.stdin")
    private var buffer = Data()

    init(python: URL, script: URL, light: Bool, log: URL?, queue: DispatchQueue,
         onLine: @escaping (Data) -> Void, onExit: @escaping () -> Void) throws {
        proc.executableURL = python
        proc.arguments = [script.path] + (light ? ["--light"] : [])
        var env = ProcessInfo.processInfo.environment
        env["PYTHONUNBUFFERED"] = "1"
        proc.environment = env
        let inPipe = Pipe(), outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = try Self.logHandle(log)
        stdin = inPipe.fileHandleForWriting
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            guard !chunk.isEmpty else { h.readabilityHandler = nil; return }
            queue.async {
                guard let self else { return }
                self.buffer.append(chunk)
                while let nl = self.buffer.firstIndex(of: 0x0A) {
                    let line = self.buffer[self.buffer.startIndex..<nl]
                    self.buffer.removeSubrange(self.buffer.startIndex...nl)
                    if !line.isEmpty { onLine(Data(line)) }
                }
            }
        }
        proc.terminationHandler = { _ in queue.async { onExit() } }
        try proc.run()
    }

    var pid: Int32 { proc.processIdentifier }

    private static func logHandle(_ url: URL?) throws -> FileHandle {
        guard let url else { return .standardError }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        LogFile.rotateIfNeeded(url)  // lean-memory 第 10 條：每次開轉錄程序前檢查
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        let h = try FileHandle(forWritingTo: url)
        h.seekToEndOfFile()
        return h
    }

    func write(_ data: Data) {
        // 程序已經結束時寫入會失敗（SIGPIPE 已忽略）；不用處理，terminationHandler 會接手。
        // 卡住的寫入在程序被殺掉時會失敗返回，後面排隊的也一樣
        writer.async { [stdin] in try? stdin.write(contentsOf: data) }
    }

    func kill() {
        if proc.isRunning { Darwin.kill(proc.processIdentifier, SIGKILL) }
    }

    func terminate() {
        if proc.isRunning { Darwin.kill(proc.processIdentifier, SIGTERM) }
    }
}

private extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
    var milliseconds: Int { Int((seconds * 1000).rounded()) }
}

/// `note_finalize` 的 `speakers`（speakers 第 7 條）：「我」的聲紋與是否已學好、記住的人（id、名字、樣本）。
public struct FinalizeSpeakers: Equatable, Sendable {
    public struct Person: Equatable, Sendable {
        public var id: String
        public var name: String
        public var samples: [[Float]]
        public init(id: String, name: String, samples: [[Float]]) { self.id = id; self.name = name; self.samples = samples }
    }

    /// 「我」的聲紋；不是「已學好」就是 nil（整理時麥克風那軌全標「我」）。
    public var me: [Float]?
    public var people: [Person]

    public init(me: [Float]?, people: [Person]) { self.me = me; self.people = people }

    /// 用目前的「我」與記住的人組出來（沒有樣本的人不送，轉錄程序也沒辦法比）。
    public init(me: MeVoice, people: [KnownPerson]) {
        self.me = me.learnedVoiceprint
        self.people = people.filter { !$0.samples.isEmpty }.map { Person(id: $0.id, name: $0.name, samples: $0.samples.map(\.voiceprint)) }
    }

    var json: [String: Any] {
        [
            "me": me.map { ["voiceprint": $0.map(Double.init), "learned": true] as [String: Any] } ?? NSNull(),
            "people": people.map { ["id": $0.id, "name": $0.name, "samples": $0.samples.map { $0.map(Double.init) }] },
        ]
    }

    static func sampleJSON(_ s: VoiceSample) -> [String: Any] {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return ["voiceprint": s.voiceprint.map(Double.init), "voiced_sec": s.voicedSec,
                "recorded_at": f.string(from: s.recordedAt)]
    }
}
