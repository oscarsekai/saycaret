import AppKit
import SayCaretCore
import SwiftUI

/// 截圖模式（ui-design T46）：`SayCaret --snapshot <輸出資料夾>`。用 app 裡真的畫面元件、假資料，離屏畫成 PNG，
/// 給截圖比對頁用；不需要螢幕錄製權限，不碰使用者的歷史、詞庫與設定。選單列、Dock、選單的系統部分畫不出來，要〔人工〕看。
/// 錯誤：輸出資料夾寫不進去 → exit 2。副作用：寫 PNG、在暫存資料夾建假歷史與詞庫。
@MainActor
enum ScreenshotRenderer {
    private static var out: URL!

    static func run(_ args: [String]) -> Never {
        guard let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count else {
            FileHandle.standardError.write(Data("用法：SayCaret --snapshot <輸出資料夾>\n".utf8))
            exit(2)
        }
        out = URL(fileURLWithPath: args[i + 1])
        do {
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        } catch {
            FileHandle.standardError.write(Data("無法建立 \(out.path)：\(error)\n".utf8))
            exit(2)
        }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        for dark in [false, true] { windows(dark: dark) }
        for dark in [false, true] { noteWindows(dark: dark) }
        for dark in [false, true] { speakerSettings(dark: dark) }
        for dark in [false, true] { capsules(dark: dark) }
        menus()
        icons()
        print("截圖已寫到 \(out.path)")
        exit(0)
    }

    // MARK: - 假資料

    private static func fakeHistory() -> HistoryStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("saycaret-snapshot-\(UUID().uuidString)")
        let store = HistoryStore(root: dir)
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        func at(_ dayOffset: Int, _ h: Int, _ m: Int) -> Date {
            cal.date(byAdding: .minute, value: h * 60 + m, to: cal.date(byAdding: .day, value: dayOffset, to: today)!)!
        }
        let items: [(Date, HistoryEntry.Mode, Double, String, String?, String?, Int?, HistoryEntry.Status)] = [
            (at(0, 15, 42), .locked, 15.9, "我剛看了一下那個 PR，useEffect 裡面的 dependency 少放了 userId，所以切換帳號的時候不會重新 fetch。我先改成用 TanStack Query 的 queryKey 帶 userId，你再幫我 review 一下。", nil, "com.tinyspeck.slackmacgap", 820, .ok),
            (at(0, 15, 31), .hold, 4.2, "幫我把 SES 寄信失敗的地方改成重試三次，然後每次都記 log。", nil, "com.apple.Terminal", 760, .ok),
            (at(0, 14, 58), .hold, 2.1, "明天早上十點跟設計對一下 FIGMA 馬。", "明天早上十點跟設計對一下 Figma。", "com.google.Chrome", 690, .ok),
            (at(0, 14, 20), .hold, 3.0, "", nil, "com.apple.Notes", nil, .failed),
            (at(-1, 22, 14), .hold, 6.8, "Breeze 的延遲中位數大概 0.8 秒，比 gpt-transcribe 慢一點點，但是完全在本機跑，不用錢。", nil, "com.apple.Terminal", 880, .ok),
            (at(-1, 21, 3), .hold, 1.2, "收到，謝謝！", nil, "jp.naver.line.mac", 640, .ok),
            (at(-2, 18, 47), .locked, 75.4, "deploy 之前記得先跑 migration，不然 staging 會壞掉。我晚點再確認一次 CI 有沒有過。", nil, nil, 910, .ok),
        ]
        for (date, mode, dur, text, corrected, app, latency, status) in items {
            var e = HistoryEntry(createdAt: date, status: status, mode: mode, durationSec: dur, text: text, segments: [],
                                 prompt: nil, vocabWordCount: nil, vocabTruncated: nil, releaseLatencyMs: latency,
                                 workerLatencyMs: nil, frontApp: app, pasted: true, error: status == .failed ? "x" : nil)
            e.correctedText = corrected
            do {
                try store.save(e, pcm16: Data(count: 3200))
            } catch {
                FileHandle.standardError.write(Data("假歷史寫不進去：\(error)\n".utf8))
                exit(2)
            }
        }
        return store
    }

    private static func fakeModel() -> AppModel {
        let m = AppModel(settings: ShortcutSettings(hold: [.rightCommand], lock: [.rightCommand, .rightShift]))
        m.workerState = .ready
        m.micAuthorization = .granted
        m.inputMonitoringGranted = true
        m.loginItemEnabled = true
        m.inputDevices = [AudioInputDevice(id: 1, uid: "built-in", name: "MacBook Air 的麥克風", isBluetooth: false),
                          AudioInputDevice(id: 2, uid: "airpods", name: "AirPods Pro", isBluetooth: true)]
        m.micSelection = MicSelection(uid: "mv7", name: "Shure MV7")
        m.defaultInputName = "MacBook Air 的麥克風"
        return m
    }

    // MARK: - 主視窗、設定、改正、權限

    private static func windows(dark: Bool) {
        let theme = dark ? "dark" : "light"
        let model = fakeModel()
        let library = HistoryLibrary(list: HistoryList(store: fakeHistory()), model: model)
        library.loadNow()
        let vocabURL = FileManager.default.temporaryDirectory.appendingPathComponent("saycaret-snapshot-vocab-\(UUID().uuidString).txt")
        do {
            try "AWS\nSES\nPR\nmerge\ncode review\nReact\nuseEffect\nTanStack Query\nFigma\nBreeze\nmigration\nstaging\nHerdr\nSayCaret\n"
                .write(to: vocabURL, atomically: true, encoding: .utf8)
        } catch {
            FileHandle.standardError.write(Data("無法寫假詞庫：\(error)\n".utf8))
            exit(2)
        }
        let vocab = VocabPageModel(url: vocabURL)
        func main(_ name: String, _ setup: (MainWindowState) -> Void, model m: AppModel = model,
                  screen: NoteScreen? = nil) {
            let state = MainWindowState()
            setup(state)
            let view = MainView(model: m, library: library, notes: screen ?? fakeScreen(.mixed), notesActions: noNotesActions,
                                vocab: vocab, window: state,
                                player: RowPlayer(audioURL: { _ in nil }), settingsActions: noActions, openSettings: {},
                                copy: { _ in }, correct: { _ in }, saveCorrection: { _, _ in }, switchPage: { _ in },
                                closeSettings: {})
                .overlay(alignment: .topLeading) { TrafficLights().padding(.leading, 20).padding(.top, 20) }
                .clipShape(RoundedRectangle(cornerRadius: 12))
            render(view, size: CGSize(width: 1120, height: 720), dark: dark, name: "main-\(name)-\(theme)")
        }
        main("dictation") { _ in }
        main("vocab") { $0.page = .vocab }
        main("search-empty") { $0.query = "xyz" }
        main("notes") { $0.page = .notes }
        main("notes-banner-only", { $0.page = .notes }, screen: fakeScreen(.bannerOnly))
        main("notes-empty", { $0.page = .notes }, screen: fakeScreen(.empty))
        main("notes-delete") { $0.page = .notes; $0.deletingNote = fakeScreen(.mixed).notes.last }
        let empty = fakeModel()
        main("empty", { _ in }, model: empty)
        for c in SettingsCategory.allCases { main("settings-\(c.rawValue)") { $0.settings = c } }
        let noteKeyUnset = fakeModel()
        noteKeyUnset.settings = ShortcutSettings(hold: [.rightOption], lock: [.rightOption, .rightShift])
        main("settings-shortcuts-note-unset", { $0.settings = .shortcuts }, model: noteKeyUnset)
        let noteRecordingModel = fakeModel()
        noteRecordingModel.noteRecording = fakeRecordingInfo()
        noteRecordingModel.noteTimelineSec = 768
        main("settings-shortcuts-locked", { $0.settings = .shortcuts }, model: noteRecordingModel, screen: fakeScreen(.mixed))
        main("notes-recording-unset-key", { $0.page = .notes }, model: noteKeyUnset)
        main("correction") { $0.correcting = model.history.first { $0.correctedText != nil } }

        func permission(_ name: String, _ setup: (AppModel) -> Void) {
            let m = fakeModel()
            setup(m)
            render(PermissionView(model: m, actions: .init(perform: { _ in }, done: {}, relaunch: {}), later: {})
                .overlay(alignment: .topLeading) { TrafficLights().padding(.leading, 20).padding(.top, 20) }
                .clipShape(RoundedRectangle(cornerRadius: 12)),
                size: CGSize(width: 600, height: 640), dark: dark, name: "permission-\(name)-\(theme)")
        }
        permission("progress") { $0.accessibilityMissing = true; $0.inputMonitoringGranted = false }
        permission("done") { _ in }
        permission("relaunch") { $0.needsRelaunch = true }
    }

    private static let noNotesActions = NotesPageActions(toggleNote: {}, openNote: { _, _ in }, requestDelete: { _ in })

    private static let noActions = SettingsActions(
        editShortcut: { _ in }, resetShortcuts: {}, selectMic: { _ in }, toggleLoginItem: {},
        setAppearance: { _ in }, openLogs: {})

    // MARK: - 膠囊與提示卡（一律黑底；放在淺色、深色桌布上各一張）

    private static func wallpaper(_ dark: Bool) -> some View {
        RadialGradient(colors: dark ? [Color(hex: 0x3A332C), Color(hex: 0x241F1B), Color(hex: 0x141210)]
                                    : [Color(hex: 0xE3E8EE), Color(hex: 0xC7D0DB), Color(hex: 0xA3B0C0)],
                       center: UnitPoint(x: 0.2, y: 0.1), startRadius: 0, endRadius: 500)
    }

    private static func capsules(dark: Bool) {
        let theme = dark ? "dark" : "light"
        let now = ProcessInfo.processInfo.systemUptime
        let states: [(String, (AppModel, CapsuleHover) -> Void)] = [
            ("idle", { _, _ in }),
            ("expanded", { _, h in h.expanded = true; h.tip = true }),
            ("hold", { m, _ in m.recording = .hold; m.recordingSince = now - 4 }),
            ("locked", { m, _ in m.recording = .locked; m.recordingSince = now - 20 }),
            ("countdown", { m, _ in m.recording = .locked; m.recordingSince = now - 1150 }),
            ("transcribing", { m, _ in m.pending = 1 }),
            ("message", { m, _ in m.flashBoard.show("已複製，可自行貼上", error: false) }),
            ("message-error", { m, _ in m.flashBoard.show(CapsuleFlashBoard.transcriptionFailed, error: true) }),
            ("message-nothing-heard", { m, _ in m.flashBoard.show(CapsuleFlashBoard.nothingHeard, error: false) }),
            ("message-late-saved", { m, _ in m.flashBoard.show(CapsuleFlashBoard.lateSaved, error: false) }),
            ("expanded-note", { _, h in h.expanded = true; h.button = .note; h.tip = true }),
            ("note", { m, _ in m.noteRecording = fakeRecordingInfo(); m.noteTimelineSec = 768 }),
            ("note-dictating", { m, _ in m.noteRecording = fakeRecordingInfo(); m.recording = .hold; m.recordingSince = now - 3 }),
            ("note-dictating-locked", { m, _ in m.noteRecording = fakeRecordingInfo(); m.recording = .locked; m.recordingSince = now - 20 }),
        ]
        for (name, setup) in states {
            let m = fakeModel()
            let hover = CapsuleHover()
            let level = AudioLevel()
            for v: Float in [0.02, 0.05, 0.03, 0.06, 0.04] { level.push(rms: v) }
            setup(m, hover)
            let view = ZStack { wallpaper(dark); HUDView(model: m, level: level, hover: hover) { _ in }.frame(width: 340, height: 96) }
            render(view, size: CGSize(width: 380, height: 110), dark: dark, name: "capsule-\(name)-\(theme)", settle: 0.8)
        }
        let hints: [(String, Hint)] = [
            ("hold", .holdToTalk(key: "右 ⌘")), ("cancelled", .cancelledOtherKey(key: "右 ⌘")), ("bluetooth", .bluetooth),
            ("nomic", .noMic), ("micgone", .micUnavailable(fallback: "MacBook Air 的麥克風")), ("micdrop", .micInterrupted),
            ("limit", .limitReached), ("silence", .silence(voiced: true)), ("ax", .accessibilityRevoked),
            ("meeting-off", .meetingReminderOff), ("note-idle", .noteIdle), ("note-tap-silent", .noteTapSilent),
            ("note-tap-failed", .noteTapFailed), ("note-mic-silent", .noteMicSilent),
            ("note-mic-interrupted", .noteMicInterrupted(fallback: "MacBook Air 的麥克風")),
            ("note-no-mic", .noteNoMic), ("note-no-mic-permission", .noteNoMicPermission),
            ("note-start-failed", .noteStartFailed(.noAudio)), ("note-disk-low", .noteDiskLow),
        ]
        let meeting = Hint.meetingReminder(bundleID: "us.zoom.xos", appName: "Zoom", noteKey: "⌥M")
        let meetingNoKey = Hint.meetingReminder(bundleID: nil, appName: nil, noteKey: nil)
        for (name, hint) in [("meeting", meeting), ("meeting-no-name-no-key", meetingNoKey)] {
            let m = fakeModel()
            let view = ZStack(alignment: .bottom) {
                wallpaper(dark)
                VStack(spacing: 12) {
                    MeetingBarCard(hint: hint, tap: { _ in })
                    HUDView(model: m, level: AudioLevel(), hover: CapsuleHover()) { _ in }.frame(width: 340, height: 40)
                }
                .padding(.bottom, 4)
            }
            render(view, size: CGSize(width: 520, height: 140), dark: dark, name: "hint-\(name)-\(theme)", settle: 0.8)
        }
        for (name, hint) in hints {
            let countdown = HintCountdown()
            countdown.update(duration: hint.duration, deadline: ProcessInfo.processInfo.systemUptime + hint.duration * 0.6)
            let m = fakeModel()
            let view = ZStack(alignment: .bottom) {
                wallpaper(dark)
                VStack(spacing: 12) {
                    HintCard(hint: hint, countdown: countdown, tap: { _ in }, close: {})
                    HUDView(model: m, level: AudioLevel(), hover: CapsuleHover()) { _ in }.frame(width: 340, height: 40)
                }
                .padding(.bottom, 4)
            }
            render(view, size: CGSize(width: 420, height: 230), dark: dark, name: "hint-\(name)-\(theme)", settle: 0.8)
        }
    }

    // MARK: - 筆記（假資料：沒有引擎，直接塞進 `NoteScreen`）

    enum FakeScreen { case mixed, bannerOnly, empty }

    static func fakeRecordingInfo() -> NoteRecordingInfo {
        NoteRecordingInfo(id: "20261126-160500-000", title: "筆記 11/26 16:05", tracks: .both, dictationHolding: false)
    }

    private static let transcript: [Note.Segment] = [
        (0.0, "them", "好，那我們今天主要看兩件事，一個是介面改版，一個是筆記的流程。"),
        (9.0, "me", "好，我先講介面。現在的版本太像 wireframe，我想要參考 Wispr Flow 的質感。"),
        (23.0, "them", "你說的質感是指顏色還是排版？"),
        (29.0, "me", "都有。顏色想用暖一點的灰，標題用襯線字，然後按鈕不要用系統預設的樣子。"),
        (50.0, "them", "那膠囊的部分呢？滑過去要展開嗎？"),
        (56.0, "me", "要，滑過去放大，然後出現聽寫跟筆記兩個按鈕，有一點過渡動畫。"),
        (68.0, "them", "了解。那筆記視窗的逐字稿要分我跟對方嗎？"),
        (74.0, "me", "要分，用兩個顏色，然後點時間可以從那邊重聽。"),
    ].map { Note.Segment(track: $0.1 == "me" ? .me : .them, startSec: $0.0 + 12, endSec: $0.0 + 18, text: $0.2) }

    private static let summaryText = """
        ## 重點
        - 主視窗出 A／B／C 三種版面，參考 Wispr Flow 的暖灰色和襯線標題
        - 膠囊滑過放大，展開「聽寫」「筆記」兩個按鈕，有過渡動畫
        - 逐字稿用兩個顏色分「我」「對方」，點時間可以重聽
        ## 決定事項
        - 設計稿定案後才開始改程式
        - 回音消除排在筆記之後
        ## 待辦
        - [ ] **我**：週五前從三種版面挑一種
        - [ ] **對方**：這週出三個版本的設計稿
        """

    private static func fakeNote(_ id: String, _ title: String, minutesAgo: Int, duration: Double, status: Note.Status,
                                 summary: Bool = false) -> Note {
        let created = Date().addingTimeInterval(-Double(minutesAgo) * 60)
        var n = Note(id: id, title: title, createdAt: created, audio: .init(me: "me.wav", them: "them.wav"))
        n.status = status
        n.durationSec = duration
        n.segments = transcript
        n.highlights = "- 想要暖灰色 + 襯線標題\n- 膠囊：滑過放大、展開兩個按鈕\n- 逐字稿「我／對方」用不同顏色\n- 問：設定要做成獨立視窗還是對話框？"
        if status == .done { n.transcriptSource = .final }
        if summary {
            n.summary = Note.Summary(provider: .claude, model: nil, createdAt: created.addingTimeInterval(duration + 60), text: summaryText)
        }
        return n
    }

    private static func fakeSettings(provider: ProviderKind? = .claude) -> NoteSettings {
        let suite = "saycaret-snapshot-\(UUID().uuidString)"
        let s = NoteSettings(defaults: UserDefaults(suiteName: suite) ?? .standard)
        s.defaultProvider = provider
        s.exportFolder = "/Users/me/Google Drive/會議筆記"
        s.setModel(.codex, "gpt-6.2-sol")
        s.setModel(.claude, "gpt-old-handtyped")
        s.meetingReminder.ignoredApps.append(.init(bundleID: "com.tinyspeck.slackmacgap", name: "Slack"))
        return s
    }

    // 設定 › 模型提供者：Codex 測試中（顯示已等秒數）、清單抓到；Antigravity 清單抓不到（驗收修正 1-A、1-C）
    private static var providerStatuses: [ProviderKind: ProviderStatus] {
        [.codex: .testing(since: ProcessInfo.processInfo.systemUptime - 12), .claude: .testSucceeded,
         .antigravity: .testFailed("尚未登入")]
    }

    private static let modelCatalogs: [ProviderKind: ProviderModelCatalog] = [
        .codex: .loaded([ProviderModel(id: "gpt-6.2-sol", name: "GPT-6.2-Sol"), ProviderModel(id: "gpt-6.2-astra", name: "GPT-6.2-Astra")]),
        .claude: .loaded(ProviderModelList.claudeAliases),
        .antigravity: .failed("超過 30 秒沒有回應"),
    ]

    static func fakeScreen(_ kind: FakeScreen) -> NoteScreen {
        let rec = fakeNote("20261126-160500-000", "筆記 11/26 16:05", minutesAgo: 13, duration: 768, status: .recording)
        var interrupted = fakeNote("n5", "口述：Q4 規劃", minutesAgo: 60 * 80, duration: 612, status: .done, summary: true)
        interrupted.interrupted = true
        var failed = fakeNote("n6", "停電那天的會議", minutesAgo: 60 * 100, duration: 900, status: .done)
        failed.finalizeError = "轉錄程序沒有回應"
        failed.transcriptSource = .live
        var list: [Note] = []
        switch kind {
        case .mixed:
            list = [rec,
                    fakeNote("n2", "週會：介面改版方向", minutesAgo: 120, duration: 1934, status: .finalizing),
                    fakeNote("n3", "跟 Sam 對 PR 流程", minutesAgo: 60 * 26, duration: 2547, status: .done, summary: true),
                    fakeNote("n4", "客戶訪談：筆記需求", minutesAgo: 60 * 50, duration: 3720, status: .done),
                    interrupted, failed]
        case .bannerOnly: list = [rec]
        case .empty: list = []
        }
        var live: [String: NoteLiveState] = [:]
        live["n2"] = NoteLiveState(phase: .running(percent: 35))
        var refreshing = NoteLiveState(phase: .running(percent: 42))  // 清單頁的「重新整理中 N%」（DECISIONS 28）
        refreshing.refreshing = true
        live["n4"] = refreshing
        return NoteScreen(notes: list, liveStates: live, recording: kind == .empty ? nil : fakeRecordingInfo(), timelineSec: 768,
                          providerStatuses: providerStatuses, modelCatalogs: modelCatalogs, settings: fakeSettings(),
                          meVoice: fakeMeVoice(), knownPeople: fakePeople())
    }

    // MARK: - 說話者（speakers）

    private static func fakeMeVoice() -> MeVoice {
        var m = MeVoice()
        m.samples = (0..<23).map { i in
            VoiceSample(voiceprint: [0, 1], voicedSec: 6, recordedAt: Date().addingTimeInterval(-Double(i) * 3600),
                        source: .dictation("d\(i)"))
        }
        m.profile = MeProfile(voiceprint: [0, 1], state: .learned, largestSec: 138, totalSec: 150, largestCount: 23)
        return m
    }

    private static func fakePeople() -> KnownPeople {
        let day: (Int) -> Date = { Date().addingTimeInterval(-Double($0) * 86400) }
        return KnownPeople(people: [KnownPerson(id: "p1", name: "王明", samples: [], lastSeen: day(0)),
                                    KnownPerson(id: "p2", name: "Alex", samples: [], lastSeen: day(0)),
                                    KnownPerson(id: "p3", name: "志明", samples: [], lastSeen: day(6))])
    }

    /// 設定 › 筆記整頁（含「說話者」區）：對話框裡要捲到最下面才看得到，所以把右半邊的內容單獨畫成長圖。
    private static func speakerSettings(dark: Bool) {
        let theme = dark ? "dark" : "light"
        var broken = MeVoice()
        broken.brokenNotice = true
        var brokenPeople = KnownPeople()
        brokenPeople.brokenNotice = true
        let cases: [(String, MeVoice, KnownPeople, SpeakersSettingsSection.Editing?, String, String?)] = [
            ("", fakeMeVoice(), fakePeople(), nil, "", nil),
            ("-broken", broken, brokenPeople, nil, "", nil),
            ("-rename", fakeMeVoice(), fakePeople(), .rename("p2"), "王明", "已經有叫這個名字的人"),
            ("-delete", fakeMeVoice(), fakePeople(), .delete("p3"), "", nil),
            ("-delete-me", fakeMeVoice(), fakePeople(), .deleteMe, "", nil),
        ]
        for (name, me, people, editing, draft, error) in cases {
            let settings = fakeSettings()
            let screen = NoteScreen(notes: [], settings: settings, meVoice: me, knownPeople: people)
            let view = VStack(alignment: .leading, spacing: 0) {
                if editing == nil {
                    // 對話框裡是 ScrollView，摘要提示詞不會被拉高；這裡固定成自己的高度才一樣
                    NotesSettingsView(settings: settings, notes: screen).fixedSize(horizontal: false, vertical: true)
                } else {
                    SpeakersSettingsSection(notes: screen, editing: editing, draft: draft, renameError: error)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 32).padding(.vertical, 28)
            .background(Palette.surface)
            render(view, size: CGSize(width: 664, height: editing == nil ? 900 : 420), dark: dark,
                   name: "settings-notes-speakers\(name)-\(theme)")
        }
    }

    /// 分好人的筆記（跟設計稿 `SP_TRANSCRIPT` 同一份）：王明、說話者 1、說話者 2、Alex。
    private static func spokenNote() -> Note {
        var n = fakeNote("sp1", "週會：介面改版方向", minutesAgo: 120, duration: 1934, status: .done, summary: true)
        let codes = ["s1", "me", "s2", "me", "s3", "me", "s1", "s4"]
        n.segments = zip(transcript, codes).map { seg, code in
            var s = seg
            s.speaker = code
            return s
        }
        n.segments[7].text = "要分，而且要分出每一個人，設計稿這週五前給。"
        n.speakers = [NoteSpeaker(id: "s1", name: "王明", number: nil, personID: "p1", colorIndex: 0),
                      NoteSpeaker(id: "s2", name: nil, number: 1, personID: nil, colorIndex: 1),
                      NoteSpeaker(id: "s3", name: nil, number: 2, personID: nil, colorIndex: 2),
                      NoteSpeaker(id: "s4", name: "Alex", number: nil, personID: "p2", colorIndex: 3)]
        n.nextSpeakerNumber = 3
        n.nextColorIndex = 4
        n.finalizeCount = 1
        return n
    }

    private static func noteWindows(dark: Bool) {
        let theme = dark ? "dark" : "light"
        struct Case {
            let name: String
            let note: Note
            var live = NoteLiveState()
            var recording: NoteRecordingInfo?
            var tab: NoteWindowTab = .transcript
            var provider: ProviderKind? = .claude
            var rename: SpeakerRenameRequest?
            var renamePreview: NoteWindowView.RenamePreview?
        }
        let rec = fakeNote("20261126-160500-000", "週會：介面改版方向", minutesAgo: 13, duration: 768, status: .recording)
        let done = fakeNote("d1", "週會：介面改版方向", minutesAgo: 120, duration: 1934, status: .done, summary: true)
        var qaDone = done
        qaDone.qa = [Note.QA(question: NotePrompt.missedButtonQuestion, scope: .last5min,
                             answer: "- 對方問「質感」指顏色還是排版，你回答都有\n- 決定膠囊滑過要放大並展開兩個按鈕\n- 對方這週會出三個版本給你挑",
                             provider: .claude, askedAt: Date())]
        var stale = done
        stale.summary?.stale = true
        var failed = done
        failed.summary = nil
        failed.summaryError = "超過 6 分鐘沒有回應"
        var noSummary = done
        noSummary.summary = nil
        var finalizing = fakeNote("f1", "週會：介面改版方向", minutesAgo: 30, duration: 1934, status: .finalizing)
        finalizing.transcriptSource = .live
        var interrupted = done
        interrupted.interrupted = true
        var live = NoteLiveState()
        live.partials[.them] = .init(startSec: 101, text: "好，那我這週先出三個版本給你挑，然後")
        var phase = NoteLiveState()
        phase.phase = .running(percent: 35)
        var summarizing = NoteLiveState()
        summarizing.summarizing = true
        var asking = NoteLiveState()
        asking.asking = true
        var notice = NoteLiveState()
        notice.transcriptNotice = "模型載入中，載好後開始出字"
        var emptyRec = rec
        emptyRec.segments = []
        let spoken = spokenNote()
        var speakerFailed = done
        speakerFailed.speakerError = "聲紋模型檔不在"
        var oldNote = done
        oldNote.speakers = nil
        var refreshFailed = spoken
        refreshFailed.refreshError = "轉錄程序沒有回應"
        var refreshing = NoteLiveState()
        refreshing.refreshing = true
        refreshing.phase = .running(percent: 42)
        let renameS2 = SpeakerRenameRequest(speakerID: "s2", displayName: "說話者 1", initialText: "", voiceprintsReadable: true,
                                            firstTime: true)
        let renameUnreadable = SpeakerRenameRequest(speakerID: "s2", displayName: "說話者 1", initialText: "",
                                                    voiceprintsReadable: false, firstTime: true)
        let cases: [Case] = [
            Case(name: "recording", note: rec, live: live, recording: fakeRecordingInfo()),
            Case(name: "recording-notice", note: emptyRec, live: notice, recording: fakeRecordingInfo()),
            Case(name: "recording-highlights", note: rec, recording: fakeRecordingInfo(), tab: .highlights),
            Case(name: "recording-summary", note: rec, recording: fakeRecordingInfo(), tab: .summary),
            Case(name: "recording-summary-noprovider", note: rec, recording: fakeRecordingInfo(), tab: .summary, provider: nil),
            Case(name: "finalizing", note: finalizing, live: phase),
            Case(name: "finalizing-summary", note: finalizing, live: phase, tab: .summary),
            Case(name: "done-transcript", note: done),
            Case(name: "done-interrupted", note: interrupted),
            Case(name: "done-summary", note: done, tab: .summary),
            Case(name: "done-summary-stale", note: stale, tab: .summary),
            Case(name: "done-summary-regenerating", note: done, live: summarizing, tab: .summary),
            Case(name: "done-summary-failed", note: failed, tab: .summary),
            Case(name: "done-summary-generating", note: noSummary, live: summarizing, tab: .summary),
            Case(name: "done-summary-button", note: noSummary, tab: .summary),
            Case(name: "done-summary-noprovider", note: noSummary, tab: .summary, provider: nil),
            Case(name: "done-qa", note: qaDone, live: asking),
            Case(name: "speakers", note: spoken),
            Case(name: "speakers-notice", note: speakerFailed),
            Case(name: "speakers-old-hint", note: oldNote),
            Case(name: "speakers-refresh-failed", note: refreshFailed),
            Case(name: "speakers-refreshing", note: spoken, live: refreshing),
            Case(name: "speakers-rename-first", note: spoken, rename: renameS2, renamePreview: .init(text: "王")),
            Case(name: "speakers-rename-unreadable", note: spoken, rename: renameUnreadable,
                 renamePreview: .init(text: "說話者3", error: "這是保留的名字")),
            Case(name: "speakers-rename-merge", note: spoken, rename: renameS2,
                 renamePreview: .init(text: "王明", confirming: .init(target: .speaker("s1"), name: "王明"))),
        ]
        for c in cases {
            let screen = NoteScreen(notes: [c.note], liveStates: [c.note.id: c.live], recording: c.recording, timelineSec: 768,
                                    providerStatuses: providerStatuses, levels: fakeLevels(), settings: fakeSettings(provider: c.provider),
                                    knownPeople: fakePeople())
            let view = NoteWindowView(noteID: c.note.id, notes: screen, settings: screen.settings, actions: NoteWindowActions(),
                                      initialTab: c.tab, initialRename: c.rename, renamePreview: c.renamePreview)
                .overlay(alignment: .topLeading) { TrafficLights().padding(.leading, 20).padding(.top, 20) }
                .clipShape(RoundedRectangle(cornerRadius: 12))
            render(view, size: CGSize(width: 560, height: 740), dark: dark, name: "note-\(c.name)-\(theme)")
        }
    }

    private static func fakeLevels() -> NoteLevels {
        let l = NoteLevels()
        l.me = 0.7
        l.them = 0.4
        return l
    }

    // MARK: - 選單（自訂的部分）、選單列圖示、app 圖示

    private static func menus() {
        let m = fakeModel()
        let library = HistoryLibrary(list: HistoryList(store: fakeHistory()), model: m)
        library.loadNow()
        let recent = StatusMenuContent.recent(entries: m.history, now: Date(), calendar: .current, appName: { id in
            ["com.tinyspeck.slackmacgap": "Slack"][id]
        })!
        for dark in [false, true] {
            let view = VStack(alignment: .leading, spacing: 4) {
                MenuHeader(status: m.status, holdKey: "右 ⌘")
                Divider().padding(.horizontal, 10)
                RecentView(recent: recent).environmentObject(MenuHover())
            }
            .padding(.vertical, 6)
            .frame(width: 300)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .windowBackgroundColor)))
            render(view.padding(20), size: CGSize(width: 340, height: 200), dark: dark,
                   name: "menu-custom-\(dark ? "dark" : "light")")
        }
        for dark in [false, true] {
            let fg: Color = dark ? .white : .black
            let row = HStack(spacing: 22) {
                ForEach(Array(["待命", "錄音中", "錯誤", "模型載入中"].enumerated()), id: \.offset) { i, label in
                    VStack(spacing: 6) {
                        ZStack(alignment: .topLeading) {
                            Image(nsImage: TrayIcon.image(i == 2 ? .warning : i == 3 ? .dimmed : .plain))
                                .renderingMode(.template).foregroundStyle(fg)
                            if i == 1 { Circle().fill(Color(hex: 0xFF453A)).frame(width: 4.7, height: 4.7).offset(x: 13.4, y: 0.8) }
                        }
                        .frame(width: 18, height: 18)
                        Text(label).font(Fonts.ui(size: 11)).foregroundStyle(fg.opacity(0.7))
                    }
                }
            }
            .padding(14)
            .background(dark ? Color(hex: 0x1D1D1D) : Color(hex: 0xECE9E2))
            render(row, size: CGSize(width: 300, height: 70), dark: dark, name: "menubar-\(dark ? "dark" : "light")")
        }
    }

    private static func icons() {
        let view = HStack(alignment: .bottom, spacing: 18) {
            ForEach([128, 64, 32, 16], id: \.self) { s in
                VStack(spacing: 6) { AppIconImage.View(size: CGFloat(s)); Text("\(s)").font(Fonts.ui(size: 11)) }
            }
        }
        .padding(20)
        render(view, size: CGSize(width: 340, height: 190), dark: false, name: "appicon")
    }

    // MARK: -

    private static func render<V: View>(_ view: V, size: CGSize, dark: Bool, name: String, settle: TimeInterval = 0.5) {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered,
                              defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.backgroundColor = .clear
        window.isOpaque = false
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        // 讓出現動畫跑完
        RunLoop.main.run(until: Date().addingTimeInterval(settle))
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        do {
            try rep.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent("\(name).png"))
        } catch {
            FileHandle.standardError.write(Data("寫不進 \(name).png：\(error)\n".utf8))
            exit(2)
        }
    }
}

/// 截圖裡的紅黃綠鈕（真的視窗由系統畫，離屏畫不出來）。
private struct TrafficLights: View {
    var body: some View {
        HStack(spacing: 8) {
            ForEach([0xFF5F57, 0xFEBC2E, 0x28C840], id: \.self) { c in
                Circle().fill(Color(hex: UInt32(c))).frame(width: 12, height: 12)
            }
        }
    }
}
