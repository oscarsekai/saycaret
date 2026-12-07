import Darwin
import Foundation
import SayCaretCore

/// 計畫式模擬（lean-memory 第 11 條）：`SayCaret --simulate-plan <plan.json> --history-dir <d> --notes-dir <d>
/// [--idle-recycle-sec <秒>]`。照計畫步驟依序做，每件事在 stdout 印一行 JSON 事件（都有 `event`、`t`＝啟動後秒數）：
/// `ready`（`mode`、`pid`）、`recycled`（`old_pid`、`pid`）、`final`（`step`、`latency_ms`＝送出 end 到收到 final、
/// `text`、`pid`、`error`）、`note_done`（`step`、`status`、`error`）、`sample`（`step`、`label`、`app_mb`、`worker_mb`、
/// `worker_pid`）、`evicted`（`step`、`resident_ratio`）、`error`（`step`、`message`）。
/// 成功 exit 0；計畫格式錯、參數錯 exit 2（不啟動轉錄程序，T29）；步驟失敗印 `error` 後 exit 1。
/// 不碰使用者的歷史、筆記、聲紋與設定：歷史、筆記一定要指到參數給的資料夾。
enum PlanSimulator {
    nonisolated(unsafe) private static var retained: Any?

    static func run(_ args: [String]) -> Never {
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        guard let planPath = value("--simulate-plan"), let history = value("--history-dir"), let notes = value("--notes-dir")
        else { usage("用法：SayCaret --simulate-plan <plan.json> --history-dir <dir> --notes-dir <dir> [--idle-recycle-sec <秒>]") }
        let idle = Simulator.idleRecycleAfter(args)
        let plan: SimulationPlan
        do throws(SimulationPlan.Problem) {
            guard let data = FileManager.default.contents(atPath: planPath) else {
                throw SimulationPlan.Problem(step: 0, message: "讀不了計畫檔：\(planPath)")
            }
            plan = try SimulationPlan.parse(data) { FileManager.default.fileExists(atPath: $0.path) }
        } catch {
            emitLine(["event": "error", "step": error.step, "message": error.message, "t": 0])
            exit(2)
        }
        let missing = Paths.missingFiles()
        if !missing.isEmpty { usage("缺檔案：\(missing.joined(separator: "、"))") }
        MainActor.assumeIsolated {
            let r = PlanRunner(plan: plan, historyDir: URL(fileURLWithPath: history, isDirectory: true),
                               notesDir: URL(fileURLWithPath: notes, isDirectory: true), idleAfter: idle)
            retained = r
            r.begin()
        }
        RunLoop.main.run()
        exit(0)
    }

    private static func usage(_ msg: String) -> Never {
        FileHandle.standardError.write(Data((msg + "\n").utf8))
        exit(2)
    }

    static func emitLine(_ obj: [String: Any]) {
        let line = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])
        FileHandle.standardOutput.write(line + Data("\n".utf8))
    }

    /// 這個程序的 phys_footprint（MB）；跟 `footprint <pid>` 的 Footprint 同一個值。讀不到是 nil。
    static func footprintMB(_ pid: Int32) -> Double? {
        var info = rusage_info_v4()
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return r == 0 ? Double(info.ri_phys_footprint) / 1_048_576 : nil
    }

    /// 把檔案趕出系統檔案快取：mmap 後 `msync(MS_INVALIDATE)`（不需要管理員權限，facts 1.3 同樣方法），
    /// 再用 `mincore` 數還在記憶體的頁。回傳（還在的頁、全部頁）。
    static func evict(_ url: URL) throws -> (resident: Int, total: Int) {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size > 0 else { return (0, 0) }
        let size = Int(st.st_size)
        guard let p = mmap(nil, size, PROT_READ, MAP_SHARED, fd, 0), p != MAP_FAILED else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { munmap(p, size) }
        guard msync(p, size, MS_INVALIDATE) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let page = Int(getpagesize())
        let pages = (size + page - 1) / page
        var vec = [CChar](repeating: 0, count: pages)
        guard mincore(p, size, &vec) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return (vec.filter { $0 & 1 != 0 }.count, pages)
    }
}

@MainActor
private final class PlanRunner {
    private let plan: SimulationPlan
    private let idleAfter: Duration
    private let transcriber: Transcriber
    private let history: HistoryList
    private let speakers: SpeakerLibrary
    private let controller: NoteController
    private let started = ContinuousClock.now
    private var workerPID: Int32?
    private var readyCount = 0
    private var recycleCount = 0
    private var recycledFrom: Int32?
    private let dictations = SimulatedDictation()
    private var noteWaiter: CheckedContinuation<String?, Never>?
    private var source: FileSource?
    private var noteFiles: (me: URL?, them: URL?) = (nil, nil)

    init(plan: SimulationPlan, historyDir: URL, notesDir: URL, idleAfter: Duration) {
        self.plan = plan
        self.idleAfter = idleAfter
        transcriber = Transcriber(workerLog: nil, callbackQueue: .main, idleRecycleAfter: idleAfter)
        history = HistoryList(store: HistoryStore(root: historyDir))
        try? FileManager.default.createDirectory(at: notesDir, withIntermediateDirectories: true)
        speakers = SpeakerLibrary(root: notesDir.appendingPathExtension("speakers"), transcriber: transcriber, history: history)
        // 模擬模式用獨立的 UserDefaults，不碰使用者的設定
        let settings = NoteSettings(defaults: UserDefaults(suiteName: "saycaret-plan-\(UUID().uuidString)")!)
        controller = NoteController(store: NoteStore(root: notesDir), transcriber: transcriber, settings: settings,
                                    speakers: speakers)
    }

    private var t: Double {
        let d = ContinuousClock.now - started
        return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    private func emit(_ event: String, _ fields: [String: Any] = [:]) {
        var obj = fields
        obj["event"] = event
        obj["t"] = NSDecimalNumber(string: String(format: "%.3f", t))
        PlanSimulator.emitLine(obj)
    }

    private func fail(_ step: Int, _ message: String) -> Never {
        emit("error", ["step": step, "message": message])
        exit(1)
    }

    func begin() {
        transcriber.onState = { [weak self] s in
            MainActor.assumeIsolated {
                self?.controller.workerStateChanged(s)
                if s == .failed { self?.fail(0, "轉錄程序連續 \(Transcriber.maxStartFailures) 次啟動失敗") }
            }
        }
        transcriber.onWorker = { [weak self] e in MainActor.assumeIsolated { self?.workerEvent(e) } }
        transcriber.onOutcome = { [weak self] o in
            MainActor.assumeIsolated { self?.dictations.received(o) }
        }
        transcriber.onSpeaker = { [weak self] e in MainActor.assumeIsolated { self?.speakers.handle(e) } }
        controller.onNoteEvent = { [weak self] e in self?.noteEvent(e) }
        controller.onHint = { AppLog.write("計畫式模擬提示卡：\($0)") }
        controller.makeSource = { [weak self] _, ingest, _ in
            let src = FileSource(ingest: ingest, me: self?.noteFiles.me, them: self?.noteFiles.them, realtime: false)
            src.onEnd = { [weak self] in Task { @MainActor in _ = await self?.controller.stop() } }
            self?.source = src
            return src
        }
        transcriber.launch()
        Task { @MainActor in await run() }
    }

    private func workerEvent(_ e: Transcriber.WorkerEvent) {
        switch e {
        case .started(let pid):
            workerPID = pid
        case .ready(let pid, let light):
            readyCount += 1
            emit("ready", ["mode": light ? "light" : "full", "pid": pid])
            if let old = recycledFrom {
                recycledFrom = nil
                emit("recycled", ["old_pid": old, "pid": pid])
            }
        case .idleRecycle(let pid):
            recycleCount += 1
            recycledFrom = pid
            workerPID = nil
        case .asrLoaded:
            break  // 計畫式模擬的事件（PRD 第 11 條）不含按需載入
        }
    }

    private func run() async {
        _ = await until(timeout: nil) { self.readyCount > 0 }
        for (i, step) in plan.steps.enumerated() {
            let n = i + 1
            switch step {
            case .dictate(let wav): await dictate(n, wav)
            case .note(let me, let them): await note(n, me: me, them: them)
            case .waitRecycle: await waitRecycle(n)
            case .evictModelCache: evict(n)
            case .sample(let label, let wait):
                if wait > 0 { try? await Task.sleep(for: .milliseconds(Int(wait * 1000))) }
                sample(n, label)
            }
        }
        exit(0)
    }

    /// 條件成立前每 0.1 秒看一次；`timeout` 到了回傳 false。
    private func until(timeout: Duration?, _ cond: @escaping () -> Bool) async -> Bool {
        let end = timeout.map { ContinuousClock.now + $0 }
        while !cond() {
            if let end, ContinuousClock.now >= end { return false }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return true
    }

    private func dictate(_ n: Int, _ wav: URL) async {
        let o = await dictations.run(wav, on: transcriber)
        emit("final", ["step": n, "latency_ms": o.appLatencyMs as Any? ?? NSNull(), "text": o.text,
                       "pid": workerPID as Any? ?? NSNull(), "error": o.error as Any? ?? NSNull()])
        // 跟正式 app 一樣：有結果（或失敗）就存歷史，成功的送去取聲紋（AppController.save）
        guard o.error != nil || !o.text.isEmpty else { return }
        let entry = o.entry(pasted: false)
        do { _ = try history.save(entry, pcm16: o.pcm16) } catch { fail(n, "歷史寫入失敗：\(error)") }
        speakers.dictationSaved(entry)
    }

    private func note(_ n: Int, me: URL?, them: URL?) async {
        noteFiles = (me, them)
        let failure: String? = await withCheckedContinuation { c in
            noteWaiter = c
            Task { @MainActor in
                guard await controller.start() else {
                    noteWaiter = nil
                    c.resume(returning: "筆記開始失敗")
                    return
                }
            }
        }
        emit("note_done", ["step": n, "status": failure == nil ? "ok" : "failed", "error": failure as Any? ?? NSNull()])
        if let failure { fail(n, failure) }
    }

    private func noteEvent(_ e: Transcriber.NoteEvent) {
        switch e {
        case .finalized:
            noteWaiter?.resume(returning: nil)
            noteWaiter = nil
        case .finalizeFailed(_, let message):
            noteWaiter?.resume(returning: message)
            noteWaiter = nil
        default:
            break
        }
    }

    private func waitRecycle(_ n: Int) async {
        let (recycles, readies) = (recycleCount, readyCount)
        let ok = await until(timeout: idleAfter + .seconds(60)) {
            self.recycleCount > recycles && self.readyCount > readies && self.recycledFrom == nil
        }
        if !ok { fail(n, "等了門檻＋60 秒還沒有閒置重開") }
    }

    private func evict(_ n: Int) {
        guard let dir = Paths.asrModelDir else { fail(n, "讀不到 asr_model.txt") }
        var resident = 0, total = 0
        for name in ["weights.safetensors", "config.json"] {
            do {
                let r = try PlanSimulator.evict(dir.appendingPathComponent(name))
                resident += r.resident
                total += r.total
            } catch {
                fail(n, "趕不出 \(name)：\(error)")
            }
        }
        let ratio = total == 0 ? 0 : Double(resident) / Double(total)
        emit("evicted", ["step": n, "resident_ratio": NSDecimalNumber(string: String(format: "%.4f", ratio))])
        if ratio > 0.05 { fail(n, "語音模型檔還有 \(Int(ratio * 100))% 在記憶體，超過 5%") }
    }

    private func sample(_ n: Int, _ label: String?) {
        func mb(_ pid: Int32?) -> Any {
            pid.flatMap(PlanSimulator.footprintMB).map { NSDecimalNumber(string: String(format: "%.1f", $0)) } ?? NSNull()
        }
        emit("sample", ["step": n, "label": label as Any? ?? NSNull(), "app_mb": mb(getpid()), "worker_mb": mb(workerPID),
                        "worker_pid": workerPID as Any? ?? NSNull()])
    }
}
