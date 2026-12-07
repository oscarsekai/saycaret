import AVFoundation
import Foundation
import SayCaretCore

/// 模擬模式（CONTRACT 決策 18）：把錄音檔當成麥克風餵進 app，除了熱鍵和貼上，其他路徑跟真的錄音一樣。
///
/// `SayCaret --simulate <wav> [--locked] [--realtime] [--history-dir <dir>] [--kill-worker-after-end] [--start-before-ready]
/// [--idle-recycle-sec <秒>]`
/// stdout 每次轉錄印一行 JSON；成功 exit 0，轉錄失敗 exit 1，參數或檔案錯誤 exit 2。
///
/// 時間上限與沒聲音自動停（本包 2.6）：模擬的時鐘是「已餵出的音訊長度」，不需要 `--realtime`。一律套用 1200 秒上限；
/// `--locked` 時當成鎖定錄音，另外套用 2 分鐘沒聲音自動停。停下時不再餵音訊、送 `end`。
enum Simulator {
    struct Options {
        var file: URL
        var realtime = false
        var historyDir: URL?
        var killWorkerAfterEnd = false
        var startBeforeReady = false
        var locked = false
    }

    /// 這次模擬怎麼結束（stop 是 nil＝檔案餵完）。
    struct Ending {
        var stop: DictationPolicy.StopReason?
        var voicedMs = 0
        var lastVoicedMs: Int?

        /// stdout 的 `end_reason`。
        var reasonCode: String {
            switch stop {
            case nil: "eof"
            case .limit: "max_duration"
            case .silence: "silence"
            }
        }

        /// 這次會跳的提示卡（stdout 的 `hint` 代號）；有沒有聲音的條件同 app 的 `Hint.silence(voiced: voicedMs > 0)`。
        var hintCode: String? {
            switch stop {
            case nil: nil
            case .limit: "limit_reached"
            case .silence: voicedMs > 0 ? "silence_voiced" : "silence_empty"
            }
        }
    }

    static func parse(_ args: [String]) -> Options? {
        guard let i = args.firstIndex(of: "--simulate"), i + 1 < args.count else { return nil }
        var o = Options(file: URL(fileURLWithPath: args[i + 1]))
        o.realtime = args.contains("--realtime")
        o.killWorkerAfterEnd = args.contains("--kill-worker-after-end")
        o.startBeforeReady = args.contains("--start-before-ready")
        o.locked = args.contains("--locked")
        if let h = args.firstIndex(of: "--history-dir"), h + 1 < args.count {
            o.historyDir = URL(fileURLWithPath: args[h + 1])
        }
        return o
    }

    static func run(_ args: [String]) -> Never {
        guard let opts = parse(args) else {
            die("用法：SayCaret --simulate <wav> [--locked] [--realtime] [--history-dir <dir>]")
        }
        let missing = Paths.missingFiles()
        if !missing.isEmpty { die("缺檔案：\(missing.joined(separator: "、"))") }
        let input: AVAudioPCMBuffer
        do { input = try readAs48kMono(opts.file) } catch { die("讀不了錄音檔：\(error.localizedDescription)") }

        let store = HistoryStore(root: opts.historyDir ?? Paths.history)
        let q = DispatchQueue(label: "saycaret.simulate")
        let transcriber = Transcriber(workerLog: nil, callbackQueue: q, idleRecycleAfter: idleRecycleAfter(args))
        let ready = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var outcome: Transcriber.Outcome?
        transcriber.onState = { state in
            if state == .ready { ready.signal() }
            if state == .failed { die("轉錄程序連續 \(Transcriber.maxStartFailures) 次啟動失敗") }
        }
        transcriber.onOutcome = { o in outcome = o; done.signal() }
        transcriber.launch()

        func once(kill: Bool) -> Bool {
            let ending = feed(input, into: transcriber, realtime: opts.realtime, locked: opts.locked, kill: kill)
            done.wait()
            return report(outcome!, ending: ending, store: store)
        }

        if !opts.startBeforeReady { ready.wait() }
        let ok = once(kill: opts.killWorkerAfterEnd)
        if opts.killWorkerAfterEnd {
            // 預期第一次失敗；重啟後的程序要能正常轉錄（T12）
            ready.wait()
            exit(once(kill: false) && !ok ? 0 : 1)
        }
        exit(ok ? 0 : 1)
    }

    /// 照麥克風的節奏餵：AVAudioEngine 的 tap 大約每 0.1 秒給一塊硬體格式（48kHz float）的音訊。
    private static func feed(_ input: AVAudioPCMBuffer, into t: Transcriber, realtime: Bool, locked: Bool,
                             kill: Bool) -> Ending {
        let pipeline = AudioPipeline(inputFormat: input.format)!
        let id = t.begin(mode: .simulate)
        let session = DictationSession(id: id, locked: locked)
        var ending = Ending()
        let block = AVAudioFrameCount(input.format.sampleRate / 10)
        let start = Date()
        var offset: AVAudioFrameCount = 0
        var k = 0
        while offset < input.frameLength {
            let n = min(block, input.frameLength - offset)
            let piece = AVAudioPCMBuffer(pcmFormat: input.format, frameCapacity: n)!
            piece.frameLength = n
            memcpy(piece.floatChannelData![0], input.floatChannelData![0] + Int(offset), Int(n) * 4)
            if realtime {
                k += 1
                let wait = start.addingTimeInterval(Double(k) * 0.1).timeIntervalSinceNow
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
            }
            offset += n
            for chunk in pipeline.push(piece) where ending.stop == nil {
                t.append(id, pcm16: chunk)
                ending.stop = session.push(chunk)
            }
            if ending.stop != nil { break }
        }
        // 跟 app 一樣，結束時把還不滿一塊的剩餘音訊送完
        if let rest = pipeline.flush() { t.append(id, pcm16: rest) }
        ending.voicedMs = session.voicedMs
        ending.lastVoicedMs = session.lastVoicedMs
        t.finish(id, frontApp: nil)
        if kill { t.killWorker() }
        return ending
    }

    private static func report(_ o: Transcriber.Outcome, ending: Ending, store: HistoryStore) -> Bool {
        var path: String?
        var saveError: String?
        if o.error != nil || !o.text.isEmpty {
            do { path = try store.save(o.entry(pasted: false), pcm16: o.pcm16).path } catch {
                saveError = "歷史寫入失敗：\(error.localizedDescription)"
            }
        }
        var obj: [String: Any] = [
            "status": o.error == nil ? "ok" : "failed",
            "id": o.id,
            "text": o.text,
            "duration_sec": NSDecimalNumber(string: String(format: "%.2f", o.durationSec)),
            "release_latency_ms": o.appLatencyMs as Any? ?? NSNull(),
            "entry_path": path as Any? ?? NSNull(),
            "error": (o.error ?? saveError) as Any? ?? NSNull(),
            "end_reason": ending.reasonCode,
            "hint": ending.hintCode as Any? ?? NSNull(),
            "last_voiced_sec": ending.lastVoicedMs.map { NSDecimalNumber(string: String(format: "%.2f", Double($0) / 1000)) }
                as Any? ?? NSNull(),
        ]
        if let f = o.final, let data = try? JSONEncoder().encode(f) {
            obj["final"] = try? JSONSerialization.jsonObject(with: data)
        }
        let line = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])
        FileHandle.standardOutput.write(line + Data("\n".utf8))
        return o.error == nil && saveError == nil
    }

    /// 模擬模式都認 `--idle-recycle-sec <秒>`：改閒置重開的門檻（lean-memory 第 1 條）；沒給就是 10 分鐘。
    static func idleRecycleAfter(_ args: [String]) -> Duration {
        guard let i = args.firstIndex(of: "--idle-recycle-sec") else { return Transcriber.defaultIdleRecycleAfter }
        guard i + 1 < args.count, let sec = Double(args[i + 1]), sec > 0 else { die("--idle-recycle-sec 要是正數秒數") }
        return .milliseconds(Int(sec * 1000))
    }

    private static func readAs48kMono(_ url: URL) throws -> AVAudioPCMBuffer {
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

    private static func die(_ msg: String) -> Never {
        FileHandle.standardError.write(Data((msg + "\n").utf8))
        exit(2)
    }
}
