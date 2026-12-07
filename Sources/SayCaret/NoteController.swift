import AppKit
import Combine
import Foundation
import SayCaretCore

/// 哪幾軌建得起來（決策 2.3 開始前檢查表；T12 權限被拒但建得起來算兩軌）。
enum NoteTracksAvailable: Equatable { case both, meOnly, themOnly }

/// 目前在錄的那份（筆記頁橫幅、膠囊紅點、筆記視窗頂端用）。
struct NoteRecordingInfo: Equatable {
    let id: String
    var title: String
    var tracks: NoteTracksAvailable
    /// 筆記「我」那一軌正在聽寫暫存中（決策 3），膠囊顯示「筆記中聽寫」。
    var dictationHolding: Bool
}

/// 每份筆記的即時狀態（只存在記憶體，不寫 `note.json`）。
struct NoteLiveState: Equatable {
    /// 灰字：每軌最多一條；同一軌收到 `segment` 就清掉（2.5）。
    var partials: [Note.Track: NotePartial] = [:]
    /// 會後整理的階段（排隊／N%）。
    var phase: FinalizePhase = .queued
    /// 逐字稿分頁的原因訊息（「模型載入中，載好後開始出字」等），nil＝不顯示。
    var transcriptNotice: String?
    /// 正在產生摘要。
    var summarizing = false
    /// 正在回答問題（含排隊中）。
    var asking = false
    /// `note.json` 寫不進去（定期寫入、結束時、放鎖前）：筆記視窗顯示固定中文，原文寫 AppLog，音檔照寫（3 表）。
    /// 引擎會再試，寫成功就清掉。
    var saveFailed = false
    /// 寫入失敗的錄音檔（那一軌之後不再寫檔，`NoteIngest`）；原文寫 AppLog。
    var audioWriteFailed: Set<Note.Track> = []
    /// 對這份最近一次的操作沒做成（固定中文，例如修改沒存到、接手失敗）；下一次修改成功時清掉。
    var actionError: String?
    /// 最近一次問答失敗的原因（`ProviderError.reason`，畫面接在「回答失敗：」後面）；下一次提問時清掉。
    var askError: String?
    /// 重新整理逐字稿排隊或進行中（speakers 第 9 條）：只在記憶體，中途結束 app 就沒了、不自動重跑。
    var refreshing = false
}

/// 呼叫提供者前的確認結果（T31）。
enum ProviderGate: Equatable {
    /// 已經開始送（結果會寫進 `note.json`，`NoteLiveState.summarizing`／`asking` 反映進度）。
    case started
    /// 這家還沒確認過：沒送。C2 跳確認，按「送出」後呼叫 `confirmProvider(_:)` 再重送。
    case needsConfirmation(ProviderKind)
    /// 沒有指定提供者、預設也是「無」：沒送（C2 顯示「還沒選模型提供者」）。
    case noProvider
    /// 逐字稿是空的或這份筆記正在錄音／整理中、不能摘要：沒送。
    case unavailable(String)
}

enum NoteExportResult: Equatable {
    case exported(URL)
    /// 沒設匯出資料夾、或資料夾不存在／不能寫 → 讓 C2 跳存檔視窗；`reason` 非 nil 時是資料夾不能用的說明。
    case needsSavePanel(suggestedName: String, reason: String?)
    case failed(String)
}

/// 開會偵測要 C2 顯示的事件（2.2）。
enum MeetingEvent: Equatable {
    /// 顯示 `Hint.meetingReminder`；`appName` 已解析（nil＝顯示「有 app」）。
    case showReminder(bundleID: String, appName: String?)
    case showOffPrompt
    /// 收掉兩種開會卡（`HintScheduler.dismissMeetingCards()`）。
    case dismissBubble
}

/// app 層筆記引擎。app 啟動時建立一個，由 AppController 持有（C2 接線）。
/// 所有公開方法在主執行緒呼叫。失敗一律變成看得到的狀態：提示卡（`onHint`）、`NoteLiveState`、`note.json` 的錯誤欄位。
/// 轉錄用 AppController 現有的 `Transcriber` 實例（建構子傳入）；`Transcriber.onNote` 由這個類別接管，
/// `onState` 仍歸 AppController，請轉呼叫 `workerStateChanged(_:)`。
@MainActor
final class NoteController: ObservableObject {
    // MARK: 狀態（C2 觀察）

    /// 目前在錄的那份；nil＝沒在錄。錄音期間擋住閒置睡眠（`sleepGuard`）。
    @Published private(set) var recording: NoteRecordingInfo? {
        didSet { updateSleepGuard() }
    }
    /// 目前錄音的時間軸秒數（決策 17，不含睡眠）；約每 0.5 秒更新。沒在錄是 0。
    @Published private(set) var timelineSec: Double = 0
    /// 全部筆記，新到舊（含正在錄的那份）。監看 `notes/`，只重讀有變動的那份。
    @Published private(set) var notes: [Note] = []
    /// 每份筆記的即時狀態；沒有的 id 用 `live(_:)` 取預設值。
    @Published private(set) var liveStates: [String: NoteLiveState] = [:]
    /// 各家提供者狀態（設定分類用）；從 `providerBoard` 抄出來給畫面看。
    @Published var providerStatuses: [ProviderKind: ProviderStatus] = [:]
    var providerBoard = ProviderStatusBoard()
    /// 各家模型清單（設定 › 模型提供者的下拉選單，驗收修正 1-A）；從 `modelCache` 抄出來給畫面看。
    @Published var modelCatalogs: [ProviderKind: ProviderModelCatalog] = [:]
    var modelCache = ProviderModelCache()
    /// 不屬於某一份筆記的錯誤（套用保留期失敗），筆記頁頂端的提示條顯示；下次成功時清掉。
    @Published private(set) var pageError: String?
    /// 兩軌音量（30Hz，獨立物件）。
    let levels = NoteLevels()
    let settings: NoteSettings

    var isRecording: Bool { recording != nil }

    /// 引擎要跳的提示卡交給 C2 顯示。
    var onHint: ((Hint) -> Void)?
    /// 開會偵測的事件。
    var onMeeting: ((MeetingEvent) -> Void)?
    /// 錄音開始、結束、軌數改變時通知（C2 更新膠囊、選單、側欄紅點、Dock、`AppStatus.noteRecording`）。
    var onRecordingChanged: ((NoteRecordingInfo?) -> Void)?
    /// 模擬模式：換成檔案餵的來源（預設是真的麥克風與 tap）。參數：筆記資料夾、音訊匯流、設定裡選的麥克風 uid。
    var makeSource: (URL, NoteIngest, String?) -> NoteAudioSource = { NoteRecorder(folder: $0, ingest: $1, micSelectionUID: $2) }
    /// 設定裡選的麥克風 uid（跟聽寫共用，AppController 管 `micSelection`）；nil＝系統預設。
    var micSelectionUID: () -> String? = { nil }
    /// 模擬模式：轉錄事件的旁路（量延遲、等第一個進度）。
    var onNoteEvent: ((Transcriber.NoteEvent) -> Void)?

    let store: NoteStore
    let transcriber: Transcriber
    let provider: ProviderRunner
    let timeZone: TimeZone
    /// 「我」的聲紋與記住的人（speakers）；整理逐字稿送出時取當下的資料。
    let speakers: SpeakerLibrary

    // 內部狀態（NoteAssistant 的 extension 也用，所以不是 private）
    var recorder: NoteAudioSource?
    var heldIDs: Set<String> = []
    /// 放鎖前寫不進 `note.json` 的：store 還持有，每秒再試放一次（必須 1）。
    private var pendingRelease: Set<String> = []
    var phases = FinalizePhases()
    var workerState: Transcriber.WorkerState = .loading
    var summaryTasks: [String: Task<Void, Never>] = [:]
    var askTasks: [String: [UUID: Task<Void, Never>]] = [:]
    private var starting = false
    private var dictating = false
    private var reminder: MeetingReminder
    private let detector = MeetingDetector()
    private var micUsers: Set<String> = []
    private var reminderTimer: Timer?
    private var settingsSink: AnyCancellable?
    private var highlightTasks: [String: (text: String, task: Task<Void, Never>)] = [:]
    private var scanner = NoteChangeScanner()
    private var housekeeping: Timer?
    private var opsContinuation: AsyncStream<@MainActor () async -> Void>.Continuation!
    private var lastTimelineStore: Double = 0
    /// 錄筆記時不讓電腦閒置睡眠（驗收修正 1-B）。
    private var sleepGuard: NSObjectProtocol?

    init(store: NoteStore, transcriber: Transcriber, settings: NoteSettings, speakers: SpeakerLibrary,
         provider: ProviderRunner = ProviderRunner(), timeZone: TimeZone = .current) {
        self.store = store
        self.transcriber = transcriber
        self.speakers = speakers
        self.settings = settings
        self.provider = provider
        self.timeZone = timeZone
        reminder = MeetingReminder(settings: settings.meetingReminder, selfBundleID: Bundle.main.bundleIdentifier)

        // 寫入 store 的操作排成一條佇列，維持呼叫順序（actor 本身不保證 Task 的先後）
        let (stream, continuation) = AsyncStream.makeStream(of: (@MainActor () async -> Void).self)
        opsContinuation = continuation
        Task { @MainActor in for await op in stream { await op() } }

        transcriber.onNote = { [weak self] event in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.handle(event) } }
        }
        detector.onPoll = { [weak self] users in self?.meetingPolled(users) }
        // 設定對話框改了開會提醒設定（開關、移除不提醒的 app）→ 同步進狀態機
        settingsSink = settings.$meetingReminder.dropFirst().sink { [weak self] new in
            MainActor.assumeIsolated { self?.settingsChanged(new) }
        }
        housekeeping = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.housekeepingTick() }
        }
    }

    func live(_ noteID: String) -> NoteLiveState { liveStates[noteID] ?? NoteLiveState() }

    func updateLive(_ noteID: String, _ f: (inout NoteLiveState) -> Void) {
        var s = liveStates[noteID] ?? NoteLiveState()
        f(&s)
        liveStates[noteID] = s
    }

    func enqueue(_ op: @escaping @MainActor () async -> Void) { opsContinuation.yield(op) }

    var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    // MARK: 錄音

    /// 開始一份筆記。回傳是否成功；失敗（兩軌都建不起來、資料夾建不起來）時已跳提示卡、沒留下資料夾。
    /// 已經在錄或正在開始時回傳 false（不跳卡）。
    func start() async -> Bool {
        guard !isRecording, !starting else { return false }
        starting = true
        defer { starting = false }
        let date = Date()
        let note: Note
        do {
            note = try await store.create(at: date, audio: Note.Audio(me: "me.wav", them: "them.wav"), now: date)
        } catch {
            AppLog.write("筆記資料夾建立失敗：\(error)")
            onHint?(.noteStartFailed(.files))
            return false
        }
        let id = note.id
        let folder = store.folder(id)
        let t = transcriber
        let ingest: NoteIngest
        do {
            ingest = try NoteIngest(folder: folder, tracks: [.me, .them]) { track, pcm in
                t.appendNote(id, track: track, pcm16: pcm)
            }
        } catch {
            AppLog.write("筆記音檔建立失敗：\(error)")
            await abandon(id)
            onHint?(.noteStartFailed(.files))
            return false
        }
        ingest.onWriteError = { [weak self] track, message in
            AppLog.write("筆記 \(id) \(track.label)的錄音檔寫入失敗：\(message)")
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.updateLive(id) { $0.audioWriteFailed.insert(track) } }
            }
        }
        heldIDs.insert(id)
        replace(note)
        // 先登記串流再開麥克風，開頭的音訊才不會掉；程序沒 ready 時 Transcriber 自己等（2.3）
        transcriber.beginNote(id)

        let rec = makeSource(folder, ingest, micSelectionUID())
        wire(rec, noteID: id)
        guard let started = await rec.start() else {
            _ = rec.stop()
            transcriber.cancelNote(id)
            await abandon(id)
            heldIDs.remove(id)
            notes.removeAll { $0.id == id }
            onHint?(.noteStartFailed(.noAudio))
            return false
        }
        recorder = rec
        timelineSec = 0
        lastTimelineStore = 0
        recording = NoteRecordingInfo(id: id, title: note.title, tracks: started.tracks,
                                      dictationHolding: dictating)
        if dictating { rec.dictationBegan() }
        if !started.keepsMeFile || !started.keepsThemFile {
            commit(id) { $0.audio = Note.Audio(me: started.keepsMeFile ? "me.wav" : nil,
                                               them: started.keepsThemFile ? "them.wav" : nil) }
        }
        refreshNotice()
        apply(reminder.noteStarted(micUsers: micUsers, at: now))  // 沒理計數歸零、收掉泡泡（2.2）
        onMeeting?(.dismissBubble)
        onRecordingChanged?(recording)
        return true
    }

    private func wire(_ rec: NoteAudioSource, noteID id: String) {
        rec.onHint = { [weak self] in self?.onHint?($0) }
        rec.onTracks = { [weak self] tracks in
            guard let self, var r = self.recording, r.id == id else { return }
            r.tracks = tracks
            self.recording = r
            self.onRecordingChanged?(r)
        }
        rec.onLevel = { [weak self] track, v in
            if track == .me { self?.levels.me = v } else { self?.levels.them = v }
        }
        rec.onTimeline = { [weak self] sec in
            guard let self else { return }
            self.timelineSec = sec
            // 時間軸長度跟著寫進 note.json（當掉時還看得到錄了多久）；store 自己限制最多每 2 秒寫一次
            if sec - self.lastTimelineStore >= 1 {
                self.lastTimelineStore = sec
                self.commit(id) { $0.durationSec = sec }
            }
        }
        rec.onRequestStop = { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                _ = await self.stop()
                self.onHint?(.noteDiskLow)
            }
        }
    }

    /// 開始失敗時丟掉剛建的資料夾；刪不掉只留下空資料夾，提示卡已經跳了，記 log 以便查。
    private func abandon(_ id: String) async {
        do { try await store.abandon(id) } catch { AppLog.write("筆記 \(id) 開始失敗後的資料夾刪不掉：\(error)") }
    }

    /// 錄音開始 → 擋閒置睡眠；結束（含開始失敗後的清理、磁碟不足自動停、app 結束前的 `stop`）→ 放開。
    /// 只擋閒置睡眠：螢幕照常變暗，蓋上螢幕照常睡（睡醒接著錄是 T50 既有行為）。
    /// `pmset -g assertions` 會看到 SayCaret 的 PreventUserIdleSystemSleep。process 結束時系統也會自動放掉。
    private func updateSleepGuard() {
        if recording != nil, sleepGuard == nil {
            sleepGuard = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated],
                                                               reason: "SayCaret 正在錄筆記")
        } else if recording == nil, let activity = sleepGuard {
            ProcessInfo.processInfo.endActivity(activity)
            sleepGuard = nil
        }
    }

    /// 結束目前的筆記（停麥克風與 tap、補齊兩軌、寫完檔頭、`finalizing`、送整理）。沒在錄回傳 false。
    func stop() async -> Bool {
        guard let rec = recorder, let info = recording else { return false }
        let id = info.id
        flushHighlights(noteID: id)
        recorder = nil
        recording = nil
        let summary = rec.stop()
        transcriber.endNoteStreams(id)
        timelineSec = 0
        levels.me = 0
        levels.them = 0
        updateLive(id) { $0.partials = [:]; $0.transcriptNotice = nil }
        setQueued(id)
        let ended = Date()
        let duration = summary.durationSec
        commit(id) {
            $0.status = .finalizing
            $0.endedAt = ended
            $0.durationSec = duration
        }
        enqueue { [self] in
            do { try await store.flush(id, now: Date()) } catch { noteSaveFailed(id, String(describing: error)) }
            startFinalize(noteID: id)
        }
        onRecordingChanged?(nil)
        return true
    }

    /// 對一份持有中、`finalizing` 的筆記送整理；沒有音檔可整理就直接標失敗。
    func startFinalize(noteID id: String) {
        guard let note = store.read(id) ?? notes.first(where: { $0.id == id }) else { return }
        let tracks: [(track: Note.Track, url: URL)] = Note.Track.allCases.compactMap { t in
            store.audioURL(t, of: note).map { (t, $0) }
        }
        setQueued(id)
        guard !tracks.isEmpty else {
            finishFinalizeFailed(noteID: id, message: "沒有可以整理的錄音檔")
            return
        }
        transcriber.finalizeNote(id, tracks: tracks, speakers: speakers.finalizeInput())
    }

    /// 聽寫第一下按下（決策 3）：筆記「我」那一軌開始暫存；同時告訴開會提醒「正在聽寫」。
    func dictationBegan() {
        dictating = true
        recorder?.dictationBegan()
        if var r = recording { r.dictationHolding = true; recording = r; onRecordingChanged?(r) }
        pollReminder()
    }

    /// 這次聽寫有結果了：`discarded` 為 true（被丟掉）補寫真實音訊，false（送出）換成等長靜音。
    /// 筆記先結束的話，暫存的那段已經換成靜音（`NoteIngest.finish`），這裡只更新狀態。
    func dictationEnded(discarded: Bool) {
        dictating = false
        recorder?.dictationEnded(discarded: discarded)
        if var r = recording { r.dictationHolding = false; recording = r; onRecordingChanged?(r) }
        pollReminder()
    }

    /// 筆記視窗開著且沒被完全遮住才傳 true（決策 7）；影響灰字開關。
    func setTranscriptVisible(noteID: String, visible: Bool) {
        guard recording?.id == noteID else { return }
        transcriber.setNotePartials(noteID, on: visible)
    }

    /// 提示卡 `.retryNoteMic` 按鈕：重新建筆記的麥克風（2.3）。
    func retryNoteMic() { recorder?.retryMic() }

    /// 提示卡按鈕轉接：`.retryNoteMic`、`.endNote`；其他按鈕不歸引擎管。
    func handleHintButton(_ button: Hint.Button) {
        switch button {
        case .retryNoteMic: retryNoteMic()
        case .endNote: Task { @MainActor in _ = await stop() }
        default: break
        }
    }

    // MARK: 開會偵測（C2 轉呼叫）

    func startMeetingDetection() { detector.start() }
    func stopMeetingDetection() { detector.stop(); reminderTimer?.invalidate() }

    private func meetingPolled(_ users: Set<String>) {
        micUsers = users
        pollReminder()
    }

    private func pollReminder() {
        apply(reminder.update(micUsers: micUsers, recordingNote: isRecording, dictating: dictating, at: now))
        scheduleReminderDeadline()
    }

    /// 第一次滿 10 秒的時間點可能落在兩次輪詢之間，在那個時間點再算一次。
    private func scheduleReminderDeadline() {
        reminderTimer?.invalidate()
        reminderTimer = nil
        guard let deadline = reminder.nextDeadline else { return }
        reminderTimer = Timer.scheduledTimer(withTimeInterval: max(0.05, deadline - now), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.apply(self.reminder.advance(to: self.now))
                self.scheduleReminderDeadline()
            }
        }
    }

    private func apply(_ actions: [MeetingReminder.Action]) {
        for a in actions {
            switch a {
            case .showReminder(let bundleID):
                onMeeting?(.showReminder(bundleID: bundleID, appName: MeetingAppResolver.displayName(bundleID: bundleID)))
            case .showOffPrompt: onMeeting?(.showOffPrompt)
            case .dismissBubble: onMeeting?(.dismissBubble)
            case .settingsChanged:
                if settings.meetingReminder != reminder.settings { settings.meetingReminder = reminder.settings }
            }
        }
    }

    /// 設定頁改了開關或移除了不提醒的 app：狀態機的 `settings` 只能透過它自己的方法改。
    private func settingsChanged(_ new: MeetingReminder.Settings) {
        guard new != reminder.settings else { return }
        var actions: [MeetingReminder.Action] = []
        if new.enabled != reminder.settings.enabled { actions += reminder.setEnabled(new.enabled) }
        let kept = Set(new.ignoredApps.map(\.bundleID))
        for gone in reminder.settings.ignoredApps where !kept.contains(gone.bundleID) {
            actions += reminder.removeIgnored(bundleID: gone.bundleID)
        }
        apply(actions)
    }

    /// 泡泡結束了：`.expired`（沒理）計數＋1；其他不算。`HintScheduler.takeEnded()` 取到的開會卡都轉進來。
    func meetingBubbleEnded(_ reason: HintScheduler.EndReason) {
        apply(reminder.bubbleEnded(reason))
        pollReminder()
    }

    func ignoreMeetingApp(bundleID: String, name: String) { apply(reminder.ignoreApp(bundleID: bundleID, name: name)) }
    func turnOffMeetingReminders() { apply(reminder.turnOffReminders()) }
    func keepMeetingReminding() { apply(reminder.keepReminding()) }

    // MARK: 轉錄程序狀態

    /// AppController 的 `transcriber.onState` 轉進來（逐字稿分頁的原因訊息、程序 ready 後的處理）。
    func workerStateChanged(_ state: Transcriber.WorkerState) {
        workerState = state
        refreshNotice()
    }

    /// 逐字稿分頁的原因訊息（2.3 開始前檢查表第一列）：只有正在錄的那份需要。
    func refreshNotice() {
        guard let id = recording?.id else { return }
        let notice: String?
        if !Paths.missingFiles().isEmpty {
            notice = "缺少轉錄用的模型檔，錄音照常保存"
        } else {
            switch workerState {
            case .loading: notice = "模型載入中，載好後開始出字"
            case .failed: notice = "轉錄程序無法啟動，錄音照常保存"
            case .ready, .recycling: notice = nil  // 閒置重開中當成就緒（lean-memory 第 2 條）
            }
        }
        updateLive(id) { $0.transcriptNotice = notice }
    }

    // MARK: 轉錄事件

    private func handle(_ event: Transcriber.NoteEvent) {
        onNoteEvent?(event)
        phases.apply(event)
        switch event {
        case .segment(let id, let track, let segment):
            updateLive(id) { $0.partials[track] = nil }  // 同一軌收到任何 segment 就清掉灰字（2.5）
            commit(id, onlyIf: { $0.status == .recording }) {
                $0.segments.append(segment)
                $0.segments.sort { $0.startSec < $1.startSec }
            }
        case .partial(let id, let track, let startSec, let text, _):
            updateLive(id) { $0.partials[track] = NotePartial(startSec: startSec, text: text) }
        case .liveGap(let id, _, let gap):
            commit(id, onlyIf: { $0.status == .recording }) { $0.liveGaps.append(gap) }
        case .progress(let id, _, _):
            let phase = phases.phase(id)  // 百分比只在 FinalizePhases 算（決策 4）
            updateLive(id) { $0.phase = phase }
        case .finalized(let id, let segments, let echoDropped, _, let speakerResult):
            if live(id).refreshing {
                finishRefresh(noteID: id, segments: segments, echoDropped: echoDropped, speakers: speakerResult)
            } else {
                finishFinalized(noteID: id, segments: segments, echoDropped: echoDropped, speakers: speakerResult)
            }
        case .finalizeFailed(let id, let message):
            if live(id).refreshing { finishRefreshFailed(noteID: id, reason: message) }
            else { finishFinalizeFailed(noteID: id, message: message) }
        case .streamError(let id, _, let message):
            AppLog.write("筆記串流錯誤 \(id)：\(message)")
            updateLive(id) { $0.transcriptNotice = "即時逐字稿出錯，會後會重新整理" }
        }
    }

    /// 整理完成：即時版搬 `live_segments`、整理版成為 `segments`、說話者表與每段聲紋檔、`done`、放鎖；
    /// 條件符合就自動產生摘要（2.7）。分說話者失敗 → 只標「我／對方」、`speaker_error`（speakers 第 10 條）。
    private func finishFinalized(noteID id: String, segments: [Note.Segment], echoDropped: Int,
                                 speakers result: SpeakerFinalizeResult?) {
        enqueue { [self] in
            guard let cur = await store.current(id) ?? store.read(id) else { return }
            let out = NoteFinalizeApply.first(cur, segments: segments, echoDropped: echoDropped, speakers: result,
                                              people: speakers.people.people)
            writeVoiceprints(out.voiceprints, noteID: id)
            await store.update(id, now: Date()) { $0 = out.note }
            speakers.markSeen(out.recognized, at: cur.createdAt)
            await releaseHeld(id)
            if let n = await store.current(id) ?? store.read(id) { replace(n) }
            setQueued(id)
            autoSummarize(noteID: id)
        }
    }

    /// 每段聲紋檔（第 7 條）先寫、`note.json` 後寫；寫不進去只記 log，之後改說話者照「聲紋讀不到」處理（只改顯示）。
    private func writeVoiceprints(_ v: NoteVoiceprints?, noteID id: String) {
        guard let v else { return }
        do {
            try v.write(folder: store.folder(id))
        } catch {
            AppLog.write("筆記 \(id) 的每段聲紋檔寫不進去：\(error)")
        }
    }

    func finishFinalizeFailed(noteID id: String, message: String) {
        enqueue { [self] in
            await store.update(id, now: Date()) { n in
                n.finalizeError = message
                n.status = .done  // transcript_source 維持 live（決策 8）
            }
            await releaseHeld(id)
            if let n = await store.current(id) ?? store.read(id) { replace(n) }
        }
    }

    private func setQueued(_ id: String) {
        phases.queued(id)
        updateLive(id) { $0.phase = .queued }
    }

    /// 寫完並放鎖。寫不進 `note.json` 就先不放（store 還持有、內容不丟），每秒的 housekeeping 再試（必須 1）。
    func releaseHeld(_ id: String) async {
        do {
            try await store.release(id, now: Date())
            heldIDs.remove(id)
            pendingRelease.remove(id)
            if live(id).saveFailed { updateLive(id) { $0.saveFailed = false } }
        } catch {
            heldIDs.insert(id)
            pendingRelease.insert(id)
            noteSaveFailed(id, String(describing: error))
        }
    }

    /// `note.json` 寫不進去：筆記視窗顯示固定中文，原文寫 log（同一份連續失敗只記第一次）。
    private func noteSaveFailed(_ id: String, _ error: String) {
        guard !live(id).saveFailed else { return }
        AppLog.write("筆記 \(id) 的 note.json 寫入失敗：\(error)")
        updateLive(id) { $0.saveFailed = true }
    }

    // MARK: 筆記資料

    /// 重新讀全部筆記（啟動時一次；之後監看 `notes/` 自動更新）。
    func reloadNotes() {
        var all = store.load()
        for (i, n) in all.enumerated() where heldIDs.contains(n.id) {
            if let held = notes.first(where: { $0.id == n.id }) { all[i] = held }
        }
        notes = all
        _ = scanner.scan(root: store.root)  // 以現在的狀態為基準，之後只看變動
    }

    func replace(_ note: Note) {
        if let i = notes.firstIndex(where: { $0.id == note.id }) {
            guard notes[i] != note else { return }
            notes[i] = note
        } else {
            notes.append(note)
            notes.sort { $0.createdAt > $1.createdAt }
        }
    }

    /// 每秒一次：寫檔計時（`NoteStore.tick`）、每份的寫檔錯誤、再試放鎖、監看 `notes/`。
    private func housekeepingTick() {
        let held = heldIDs
        if !held.isEmpty {
            enqueue { [self] in
                await store.tick(now: Date())
                for id in held {
                    if pendingRelease.contains(id) {
                        await releaseHeld(id)
                        if let n = await store.current(id) ?? store.read(id) { replace(n) }
                    } else if let err = await store.writeError(id) {
                        noteSaveFailed(id, err)
                    } else if live(id).saveFailed {
                        updateLive(id) { $0.saveFailed = false }
                    }
                }
            }
        }
        let changes = scanner.scan(root: store.root)
        for id in changes.changed where !heldIDs.contains(id) {
            if let n = store.read(id) { replace(n) }
        }
        for id in changes.removed where !heldIDs.contains(id) { notes.removeAll { $0.id == id } }
    }

    /// 套用保留期（CONTRACT 2.8「每次啟動和每 24 小時」）：30 天、`keep_audio` 為 false 的筆記刪音檔。
    /// `recoverOnLaunch` 呼叫一次，之後由 AppController 的 24 小時計時器呼叫。失敗 → 筆記頁提示條（`pageError`），原文寫 log。
    func applyRetention() {
        enqueue { [self] in
            do {
                // 重新整理排隊或進行中的筆記，錄音等工作結束才照常刪（speakers 第 7 條）
                let busy = Set(liveStates.filter { $0.value.refreshing }.keys)
                _ = try await store.purgeExpiredAudio(now: Date(), skipping: busy)
                pageError = nil
            } catch {
                AppLog.write("套用保留期失敗：\(error)")
                pageError = "清除過期錄音失敗，之後會再試"
            }
        }
    }

    /// 讀一份最新的（錄音中、整理中的以記憶體裡的為準）。
    func note(_ id: String) -> Note? { notes.first { $0.id == id } }

    /// 改任何一份筆記（錄音中、整理中的由 store 持有；其他的暫時取鎖、寫完放掉）。照呼叫順序執行。
    func commit(_ id: String, onlyIf: (@Sendable (Note) -> Bool)? = nil, _ mutate: @escaping (inout Note) -> Void) {
        enqueue { [self] in await mutateNow(id, onlyIf: onlyIf, mutate) }
    }

    /// `commit` 的本體：在已排好的佇列操作裡直接改（不再排一次隊）。回傳有沒有套用（讀不到、鎖在別人手上、`onlyIf` 不成立是 false）。
    @discardableResult
    func mutateNow(_ id: String, onlyIf: (@Sendable (Note) -> Bool)? = nil, _ mutate: @escaping (inout Note) -> Void) async -> Bool {
        let alreadyHeld = await store.current(id) != nil
        if !alreadyHeld, await store.adopt(id, now: Date()) == nil {
            AppLog.write("筆記 \(id) 讀不到或鎖在別人手上，這次修改沒存")
            updateLive(id) { $0.actionError = "這份筆記讀不到或正在別處寫入，剛才的修改沒有存到" }
            return false
        }
        if let onlyIf, let cur = await store.current(id), !onlyIf(cur) {
            if !alreadyHeld { await releaseHeld(id) }
            return false
        }
        await store.update(id, now: Date(), mutate)
        if !alreadyHeld { await releaseHeld(id) }
        if live(id).actionError != nil { updateLive(id) { $0.actionError = nil } }
        if let n = await store.current(id) ?? store.read(id) { replace(n) }
        return true
    }

    func rename(noteID: String, title: String) {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        commit(noteID) { $0.title = t }
        if var r = recording, r.id == noteID { r.title = t; recording = r }
    }

    /// 「我的重點」：每次打字都呼叫；引擎做 2 秒防抖後存檔（C2 不用自己防抖）。
    func setHighlights(noteID: String, text: String) {
        highlightTasks[noteID]?.task.cancel()
        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.flushHighlights(noteID: noteID)
        }
        highlightTasks[noteID] = (text, task)
    }

    /// 視窗關閉、結束筆記前立刻存（不等 2 秒）。
    func flushHighlights(noteID: String) {
        guard let pending = highlightTasks.removeValue(forKey: noteID) else { return }
        pending.task.cancel()
        commit(noteID) { $0.highlights = pending.text }
    }

    func setKeepAudio(noteID: String, _ keep: Bool) { commit(noteID) { $0.keepAudio = keep } }

    /// 刪除（先取消提供者）。錄音中、整理中的不能刪，回傳 false。
    func delete(noteID: String) async -> Bool {
        guard let note = note(noteID) ?? store.read(noteID), NoteStatusText.canDelete(note),
              !heldIDs.contains(noteID) else { return false }
        // 重新整理排隊或進行中：取消那份工作，結果丟掉（speakers 第 7 條）
        if live(noteID).refreshing { updateLive(noteID) { $0.refreshing = false } }
        cancelProvider(noteID: noteID)
        highlightTasks.removeValue(forKey: noteID)?.task.cancel()
        transcriber.cancelNote(noteID)
        do {
            guard try await store.delete(noteID) else { return false }
        } catch {
            AppLog.write("刪除筆記 \(noteID) 失敗：\(error)")  // 畫面由呼叫端跳卡（固定中文）
            return false
        }
        notes.removeAll { $0.id == noteID }
        liveStates[noteID] = nil
        return true
    }

    /// 複製為 Markdown 用的字串（3.4）。
    func markdown(noteID: String) -> String? {
        note(noteID).map { NoteMarkdown.render($0, timeZone: timeZone) }
    }

    /// 匯出 `.md`：有設資料夾且能寫 → 寫檔（同名加 (2)）；否則回傳 `.needsSavePanel`，C2 跳存檔視窗後呼叫 `writeExport`。
    func export(noteID: String) -> NoteExportResult {
        guard let note = note(noteID) else { return .failed("找不到這份筆記") }
        guard let path = settings.exportFolder, !path.isEmpty else {
            return .needsSavePanel(suggestedName: NoteMarkdown.exportFileName(note, timeZone: timeZone) { _ in false }, reason: nil)
        }
        let dir = URL(fileURLWithPath: path, isDirectory: true)
        var isDir: ObjCBool = false
        let fm = FileManager.default
        guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue, fm.isWritableFile(atPath: path) else {
            return .needsSavePanel(suggestedName: NoteMarkdown.exportFileName(note, timeZone: timeZone) { _ in false },
                                   reason: "匯出資料夾不能用")
        }
        let name = NoteMarkdown.exportFileName(note, timeZone: timeZone) { fm.fileExists(atPath: dir.appendingPathComponent($0).path) }
        let url = dir.appendingPathComponent(name)
        if let error = writeMarkdown(note, to: url) { return .failed(error) }
        return .exported(url)
    }

    /// 存檔視窗選好位置後寫出。回傳失敗原因（固定中文，畫面接在「匯出失敗：」後面），成功 nil。
    func writeExport(noteID: String, to url: URL) -> String? {
        guard let note = note(noteID) else { return "找不到這份筆記" }
        return writeMarkdown(note, to: url)
    }

    private func writeMarkdown(_ note: Note, to url: URL) -> String? {
        do {
            try NoteMarkdown.render(note, timeZone: timeZone).write(to: url, atomically: true, encoding: .utf8)
            return nil
        } catch {
            AppLog.write("匯出筆記 \(note.id) 到 \(url.path) 失敗：\(error)")
            return "寫不進這個位置"
        }
    }

    /// 點時間播放用；錄音過期或那一軌沒有音檔 → nil（「錄音已過期」）。
    func audioURL(noteID: String, track: Note.Track) -> URL? {
        guard let n = note(noteID) else { return nil }
        return store.audioURL(track, of: n)
    }

    // MARK: 啟動與結束（決策 10）

    /// app 啟動時呼叫一次：接手上次沒做完的筆記（錄音中當掉、整理中），並套用保留期（30 天）。
    func recoverOnLaunch() async {
        applyRetention()
        for item in await store.recoveryPlan() where item.action != .skipLocked {
            do {
                guard let note = try await store.takeOver(item, now: Date()) else { continue }
                heldIDs.insert(note.id)
                replace(note)
                startFinalize(noteID: note.id)
            } catch {
                AppLog.write("接手筆記 \(item.id) 失敗：\(error)")
                // 修檔頭失敗時 store 已經拿了鎖：放掉，下次啟動再接手
                if await store.current(item.id) != nil { await releaseHeld(item.id) }
                updateLive(item.id) { $0.actionError = "上次沒做完的筆記接不起來，下次打開 SayCaret 會再試" }
            }
        }
        reloadNotes()
    }

    /// 一般結束前（`applicationShouldTerminate`、SIGTERM）：錄音中的筆記照「結束」處理到寫完檔頭、設成 `finalizing`，不等整理。
    func prepareForTermination() async {
        if isRecording { _ = await stop() }
        for id in Array(highlightTasks.keys) { flushHighlights(noteID: id) }
        for id in Array(summaryTasks.keys) { cancelProvider(noteID: id) }
        // 等已排的寫入做完，再把還持有的筆記寫完放鎖（整理中的下次啟動接手）
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in enqueue { c.resume() } }
        for id in heldIDs {
            // 結束中沒有畫面可以顯示：記 log；note.json 停在上次寫成功的內容，下次啟動照決策 10 接手
            do { try await store.release(id, now: Date()) } catch { AppLog.write("結束前筆記 \(id) 寫檔失敗：\(error)") }
        }
        heldIDs = []
        pendingRelease = []
    }
}
