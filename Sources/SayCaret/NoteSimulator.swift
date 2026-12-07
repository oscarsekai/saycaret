import AVFoundation
import Foundation
import SayCaretCore

/// 筆記模擬模式（CONTRACT 3.5）。
///
/// `SayCaret --simulate-note [--me <wav>] [--them <wav>] [--realtime] [--notes-dir <dir>] [--dictate-before-note <json>]
///  [--dictate-list <json>] [--dictate-during-finalize <json>] [--kill-worker-at <秒>] [--quit-at <秒>]
///  [--kill-app-after-progress] [--provider codex|claude|antigravity --provider-path <路徑>]`
/// `SayCaret --recover-notes [--notes-dir <dir>]`
///
/// 兩個檔各自當麥克風（取第一聲道）和電腦聲音（立體聲、走混音模式），經跟真的錄音一樣的格式轉換、`NoteIngest` 寫檔、
/// 送轉錄程序，開始、結束、會後整理、摘要走 `NoteController` 同一條路。跳過膠囊、視窗、快捷鍵、權限、tap 健康檢查。
/// 沒給的那一軌當全是靜音。灰字預設打開。stdout 結束時印一行 JSON；成功 exit 0，轉錄失敗 exit 1，參數錯誤 exit 2。
enum NoteSimulator {
    /// 整個程序期間都要活著（所有回呼都用 weak self）。
    nonisolated(unsafe) private static var retained: Any?

    struct Dictation: Decodable { let wav: String; let at: Double }

    struct Options {
        var me: URL?
        var them: URL?
        var realtime = false
        var notesDir: URL
        var dictateBefore: [URL] = []
        var dictateList: [(wav: URL, at: Double)] = []
        var dictateDuring: [URL] = []
        var killWorkerAt: Double?
        var quitAt: Double?
        var killAppAfterProgress = false
        var provider: ProviderKind?
        var providerPath: String?
        var idleRecycleAfter = Transcriber.defaultIdleRecycleAfter
    }

    static func run(_ args: [String]) -> Never {
        let opts = parse(args)
        check()
        MainActor.assumeIsolated { let r = SimulatedNote(opts); retained = r; r.begin() }
        RunLoop.main.run()
        exit(0)
    }

    static func recover(_ args: [String]) -> Never {
        let dir = value("--notes-dir", args).map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? Paths.support.appendingPathComponent("notes")
        check()
        let idle = Simulator.idleRecycleAfter(args)
        MainActor.assumeIsolated { let r = Recovery(dir, idleRecycleAfter: idle); retained = r; r.begin() }
        RunLoop.main.run()
        exit(0)
    }

    // MARK: 參數

    private static func check() {
        let missing = Paths.missingFiles()
        if !missing.isEmpty { die("缺檔案：\(missing.joined(separator: "、"))") }
    }

    private static func value(_ flag: String, _ args: [String]) -> String? {
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    private static func list(_ flag: String, _ args: [String]) -> [URL] {
        guard let s = value(flag, args) else { return [] }
        guard let arr = try? JSONDecoder().decode([String].self, from: Data(s.utf8)) else { die("\(flag) 要是 JSON 字串陣列") }
        return arr.map { URL(fileURLWithPath: $0) }
    }

    static func parse(_ args: [String]) -> Options {
        let dir = value("--notes-dir", args).map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("saycaret-notes-\(UUID().uuidString)")
        var o = Options(notesDir: dir)
        o.me = value("--me", args).map { URL(fileURLWithPath: $0) }
        o.them = value("--them", args).map { URL(fileURLWithPath: $0) }
        if o.me == nil, o.them == nil { die("--me 和 --them 至少要給一個") }
        o.realtime = args.contains("--realtime")
        o.dictateBefore = list("--dictate-before-note", args)
        o.dictateDuring = list("--dictate-during-finalize", args)
        if let s = value("--dictate-list", args) {
            guard let arr = try? JSONDecoder().decode([Dictation].self, from: Data(s.utf8)) else {
                die("--dictate-list 要是 [{\"wav\": …, \"at\": 秒}, …]")
            }
            o.dictateList = arr.map { (URL(fileURLWithPath: $0.wav), $0.at) }.sorted { $0.at < $1.at }
            // 相鄰兩段 at 間隔要 ≥ 前一段長度＋5 秒（3.5）
            for (a, b) in zip(o.dictateList, o.dictateList.dropFirst()) {
                guard let len = duration(a.wav) else { die("讀不了錄音檔：\(a.wav.path)") }
                if b.at - a.at < len + 5 { die("--dictate-list 相鄰兩段間隔要 ≥ 前一段長度＋5 秒（\(a.wav.lastPathComponent)）") }
            }
        }
        o.killWorkerAt = value("--kill-worker-at", args).flatMap(Double.init)
        o.quitAt = value("--quit-at", args).flatMap(Double.init)
        o.killAppAfterProgress = args.contains("--kill-app-after-progress")
        o.idleRecycleAfter = Simulator.idleRecycleAfter(args)
        if let p = value("--provider", args) {
            guard let k = ProviderKind(rawValue: p) else { die("--provider 要是 codex、claude 或 antigravity") }
            o.provider = k
            o.providerPath = value("--provider-path", args)
        }
        return o
    }

    static func duration(_ url: URL) -> Double? {
        guard let f = try? AVAudioFile(forReading: url) else { return nil }
        return Double(f.length) / f.processingFormat.sampleRate
    }

    /// 錄音檔 → 48kHz 單聲道 float（跟麥克風一樣的硬體格式）。
    static func read48kMono(_ url: URL) throws -> AVAudioPCMBuffer {
        let file = try AVAudioFile(forReading: url)
        let src = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: src)
        let dstFormat = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
        let conv = AVAudioConverter(from: src.format, to: dstFormat)!
        let cap = AVAudioFrameCount(Double(src.frameLength) * 48000 / src.format.sampleRate) + 1024
        let dst = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: cap)!
        var fed = false
        var err: NSError?
        _ = conv.convert(to: dst, error: &err) { _, status in
            if fed { status.pointee = .endOfStream; return nil }
            fed = true
            status.pointee = .haveData
            return src
        }
        if let err { throw err }
        return dst
    }

    static func die(_ msg: String) -> Never {
        FileHandle.standardError.write(Data((msg + "\n").utf8))
        exit(2)
    }

    static func printJSON(_ obj: [String: Any]) {
        let line = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])
        FileHandle.standardOutput.write(line + Data("\n".utf8))
    }
}

// MARK: - 檔案餵的音訊來源

/// 錄音檔一次讀一小塊、轉成 48kHz 單聲道 float（跟麥克風一樣的硬體格式）。整檔讀進記憶體的話 1 小時兩軌約 1.4GB，
/// 會蓋掉 T25 要量的記憶體（DECISIONS 主控第 11 條），所以邊餵邊讀，記憶體不隨檔案長度成長。
/// 錯誤：開檔、讀檔、轉換失敗時丟出。
private final class ChunkedAudioReader {
    static let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
    private let file: AVAudioFile
    private let converter: AVAudioConverter
    private let src: AVAudioPCMBuffer
    private var pending: [Float] = []
    private var ended = false

    init(_ url: URL) throws {
        file = try AVAudioFile(forReading: url)
        guard let c = AVAudioConverter(from: file.processingFormat, to: Self.format),
              let b = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192) else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path])
        }
        converter = c
        src = b
    }

    /// 讀完而且沒有剩下還沒交出去的樣本。
    var isDone: Bool { ended && pending.isEmpty }

    /// 下 `n` 個樣本寫進 `out`；檔案讀完後不足的部分是 0。
    func read(_ n: Int, into out: UnsafeMutablePointer<Float>) throws {
        while pending.count < n, !ended { try convertMore() }
        let m = min(n, pending.count)
        pending.withUnsafeBufferPointer { out.update(from: $0.baseAddress!, count: m) }
        if m < n { (out + m).update(repeating: 0, count: n - m) }
        pending.removeFirst(m)
    }

    private func convertMore() throws {
        let dst = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: 9600)!
        var readError: Error?
        var convError: NSError?
        let status = converter.convert(to: dst, error: &convError) { [file, src] _, st in
            if file.framePosition >= file.length { st.pointee = .endOfStream; return nil }
            do {
                try file.read(into: src, frameCount: src.frameCapacity)
            } catch {
                readError = error
                st.pointee = .endOfStream
                return nil
            }
            st.pointee = .haveData
            return src
        }
        if let readError { throw readError }
        if status == .error { throw convError ?? CocoaError(.fileReadUnknown) }
        pending.append(contentsOf: UnsafeBufferPointer(start: dst.floatChannelData![0], count: Int(dst.frameLength)))
        if status == .endOfStream { ended = true }
    }
}

/// 把兩個錄音檔當成麥克風和 tap：0.1 秒一塊硬體格式的音訊，走 `AudioPipeline`（tap 那軌是立體聲、混音模式）再進 `NoteIngest`。
/// 沒給的那一軌、或比較短那一軌讀完之後是靜音；兩軌都讀完就結束。讀檔失敗照參數錯誤結束（exit 2，不能當成靜音繼續）。
@MainActor
final class FileSource: NoteAudioSource {
    var onHint: ((Hint) -> Void)?
    var onTracks: ((NoteTracksAvailable) -> Void)?
    var onRequestStop: (() -> Void)?
    var onLevel: ((Note.Track, Float) -> Void)?
    var onTimeline: ((Double) -> Void)?
    /// 每餵一塊（0.1 秒）呼叫，參數是已餵出的音訊秒數。
    var onFed: ((Double) -> Void)?
    /// 兩個檔都餵完。
    var onEnd: (() -> Void)?

    private let ingest: NoteIngest
    private let me: (url: URL, reader: ChunkedAudioReader)?
    private let them: (url: URL, reader: ChunkedAudioReader)?
    private let realtime: Bool
    private var task: Task<Void, Never>?
    private(set) var fedSec = 0.0

    init(ingest: NoteIngest, me: URL?, them: URL?, realtime: Bool) {
        self.ingest = ingest
        self.me = me.map { ($0, Self.open($0)) }
        self.them = them.map { ($0, Self.open($0)) }
        self.realtime = realtime
    }

    private static func open(_ url: URL) -> ChunkedAudioReader {
        do { return try ChunkedAudioReader(url) } catch { NoteSimulator.die("讀不了錄音檔：\(url.path)（\(error)）") }
    }

    func start() async -> NoteRecorder.Started? {
        task = Task { @MainActor [self] in await feed() }
        return .init(tracks: .both)
    }

    func stop() -> NoteIngest.Summary {
        task?.cancel()
        return ingest.finish()
    }

    func dictationBegan() { ingest.dictationBegan() }
    func dictationEnded(discarded: Bool) { ingest.dictationEnded(discarded: discarded) }
    func retryMic() {}

    private func feed() async {
        let block = 4800  // 48kHz 下 0.1 秒
        let meFormat = ChunkedAudioReader.format
        let themFormat = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let mePipe = AudioPipeline(inputFormat: meFormat)!
        let themPipe = AudioPipeline(inputFormat: themFormat, mixToMono: true)!
        let start = ContinuousClock.now
        var offset = 0
        var k = 0
        while !Task.isCancelled, !(me?.reader.isDone ?? true) || !(them?.reader.isDone ?? true) {
            if realtime {
                k += 1
                try? await Task.sleep(until: start + .milliseconds(100 * k), clock: .continuous)
            } else {
                await Task.yield()
            }
            for c in mePipe.push(piece(me, block, meFormat, channels: 1)) { ingest.push(.me, c) }
            for c in themPipe.push(piece(them, block, themFormat, channels: 2)) { ingest.push(.them, c) }
            offset += block
            fedSec = Double(offset) / 48000
            onFed?(fedSec)
            onTimeline?(fedSec)
        }
        guard !Task.isCancelled else { return }
        if let rest = mePipe.flush() { ingest.push(.me, rest) }
        if let rest = themPipe.flush() { ingest.push(.them, rest) }
        onEnd?()
    }

    /// 來源的下一段（每個聲道都放同一份單聲道）；沒給的軌或讀完之後是靜音。
    private func piece(_ src: (url: URL, reader: ChunkedAudioReader)?, _ n: Int, _ format: AVAudioFormat,
                       channels: Int) -> AVAudioPCMBuffer {
        let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n))!
        out.frameLength = AVAudioFrameCount(n)
        let ch = out.floatChannelData!
        guard let src else {
            for c in 0..<channels { ch[c].update(repeating: 0, count: n) }
            return out
        }
        do { try src.reader.read(n, into: ch[0]) } catch { NoteSimulator.die("讀不了錄音檔：\(src.url.path)（\(error)）") }
        for c in 1..<max(channels, 1) { ch[c].update(from: ch[0], count: n) }
        return out
    }
}

// MARK: - 一次模擬

@MainActor
private final class SimulatedNote {
    private let opts: NoteSimulator.Options
    private let transcriber: Transcriber
    private let controller: NoteController
    private let notesDir: URL
    private var source: FileSource?
    private var ready: CheckedContinuation<Void, Never>?
    private var workerReady = false
    private let dictations = SimulatedDictation()

    // 量測
    private var segmentLatencies: [Double] = []
    private var partialTimes: [String: [TimeInterval]] = [:]  // "軌/段開始" → 收到的時間
    private var partialInferMs: [Int] = []  // 每次灰字 ASR 花的時間（T20 門檻的「單次」）
    private var dictLatencies: [String: [Int]] = ["before_note": [], "during_note": [], "during_finalize": []]
    private var stopAt: ContinuousClock.Instant?
    private var finalizeSec: Double?
    private var finalizeLatencyMs: Int?
    private var failed: String?
    private var progressSeen = false
    private var nextDictation = 0
    private var noteID: String?
    private var done = false
    private var quitting = false

    init(_ opts: NoteSimulator.Options) {
        self.opts = opts
        notesDir = opts.notesDir
        let q = DispatchQueue.main
        transcriber = Transcriber(workerLog: nil, callbackQueue: q, idleRecycleAfter: opts.idleRecycleAfter)
        // 模擬模式用獨立的 UserDefaults，不碰使用者的設定；整理完自動產生摘要的條件在這裡直接滿足（不跳確認）
        let defaults = UserDefaults(suiteName: "saycaret-sim-\(UUID().uuidString)")!
        let settings = NoteSettings(defaults: defaults)
        if let kind = opts.provider {
            settings.defaultProvider = kind
            settings.setPath(kind, opts.providerPath)
            settings.confirm(kind)
        }
        controller = NoteController(store: NoteStore(root: opts.notesDir), transcriber: transcriber, settings: settings,
                                    speakers: SpeakerLibrary.simulation(notesDir: opts.notesDir, transcriber: transcriber))
    }

    func begin() {
        try? FileManager.default.createDirectory(at: notesDir, withIntermediateDirectories: true)
        transcriber.onState = { [weak self] state in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.controller.workerStateChanged(state)
                    if state == .ready { self.workerReady = true; self.ready?.resume(); self.ready = nil }
                    if state == .failed { NoteSimulator.die("轉錄程序連續 \(Transcriber.maxStartFailures) 次啟動失敗") }
                }
            }
        }
        transcriber.onOutcome = { [weak self] o in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.dictations.received(o)
                }
            }
        }
        controller.onNoteEvent = { [weak self] e in self?.noteEvent(e) }
        controller.makeSource = { [weak self] _, ingest, _ in
            let src = FileSource(ingest: ingest, me: self?.opts.me, them: self?.opts.them, realtime: self?.opts.realtime ?? false)
            src.onFed = { [weak self] sec in self?.fed(sec) }
            src.onEnd = { [weak self] in Task { @MainActor in await self?.endOfAudio() } }
            self?.source = src
            return src
        }
        signal(SIGTERM, SIG_IGN)
        let sig = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        sig.setEventHandler { [weak self] in Task { @MainActor in await self?.generalQuit() } }
        sig.resume()
        keepAlive = sig
        transcriber.launch()
        Task { @MainActor in await self.run() }
    }

    private var keepAlive: Any?

    private func run() async {
        if !workerReady { await withCheckedContinuation { ready = $0 } }
        // 筆記開始前的聽寫（每段等 final 回來後隔 2 秒再下一段）
        for wav in opts.dictateBefore {
            if let ms = await dictate(wav) { dictLatencies["before_note"]!.append(ms) }
            try? await Task.sleep(for: .seconds(2))
        }
        controller.onHint = { AppLog.write("模擬模式提示卡：\($0)") }
        guard await controller.start() else { finish(failed: "筆記開始失敗") }
        noteID = controller.recording?.id
        transcriber.setNotePartials(noteID!, on: true)  // 灰字預設打開（模擬視窗開著）
    }

    // 每餵 0.1 秒：排程聽寫、殺程序、一般結束
    private func fed(_ sec: Double) {
        if let t = opts.killWorkerAt, sec >= t, !killedWorker {
            killedWorker = true
            transcriber.killWorker()
        }
        if nextDictation < opts.dictateList.count, sec >= opts.dictateList[nextDictation].at {
            let wav = opts.dictateList[nextDictation].wav
            nextDictation += 1
            Task { @MainActor in
                // 聽寫的第一下按下 → 筆記「我」那一軌暫存；有結果（final）→ 當成送出
                controller.dictationBegan()
                if let ms = await dictate(wav) { dictLatencies["during_note"]!.append(ms) }
                controller.dictationEnded(discarded: false)
            }
        }
        if let q = opts.quitAt, sec >= q, !quitting { Task { @MainActor in await generalQuit() } }
    }

    private var killedWorker = false

    private func endOfAudio() async {
        guard !quitting else { return }
        stopAt = .now
        guard await controller.stop() else { return }
        // 之後等整理完成（note_final／失敗）
    }

    /// 決策 10 的一般結束：錄音中的筆記照「結束」處理到寫完檔頭、`finalizing`，不等整理就退出。
    private func generalQuit() async {
        guard !quitting else { return }
        quitting = true
        await controller.prepareForTermination()
        report(exitCode: 0, quit: true)
    }

    private func noteEvent(_ e: Transcriber.NoteEvent) {
        switch e {
        case .segment(_, _, let seg):
            if let src = source { segmentLatencies.append(max(0, src.fedSec - seg.endSec)) }
        case .partial(_, let track, let start, _, let inferMs):
            partialTimes["\(track.rawValue)/\(start)", default: []].append(ProcessInfo.processInfo.systemUptime)
            if let inferMs { partialInferMs.append(inferMs) }  // 程序沒帶就略過
        case .progress:
            if !progressSeen {
                progressSeen = true
                if opts.killAppAfterProgress { abort() }  // 模擬整理中當掉
                if !opts.dictateDuring.isEmpty {
                    Task { @MainActor in
                        for wav in opts.dictateDuring {
                            if let ms = await dictate(wav) { dictLatencies["during_finalize"]!.append(ms) }
                            try? await Task.sleep(for: .seconds(2))
                        }
                    }
                }
            }
        case .finalized(_, _, _, let latency, _):
            finalizeLatencyMs = latency
            if let s = stopAt { finalizeSec = Double((ContinuousClock.now - s).components.seconds) }
            Task { @MainActor in await afterFinalized() }
        case .finalizeFailed(_, let message):
            failed = message
            Task { @MainActor in report(exitCode: 1) }
        case .liveGap, .streamError: break
        }
    }

    /// 整理完：有指定提供者就等摘要寫回（模擬模式不跳確認，controller 自己自動產生）。
    private func afterFinalized() async {
        guard let id = noteID else { return }
        if opts.provider != nil {
            for _ in 0..<7200 {  // 最久等 2 小時
                try? await Task.sleep(for: .seconds(1))
                let n = controller.note(id)
                if n?.summary != nil || n?.summaryError != nil { break }
            }
        } else {
            try? await Task.sleep(for: .milliseconds(500))
        }
        // 等已排的寫入做完（整理結果、放鎖）
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in controller.enqueue { c.resume() } }
        // 整理中的聽寫要等完
        while dictations.pending > 0 { try? await Task.sleep(for: .milliseconds(200)) }
        report(exitCode: 0)
    }

    /// 一次聽寫（自己的 engine 模擬：獨立的 `AudioPipeline`、即時速度，3.5）。回傳 app 端放開後延遲（ms）。
    private func dictate(_ wav: URL) async -> Int? {
        await dictations.run(wav, on: transcriber).appLatencyMs
    }

    private func finish(failed message: String) -> Never {
        failed = message
        report(exitCode: 1)
        exit(1)
    }

    private func report(exitCode: Int32, quit: Bool = false) {
        guard !done else { return }
        done = true
        var intervals: [Double] = []
        for (_, times) in partialTimes { intervals += zip(times.dropFirst(), times).map { $0 - $1 } }
        let note = noteID.flatMap { controller.store.read($0) }
        var obj: [String: Any] = [
            "note_path": noteID.map { controller.store.folder($0).appendingPathComponent("note.json").path } as Any? ?? NSNull(),
            "status": note?.status.rawValue as Any? ?? NSNull(),
            "transcript_source": note?.transcriptSource.rawValue as Any? ?? NSNull(),
            "interrupted": note?.interrupted as Any? ?? NSNull(),
            "echo_dropped": note?.echoDropped as Any? ?? NSNull(),
            "segment_count": note?.segments.count as Any? ?? NSNull(),
            "segment_latencies_sec": segmentLatencies.map { NSDecimalNumber(string: String(format: "%.2f", $0)) },
            "partial_intervals_sec": intervals.map { NSDecimalNumber(string: String(format: "%.2f", $0)) },
            "partial_infer_ms": partialInferMs,
            "finalize_sec": finalizeSec as Any? ?? NSNull(),
            "finalize_latency_ms": finalizeLatencyMs as Any? ?? NSNull(),
            "dictation_latency_ms": dictLatencies,
            "summary_provider": note?.summary?.provider.rawValue as Any? ?? NSNull(),
            "summary_error": note?.summaryError as Any? ?? NSNull(),
            "error": (failed ?? note?.finalizeError) as Any? ?? NSNull(),
            "quit": quit,
        ]
        if let n = note {
            obj["finalize_error"] = n.finalizeError as Any? ?? NSNull()
            // 驗收修正 3-C：即時版「我」那軌畫面上顯示幾段、藏了哪些
            let live = n.transcriptSource == .final ? n.liveSegments : n.segments
            let hidden = LiveEcho.hidden(live)
            obj["live_me_shown"] = live.indices.filter { live[$0].track == .me && !hidden.contains($0) }.count
            obj["live_me_hidden"] = hidden.sorted().map { live[$0].text }
        }
        NoteSimulator.printJSON(obj)
        exit(failed != nil || note?.finalizeError != nil ? 1 : exitCode)
    }
}

// MARK: - 啟動接手

/// `--recover-notes`：跑一次決策 10 的啟動接手流程，等整理完就結束。
@MainActor
private final class Recovery {
    private let dir: URL
    private let transcriber: Transcriber
    private let controller: NoteController

    init(_ dir: URL, idleRecycleAfter: Duration) {
        self.dir = dir
        transcriber = Transcriber(workerLog: nil, callbackQueue: .main, idleRecycleAfter: idleRecycleAfter)
        let settings = NoteSettings(defaults: UserDefaults(suiteName: "saycaret-sim-\(UUID().uuidString)")!)
        controller = NoteController(store: NoteStore(root: dir), transcriber: transcriber, settings: settings,
                                    speakers: SpeakerLibrary.simulation(notesDir: dir, transcriber: transcriber))
    }

    func begin() {
        transcriber.onState = { [weak self] s in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                self?.controller.workerStateChanged(s)
                if s == .failed { NoteSimulator.die("轉錄程序連續 \(Transcriber.maxStartFailures) 次啟動失敗") }
            } }
        }
        transcriber.launch()
        Task { @MainActor in
            await controller.recoverOnLaunch()
            // 等所有接手的整理做完（持有的筆記都放鎖了）
            while !controller.heldIDs.isEmpty { try? await Task.sleep(for: .milliseconds(500)) }
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in controller.enqueue { c.resume() } }
            let notes = controller.store.load()
            let rows: [[String: Any]] = notes.map {
                ["id": $0.id, "status": $0.status.rawValue, "interrupted": $0.interrupted,
                 "transcript_source": $0.transcriptSource.rawValue, "duration_sec": $0.durationSec,
                 "finalize_error": $0.finalizeError as Any? ?? NSNull(), "segments": $0.segments.count]
            }
            NoteSimulator.printJSON(["notes": rows])
            exit(notes.contains { $0.finalizeError != nil } ? 1 : 0)
        }
    }
}
