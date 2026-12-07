import AppKit
import AVFoundation
import Carbon.HIToolbox
import Combine
import SayCaretCore
import ServiceManagement

/// 系統設定「隱私權與安全性」的分頁。
enum PrivacyPane {
    case accessibility, inputMonitoring, microphone

    var url: URL {
        let anchor = switch self {
        case .accessibility: "Privacy_Accessibility"
        case .inputMonitoring: "Privacy_ListenEvent"
        case .microphone: "Privacy_Microphone"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!
    }
}

/// 選單列 app 的主控：把快捷鍵動作接到麥克風與轉錄，結果接到貼上與歷史，並管權限、提示卡、麥克風選擇、登入項目、歷史保留。
@MainActor
final class AppController: NSObject, NSApplicationDelegate {
    private static let settingsKey = "shortcutSettings"
    private static let loginItemRegisteredKey = "didRegisterLoginItem"
    private static let micSelectionKey = "micSelection"
    private static let holdToTalkMutedKey = "hint.holdToTalk.dontRemind"
    private static let bluetoothMutedKey = "hint.bluetooth.dontRemind"

    private let defaults = UserDefaults.standard
    private let history = HistoryList(store: HistoryStore(root: Paths.history))
    private let mic = MicRecorder(label: "dictation")
    private let paster = Paster()
    private let audioLevel = AudioLevel()
    private var model: AppModel!
    private var transcriber: Transcriber!
    private var notes: NoteController!
    private var speakers: SpeakerLibrary!
    private var noteScreen: NoteScreen!
    private var noteWindows: NoteWindowManager!
    /// 主視窗上有對話框時先等的設定分類（`WindowRouter.Plan.deferredSettings`）；對話框關掉後再走一次入口。
    private var deferredSettings: SettingsCategory?
    /// 這次聽寫已經通知過筆記（決策 3：聽寫的第一下按下到這次按壓有結果為止，筆記「我」那一軌暫存）。
    private var noteDictationOpen = false
    private var terminating = false
    private var monitor: HotkeyMonitor!
    private var hud: HUDController!
    private var menu: StatusMenuController!
    private var library: HistoryLibrary!
    private var mainWindow: MainWindowController!
    private var permissionWindow: PermissionWindowController!
    /// 這次執行已經自動跳出過權限說明視窗的原因；使用者按「稍後再說」後不會每秒又跳出來（下次啟動照樣再跳）。
    private var permissionAutoShown: Set<PrivacyPane> = []
    private var currentID: String?
    private var session: DictationSession?
    /// 點一下放開、等第二下的期間（麥克風開著但音訊不送出）。
    private var awaitingSecondTap = false
    /// 上一個動作是 `.discard(.restart)`：接著的 `.start` 沿用麥克風（決策 20）。
    private var restartPending = false
    private var hints = HintScheduler()
    private var hintPanel: HintPanelController!
    private var hintTimer: Timer?
    /// 麥克風提示卡要等確定是聽寫才顯示（決策 19）。
    private var micHints = MicHintGate()
    private var micHintTimer: Timer?
    private var bluetoothWarned: Set<String> = []  // 這次執行已提示過的藍牙裝置 UID
    private var unavailableWarned: Set<String> = []  // 這次執行已提示過「不在」的 UID；接回來就移除
    private var deviceWatcher: AudioDeviceWatcher?
    private var monitorEverStarted = false
    private var permissionTimer: Timer?
    private var purgeTimer: Timer?
    private var noteTimelineSink: AnyCancellable?
    private var termSignal: DispatchSourceSignal?
    private var requestedInputMonitoring = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let launchedAtLogin = Self.launchedAsLoginItem()
        let settings = (defaults.data(forKey: Self.settingsKey))
            .flatMap { try? JSONDecoder().decode(ShortcutSettings.self, from: $0) } ?? .defaults
        model = AppModel(settings: settings)
        model.appearance = AppearanceSetting.load(defaults)
        refreshLoginItem()
        markWorkerLog()
        transcriber = Transcriber(workerLog: Paths.workerLog, callbackQueue: .main)
        speakers = SpeakerLibrary(root: Paths.support.appendingPathComponent("speakers"), transcriber: transcriber,
                                  history: history)
        notes = NoteController(store: NoteStore(root: Paths.support.appendingPathComponent("notes")),
                               transcriber: transcriber, settings: NoteSettings(), speakers: speakers)
        noteScreen = NoteScreen(engine: notes)
        hud = HUDController(model: model, level: audioLevel)
        hud.onClick = { [weak self] button in self?.capsuleClicked(button) }
        mic.onLevel = { [audioLevel] rms in audioLevel.push(rms: rms) }
        library = HistoryLibrary(list: history, model: model)
        library.start()
        noteWindows = NoteWindowManager(notes: noteScreen, model: model,
                                        openProviderSettings: { [weak self] in self?.route(.settingsFromNote(.provider)) })
        noteWindows.onOpenChange = { [weak self] in self?.updateDock(activate: false) }
        mainWindow = MainWindowController(
            model: model, library: library, notes: noteScreen, notesActions: notesPageActions(), vocab: VocabPageModel(url: Paths.vocab), settingsActions: settingsActions(),
            openSettings: { [weak self] in self?.route(.settings) }, copy: { [weak self] in self?.copyText($0) },
            cancelCapture: { [weak self] in self?.cancelCapture() })
        mainWindow.onOpenChange = { [weak self] in self?.updateDock() }
        mainWindow.onDialogClosed = { [weak self] in
            guard let self, let category = self.deferredSettings else { return }
            self.deferredSettings = nil
            self.route(.settingsFromNote(category))
        }
        permissionWindow = PermissionWindowController(model: model, actions: .init(
            perform: { [weak self] in self?.performPermission($0) },
            done: { [weak self] in self?.route(.permissionDone) },
            relaunch: { [weak self] in self?.relaunch() }))
        permissionWindow.onOpenChange = { [weak self] in self?.updateDock() }
        hintPanel = HintPanelController(
            onButton: { [weak self] hint, button in self?.handleHintButton(hint, button) },
            onClose: { [weak self] in self?.dismissHint() },
            onHover: { [weak self] inside in self?.hintHovered(inside) })
        mic.onInterrupted = { [weak self] reason in self?.micInterrupted(reason) }
        model.micSelection = loadMicSelection()
        refreshDevices()
        deviceWatcher = AudioDeviceWatcher { [weak self] in self?.refreshDevices() }
        menu = StatusMenuController(model: model, actions: menuActions())
        NSApp.mainMenu = mainMenu()

        transcriber.onState = { [weak self] s in
            MainActor.assumeIsolated {
                self?.model.workerState = s
                self?.notes.workerStateChanged(s)
            }
        }
        transcriber.onWorker = { event in
            if let line = event.logLine { AppLog.write(line) }  // lean-memory 第 1 條；程序換人、按需載入（漏網 DECISIONS 31）
        }
        transcriber.onOutcome = { [weak self] o in MainActor.assumeIsolated { self?.handle(o) } }
        transcriber.onLateFinal = { [weak self] late in MainActor.assumeIsolated { self?.handleLate(late) } }
        transcriber.onSpeaker = { [weak self] e in MainActor.assumeIsolated { self?.speakers.handle(e) } }
        model.missingFiles = Paths.missingFiles()
        if model.missingFiles.isEmpty { transcriber.launch() }

        monitor = HotkeyMonitor(settings: settings) { [weak self] actions in
            MainActor.assumeIsolated { self?.handle(actions) }
        }
        hud.onSensingAreaChange = { [weak self] area in self?.monitor.capsuleArea = area }
        checkPermissions()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkPermissions() }
        }

        wireNotes()
        registerLoginItemOnFirstLaunch()
        handleTerminateSignal()
        purgeHistory()
        // 聽寫歷史與筆記錄音的保留期都是「每次啟動和每 24 小時」（筆記：CONTRACT 2.8；啟動那次在 recoverOnLaunch）
        purgeTimer = Timer.scheduledTimer(withTimeInterval: 24 * 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.purgeHistory()
                self?.notes.applyRetention()
            }
        }

        // 第二個實例被手動打開時通知這一個（PRD 再打開 SayCaret）
        DistributedNotificationCenter.default().addObserver(
            forName: .sayCaretManualOpen, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.route(.manualOpen) } }
        // 啟動這一刻權限說明視窗可能剛被上面的權限檢查自動跳出；那不算「原本就開著」，手動打開時只留權限說明視窗
        route(launchedAtLogin ? .loginLaunch : .manualOpen, permissionWasOpen: false)
    }

    /// 系統「重新打開」事件：Finder、Spotlight、`open`、按 Dock 圖示。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        route(.manualOpen)
        return false
    }

    /// 登入時自動啟動的 Apple 事件帶 `keyAELaunchedAsLogInItem`；分不出來就當成手動打開（PRD 主視窗）。
    private static func launchedAsLoginItem() -> Bool {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let login = event?.eventID == AEEventID(kAEOpenApplication)
            && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
        AppLog.write("啟動：\(login ? "登入時自動啟動" : "手動打開")（Apple 事件 \(event.map { String($0.eventID) } ?? "無")）")
        return login
    }

    // MARK: - 視窗路由（PRD 主視窗；規則在 Core 的 WindowRouter）

    private func route(_ entry: WindowRouter.Entry, permissionWasOpen: Bool? = nil) {
        let m = mainWindow.snapshot
        let snapshot = WindowRouter.Snapshot(
            mainOpen: m.open, permissionOpen: permissionWasOpen ?? permissionWindow.isOpen, settingsCategory: m.settings,
            correctionOpen: m.correcting, permissionMissing: model.status.permissionMissing, otherDialogOpen: m.otherDialog)
        let plan = WindowRouter.plan(entry, snapshot)
        if case .settingsFromNote = entry { deferredSettings = plan.deferredSettings }
        if plan.showPermission { permissionWindow.show() }
        // 主視窗在最上層，權限說明視窗留在它後面
        mainWindow.apply(plan)
        // 先開主視窗再關權限說明視窗：中間不會有兩個都關著的瞬間，Dock 圖示不會消失又出現
        if plan.closePermission { permissionWindow.close() }
        updateDock()
    }

    /// 主視窗、權限說明視窗或任何筆記視窗開著時是一般 app（Dock、⌘Tab、螢幕上方選單），全部關掉後只剩選單列圖示。
    /// - Parameter activate: 筆記視窗用快捷鍵、選單、開會提醒開啟時不搶焦點（T2），只改 Dock 狀態、不啟動 app。
    private func updateDock(activate: Bool = true) {
        let regular = WindowRouter.showsInDock(mainOpen: mainWindow.isOpen, permissionOpen: permissionWindow.isOpen,
                                               noteWindowOpen: noteWindows.isAnyOpen)
        let policy: NSApplication.ActivationPolicy = regular ? .regular : .accessory
        guard NSApp.activationPolicy() != policy else { return }
        NSApp.setActivationPolicy(policy)
        if regular && activate { NSApp.activate() }
    }

    private func mainMenu() -> NSMenu {
        let bar = NSMenu()
        func submenu(_ title: String, _ items: [NSMenuItem]) {
            let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let m = NSMenu(title: title)
            items.forEach(m.addItem)
            top.submenu = m
            bar.addItem(top)
        }
        func item(_ title: String, _ action: Selector?, _ key: String, target: AnyObject? = nil,
                  mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            i.target = target
            return i
        }
        submenu("SayCaret", [
            item("關於 SayCaret", #selector(menuAbout), "", target: self),
            .separator(),
            item("設定…", #selector(menuSettings), ",", target: self),
            .separator(),
            item("結束 SayCaret", #selector(NSApplication.terminate(_:)), "q", target: NSApp),
        ])
        submenu("編輯", [
            item("還原", Selector(("undo:")), "z"),
            .separator(),
            item("剪下", #selector(NSText.cut(_:)), "x"),
            item("拷貝", #selector(NSText.copy(_:)), "c"),
            item("貼上", #selector(NSText.paste(_:)), "v"),
            item("全選", #selector(NSText.selectAll(_:)), "a"),
        ])
        submenu("視窗", [
            item("縮到 Dock", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("關閉", #selector(menuClose), "w", target: self),
        ])
        return bar
    }

    @objc private func menuAbout() { route(.about) }
    @objc private func menuSettings() { route(.settings) }

    /// ⌘W 作用在最前面的視窗；權限說明視窗在最前面時＝「稍後再說」。
    @objc private func menuClose() {
        let key = NSApp.keyWindow
        if key === mainWindow.window { return mainWindow.closeCommand() }
        if key === permissionWindow.nsWindow { return permissionWindow.close() }
        key?.performClose(nil)
    }

    // MARK: - 膠囊（PRD 膠囊；規則在 Core 的 CapsuleRules）

    /// 待命展開後點「聽寫」＝按一次鎖定錄音快捷鍵、點「筆記」＝開始筆記；鎖定錄音中點膠囊＝結束（跟再按一次鎖定快捷鍵一樣）；
    /// 紅點計時點了把筆記視窗拉到前面並拿到焦點（T3）。規則在 Core 的 `CapsuleRules`。
    private func capsuleClicked(_ button: CapsuleRules.ExpandedButton?) {
        let state = model.capsuleState
        let click = state == .idle ? (button.map(CapsuleRules.click(button:)) ?? CapsuleRules.click(state)) : CapsuleRules.click(state)
        switch click {
        case .startLocked: handle(monitor.startLocked())
        case .finishLocked: finishExternally()
        case .startNote: startNote(.capsuleNoteButton)
        case .openNoteWindow:
            if let id = notes.recording?.id { noteWindows.open(noteID: id, presentation: WindowRouter.presentation(of: .capsuleTimer)) }
        case .dismissMessage: model.flashBoard.dismissError()
        case nil: break
        }
    }

    /// 主視窗聽寫列、選單「最近一次」的複製：剪貼簿照樣更新，「已複製」只在膠囊待命時顯示，不排隊。
    private func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        if CapsuleRules.showsCopied(model.capsuleState) { flash("已複製", error: false) }
    }

    // MARK: - 快捷鍵 → 錄音

    private func handle(_ actions: [HotkeyAction]) {
        for action in actions {
            switch action {
            case .start(let locked):
                // lean-memory 第 16 條：按聽寫快捷鍵收掉留著的錯誤，照常開始；開始不了下面會再顯示對應的錯誤
                if model.flash?.isError == true { model.flashBoard.dismissError() }
                mainWindow.dictationStarted()
                beginNoteDictation()
                let restart = restartPending
                restartPending = false
                startRecording(locked: locked, restart: restart)
            case .awaitSecondTap:
                awaitingSecondTap = true
                mic.onChunk = nil  // 麥克風繼續開著等第二下，但音訊不送出（saycaret-mvp 2.1）
            case .discard(let reason):
                handleDiscard(reason)
            case .lock:
                guard let id = currentID else { break }
                transcriber.markLocked(id)
                session?.markLocked()
                model.recording = .locked
                showMicHints(micHints.lock())  // 決策 19：轉成鎖定錄音就確定是聽寫
            case .finish(let reason):
                finishRecording()
                if reason == .limit { showHint(.limitReached) }
            case .toggleNote:
                toggleNote(.shortcut)
            }
        }
    }

    private func handleDiscard(_ reason: DiscardReason) {
        // 第二下（.restart）：換一個 id 繼續錄，不重開麥克風；等第二下期間排著的麥克風提示卡留到鎖定時顯示
        let keepMic = reason == .restart
        restartPending = keepMic
        if !keepMic { clearMicHints() }
        let hint = Hint.afterDiscard(reason, voicedMs: session?.voicedMs ?? 0, holdKey: model.settings.hold.displayName)
        discardRecording(keepMic: keepMic)
        // 驗收修正 2：Esc 是使用者自己取消，閃一下「已取消」（不是錯誤）；筆記中聽寫只取消這次聽寫，筆記照錄
        if reason == .escape { flash("已取消", error: false) }
        guard let hint else { return }
        if case .holdToTalk = hint, defaults.bool(forKey: Self.holdToTalkMutedKey) { return }
        showHint(hint)
    }

    /// 2.4 的檢查順序；任何一步擋下都走 `blockRecording`。
    private func startRecording(locked: Bool, restart: Bool) {
        // 開始錄音時的檢查一律適用，不管是哪組快捷鍵（saycaret-mvp 2.10）
        if IsSecureEventInputEnabled() {
            flash("安全輸入中，無法使用", error: false)
            return blockRecording()
        }
        if let reason = model.status.blockingReason {
            flash(reason, error: true)
            return blockRecording()
        }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined:
            // 第一次按時系統跳出詢問，這一次的錄音丟掉（saycaret-mvp 2.8）
            requestMicAccess()
            return blockRecording()
        case .denied, .restricted:
            model.micAuthorization = .denied
            flash("沒有麥克風權限", error: true)
            return blockRecording()
        case .authorized:
            model.micAuthorization = .granted
        @unknown default:
            break
        }
        let since = monitor.recordingSince ?? ProcessInfo.processInfo.systemUptime
        // 決策 20：按兩下轉鎖定時第二下沿用麥克風，跳過 2.4 第 4–7 步；第一下排著的麥克風提示卡這時顯示
        let reuseMic = restart && mic.isRunning
        if !reuseMic {
            var cards: [Hint] = []
            guard let device = chooseDevice(cards: &cards) else {
                queueMicHints(cards, locked: locked, since: since)
                return blockRecording()
            }
            audioLevel.reset()
            do {
                // 啟動在背景做；失敗或逾時跟「一直沒收到音訊」一樣處理（.workstreams/mic-hang）
                try mic.start(device: device) { [weak self] launch in
                    if case .failed = launch { self?.micInterrupted(.neverStarted) }
                }
            } catch {
                AppLog.write("mic 無法啟動：\(error)")
                clearMicHints()
                flash("麥克風無法啟動", error: true)
                return blockRecording()
            }
            if device.isBluetooth, !bluetoothWarned.contains(device.uid), !defaults.bool(forKey: Self.bluetoothMutedKey) {
                cards.append(.bluetooth)
            }
            queueMicHints(cards, locked: locked, since: since)
        } else {
            showMicHints(micHints.lock())
        }
        let id = transcriber.begin(mode: locked ? .locked : .hold)
        let s = DictationSession(id: id, locked: locked)
        currentID = id
        session = s
        awaitingSecondTap = false
        let t = transcriber!
        mic.onChunk = { [weak self] chunk in
            t.append(id, pcm16: chunk)
            // 上限只認熱鍵狀態機的 .finish(.limit)（決策 5）
            if s.push(chunk) == .silence {
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.stopForSilence(id) } }
            }
        }
        model.recordingSince = since
        model.recording = locked ? .locked : .hold
    }

    /// 2.4 第 4、5 步：沒有任何輸入裝置 → nil（T13 卡）；選的那支不在 → 系統預設（T15 卡）。
    private func chooseDevice(cards: inout [Hint]) -> AudioInputDevice? {
        let inputs = AudioDevices.inputs()
        guard let fallback = AudioDevices.defaultInput() ?? inputs.first else {
            cards.append(.noMic)
            return nil
        }
        guard let selection = model.micSelection else { return fallback }
        if let chosen = inputs.first(where: { $0.uid == selection.uid }) {
            unavailableWarned.remove(selection.uid)
            return chosen
        }
        if !unavailableWarned.contains(selection.uid) { cards.append(.micUnavailable(fallback: fallback.name)) }
        return fallback
    }

    private func queueMicHints(_ cards: [Hint], locked: Bool, since: TimeInterval) {
        micHintTimer?.invalidate()
        micHintTimer = nil
        showMicHints(micHints.queue(cards, locked: locked, since: since))
        guard let deadline = micHints.deadline else { return }
        micHintTimer = Timer.scheduledTimer(
            withTimeInterval: max(0, deadline - ProcessInfo.processInfo.systemUptime), repeats: false
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.showMicHints(self.micHints.check(pureHoldPress: self.monitor.isPureHoldPress,
                                                      awaitingSecondTap: self.awaitingSecondTap))
            }
        }
    }

    /// 一次只顯示一張（排在前面的優先）；真的顯示了才記下「這次執行已提示過」，沒顯示的下次還會提示。
    private func showMicHints(_ cards: [Hint]) {
        guard let shown = cards.first(where: { showHint($0) }) else { return }
        switch shown {
        case .bluetooth: if let uid = mic.device?.uid { bluetoothWarned.insert(uid) }
        case .micUnavailable: if let uid = model.micSelection?.uid { unavailableWarned.insert(uid) }
        default: break
        }
    }

    private func clearMicHints() {
        micHintTimer?.invalidate()
        micHintTimer = nil
        micHints.clear()
    }

    /// 這次沒有真的開始錄音：清掉 app 端狀態，也讓熱鍵狀態機回到待命，否則鎖定錄音快捷鍵開始的那次
    /// 會讓狀態機停在鎖定，下一次按快捷鍵被當成「結束」吃掉（saycaret-mvp DECISIONS 14）。
    private func blockRecording() {
        discardRecording(keepMic: false)
        monitor.endExternally()
    }

    private func discardRecording(keepMic: Bool) {
        if let id = currentID { transcriber.cancel(id) }
        currentID = nil
        session = nil
        awaitingSecondTap = false
        mic.onChunk = nil
        if !keepMic {
            mic.stop()
            endNoteDictation(discarded: true)  // 被丟掉：筆記暫存的真實音訊補回去（決策 3）
        }
        model.recording = nil
    }

    private func finishRecording() {
        guard let id = currentID, !awaitingSecondTap else { return discardRecording(keepMic: false) }
        // saycaret-mvp 決策 8：記下錄音結束這一刻的前景 app，`end` 也在這一刻送出
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        mic.stop()  // 先把排隊中的音訊與剩餘不滿一塊的送完
        mic.onChunk = nil
        transcriber.finish(id, frontApp: front)
        currentID = nil
        session = nil
        model.recording = nil
        model.pending += 1
        endNoteDictation(discarded: false)  // 送出：筆記那段換成等長靜音（決策 3）
    }

    /// 決策 6：狀態機外面觸發的結束，先讓熱鍵狀態機回到待命，再收尾送出。
    private func finishExternally() {
        monitor.endExternally()
        finishRecording()
    }

    /// 鎖定錄音連續 2 分鐘沒聲音（T4、T5）。
    private func stopForSilence(_ id: String) {
        guard currentID == id, let s = session else { return }
        let voiced = s.voicedMs > 0
        AppLog.write("鎖定錄音沒聲音自動結束（有聲 \(s.voicedMs)ms）")
        finishExternally()
        showHint(.silence(voiced: voiced))
    }

    /// 決策 15：麥克風中斷一律結束、送出已錄的部分、跳卡；一直沒收到音訊當成無法啟動。
    private func micInterrupted(_ reason: MicRecorder.Interruption) {
        guard currentID != nil else { return }
        if reason == .neverStarted {
            clearMicHints()
            flash("麥克風無法啟動", error: true)
            return blockRecording()
        }
        if awaitingSecondTap {
            clearMicHints()
            return blockRecording()
        }
        finishExternally()
        showHint(.micInterrupted)
    }

    // MARK: - 轉錄結果 → 貼上、歷史

    private func handle(_ o: Transcriber.Outcome) {
        if let line = o.logLine { AppLog.write(line) }  // 失敗與轉不出字留紀錄（漏網 DECISIONS 31）
        if o.error != nil {
            model.pending -= 1
            save(o.entry(pasted: false), pcm16: o.pcm16)
            flash(CapsuleFlashBoard.transcriptionFailed, error: true, dictationID: o.id)
            return
        }
        if let truncated = o.final?.vocabTruncated { model.vocabTruncated = truncated }
        guard let final = o.final, !final.isBlank else {
            model.pending -= 1  // 沒講話：不貼、不存歷史（2.4）；告訴使用者沒聽到（lean-memory 第 16 條）
            flash(CapsuleFlashBoard.nothingHeard, error: false)
            return
        }
        paster.enqueue(o.text, expectedApp: o.frontApp) { [weak self] result in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.model.pending -= 1
                if result == .copied { self.flash("已複製，可自行貼上", error: false) }
                self.save(o.entry(pasted: result == .pasted), pcm16: o.pcm16)
            }
        }
    }

    /// 逾時但沒殺程序的那次聽寫晚到的結果（lean-memory 第 16 條）：不貼上、不送取聲紋，只補寫歷史那一筆；
    /// 膠囊還留著那一次的「轉錄失敗」時換成「已轉出，存在歷史」。空字串、改正過的那筆不動，膠囊也不變。
    private func handleLate(_ late: Transcriber.LateFinal) {
        AppLog.write(late.logLine)
        guard let final = late.final else { return }
        library.applyLateFinal(id: late.id, final: final) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let applied):
                if model.historyError == .writeFailed { model.historyError = nil }
                if applied { expireLater(model.flashBoard.lateResult(dictationID: late.id)) }
            case .failure:
                model.historyError = .writeFailed
            }
        }
    }

    private func save(_ entry: HistoryEntry, pcm16: Data) {
        do {
            try library.save(entry, pcm16: pcm16)
            if model.historyError == .writeFailed { model.historyError = nil }
            speakers.dictationSaved(entry)  // 背景取「我」的聲紋樣本（speakers 第 1 條）
        } catch {
            model.historyError = .writeFailed
        }
    }

    /// 膠囊短訊息：錯誤留著、非錯誤約 2 秒消失（規則在 Core 的 `CapsuleFlashBoard`，lean-memory 第 16 條）。
    private func flash(_ text: String, error: Bool, dictationID: String? = nil) {
        expireLater(model.flashBoard.show(text, error: error, dictationID: dictationID))
    }

    private func expireLater(_ flash: CapsuleFlash?) {
        guard let flash, let after = flash.expiresAfter else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + after) { [weak self] in
            MainActor.assumeIsolated { if self?.model.flash == flash { self?.model.flashBoard.expire(flash) } }
        }
    }

    // MARK: - 權限

    /// 值變了才寫：`@Published` 同值也會發變更，每秒的權限檢查會讓觀察 model 的畫面（主視窗各頁都常駐）每秒重算，
    /// 閒置 CPU 過門檻（lean-memory T25）。
    private func publish<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<AppModel, T>, _ value: T) {
        if model[keyPath: keyPath] != value { model[keyPath: keyPath] = value }
    }

    private func checkPermissions() {
        // 麥克風權限在系統設定改了也跟著更新；權限說明視窗每秒照實顯示（PRD 權限說明視窗）
        publish(\.micAuthorization, Self.micAuthorization())
        defer { publish(\.inputMonitoringGranted, monitor.isRunning || CGPreflightListenEventAccess()) }
        // 決策 16：從輔助使用清單「移除」時 AXIsProcessTrusted() 可能仍回傳 true，監聽開著時另外探測建不建得起 tap
        let trusted = monitor.isRunning ? HotkeyMonitor.isAccessibilityUsable() : AXIsProcessTrusted()
        guard trusted else {
            publish(\.accessibilityMissing, true)
            if monitor.isRunning {
                revokeAccessibility()
            } else if !monitorEverStarted {
                // 說明視窗只在啟動時沒權限才跳；執行中被撤銷只跳提示卡（說明視窗會搶焦點）
                autoShowPermissionWindow(for: .accessibility)
            }
            return
        }
        publish(\.accessibilityMissing, false)
        if monitor.isRunning { return }
        if monitor.start() {
            if monitorEverStarted { AppLog.write("輔助使用權限恢復，重新監聽快捷鍵") }
            monitorEverStarted = true
            publish(\.inputMonitoringMissing, false)
            publish(\.needsRelaunch, false)
            // 權限說明視窗開著就留著，換成「完成」畫面（PRD T43）
            if hints.current == .accessibilityRevoked { dismissHint() }
            return
        }
        // 輔助使用開了 tap 還是建立失敗 → 請求輸入監控；允許了還是不行就請使用者重開（saycaret-mvp 決策 9、T26）
        if !CGPreflightListenEventAccess() {
            publish(\.inputMonitoringMissing, true)
            if !requestedInputMonitoring {
                requestedInputMonitoring = true
                CGRequestListenEventAccess()
            }
            autoShowPermissionWindow(for: .inputMonitoring)
        } else {
            publish(\.inputMonitoringMissing, false)
            publish(\.needsRelaunch, true)
        }
    }

    /// 缺輔助使用或輸入監控時自動跳出（跟改版前一樣，每種原因這次執行只跳一次；麥克風被拒不跳）。
    private func autoShowPermissionWindow(for pane: PrivacyPane) {
        guard permissionAutoShown.insert(pane).inserted else { return }
        permissionWindow.show()
        updateDock()
    }

    private static func micAuthorization() -> PermissionSheet.Mic {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .granted
        case .notDetermined: .notDetermined
        default: .denied
        }
    }

    private func requestMicAccess() {
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.model.micAuthorization = Self.micAuthorization() }
            }
        }
    }

    private func performPermission(_ action: PermissionSheet.Action) {
        switch action {
        case .requestMic: requestMicAccess()
        case .openSettings(.microphone): openPrivacy(.microphone)
        case .openSettings(.accessibility): openPrivacy(.accessibility)
        case .openSettings(.inputMonitoring): openPrivacy(.inputMonitoring)
        }
    }

    /// 決策 16：tap 開著時被撤銷可能卡住整台 Mac 的鍵盤滑鼠，立刻停掉作廢；不管在哪個階段都收尾。
    /// 錄音中的照樣轉錄，貼不上就放剪貼簿（`Paster` 看權限走「已複製」）。
    private func revokeAccessibility() {
        AppLog.write("輔助使用權限被撤銷，停止監聽快捷鍵")
        monitor.stop()
        monitor.endExternally()
        monitor.resetKeys()
        clearMicHints()
        restartPending = false
        finishRecording()
        showHint(.accessibilityRevoked)
    }

    private func openPrivacy(_ pane: PrivacyPane) {
        if pane == .accessibility {
            // 帶 prompt 呼叫一次，SayCaret 才會出現在輔助使用清單裡讓使用者打開
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }
        NSWorkspace.shared.open(pane.url)
    }

    // MARK: - 提示卡

    @discardableResult
    private func showHint(_ hint: Hint) -> Bool {
        let shown = hints.show(hint, at: ProcessInfo.processInfo.systemUptime)
        // 開會提醒被粘性卡擋下＝沒有顯示：照 api-b2 自己回報「被取代」（不算沒理）
        if !shown, case .meetingReminder = hint { notes.meetingBubbleEnded(.replaced) }
        drainEndedHints()
        guard shown else { return false }
        refreshHint()
        return true
    }

    private func dismissHint() {
        hints.dismiss()
        drainEndedHints()
        refreshHint()
    }

    /// 每次 `show`／`advance`／`dismiss` 之後取走卡片結束紀錄，開會卡轉給開會提醒狀態機（只有停滿算「沒理」，T10）。
    private func drainEndedHints() {
        for ended in hints.takeEnded() where ended.hint.isMeetingCard { notes.meetingBubbleEnded(ended.reason) }
    }

    private func hintHovered(_ inside: Bool) {
        hints.setHovered(inside, at: ProcessInfo.processInfo.systemUptime)
        refreshHint()
    }

    /// 依排程顯示或收起面板，並在下一次到期時再檢查一次。
    private func refreshHint() {
        hintTimer?.invalidate()
        hintTimer = nil
        hud.hintShowing = hints.current != nil
        guard let hint = hints.current else {
            hintPanel.hide()
            hud.pinned = false
            return
        }
        hud.pinned = false
        hintPanel.show(hint, capsuleBottom: hud.placeAndGetCapsuleBottom(), deadline: hints.deadline)
        hud.pinned = true  // 卡片顯示期間膠囊不換螢幕（決策 9）
        guard let deadline = hints.deadline else { return }
        hintTimer = Timer.scheduledTimer(
            withTimeInterval: max(0, deadline - ProcessInfo.processInfo.systemUptime), repeats: false
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.hints.advance(to: ProcessInfo.processInfo.systemUptime)
                self.drainEndedHints()
                if self.hints.current == nil { self.refreshHint() }
            }
        }
    }

    /// 決策 17：錄音中按「換麥克風」只打開設定（主視窗的設定對話框「麥克風」），這次錄音照用原本的裝置。
    private func handleHintButton(_ hint: Hint, _ button: Hint.Button) {
        dismissHint()
        switch button {
        case .dontRemind:
            if case .holdToTalk = hint { defaults.set(true, forKey: Self.holdToTalkMutedKey) }
            if hint == .bluetooth { defaults.set(true, forKey: Self.bluetoothMutedKey) }
        case .switchMic, .chooseMic:
            route(.chooseMic)
        case .openSoundSettings:
            NSWorkspace.shared.open(SystemSettingsLinks.soundInput)
        case .openAccessibilitySettings:
            openPrivacy(.accessibility)
        case .startNote:
            startNote(.meetingReminder)
        case .dontRemindApp:
            if case .meetingReminder(let id?, let name, _) = hint { notes.ignoreMeetingApp(bundleID: id, name: name ?? id) }
        case .turnOffMeetingReminder:
            notes.turnOffMeetingReminders()
        case .keepMeetingReminder:
            notes.keepMeetingReminding()
        case .openMicPermissionSettings:
            openPrivacy(.microphone)
        case .openSystemAudioSettings:
            NSWorkspace.shared.open(SystemSettingsLinks.audioCapture)
        case .retryNoteMic, .endNote:
            notes.handleHintButton(button)
        case .keepRecordingNote:
            break  // 只收卡（上面已 dismiss）
        }
    }

    // MARK: - 麥克風選擇（2.5）

    private func refreshDevices() {
        model.inputDevices = AudioDevices.inputs()
        model.defaultInputName = AudioDevices.defaultInput()?.name
        guard let selection = model.micSelection,
              let device = model.inputDevices.first(where: { $0.uid == selection.uid }) else { return }
        // 「選的麥克風不在」同一支只提示一次；接回來之後又不見時再提示
        unavailableWarned.remove(selection.uid)
        // 決策 12：存「最後一次看到的名稱」，裝置不在時選單才顯示得出來
        if device.name != selection.name { selectMic(MicSelection(uid: device.uid, name: device.name)) }
    }

    private func loadMicSelection() -> MicSelection? {
        guard let data = defaults.data(forKey: Self.micSelectionKey) else { return nil }
        do {
            return try JSONDecoder().decode(MicSelection.self, from: data)
        } catch {
            // 設定壞掉：回到系統預設（跟沒選一樣），記下來以便查
            AppLog.write("麥克風設定讀不了，改用系統預設：\(error)")
            return nil
        }
    }

    private func selectMic(_ selection: MicSelection?) {
        model.micSelection = selection
        if let selection, let data = try? JSONEncoder().encode(selection) {
            defaults.set(data, forKey: Self.micSelectionKey)
        } else {
            defaults.removeObject(forKey: Self.micSelectionKey)
        }
    }

    // MARK: - 快捷鍵設定

    private func beginCapture(_ role: ShortcutRole) {
        // 筆記錄音中三組都不能編輯（T5）
        guard model.recording == nil, model.capturing == nil, model.noteRecording == nil else { return }
        model.captureError = nil
        model.capturing = role
        monitor.beginRecording { [weak self] outcome in
            MainActor.assumeIsolated { self?.finishCapture(role, outcome) }
        }
    }

    private func finishCapture(_ role: ShortcutRole, _ outcome: ShortcutRecorder.Outcome) {
        guard model.capturing == role else { return }
        model.capturing = nil
        guard case .captured(let keys) = outcome else { return }
        // 規則與跟另兩組的比對都在 Core（`ShortcutSettings.applying`）；有錯就顯示原因、設定不變
        switch model.settings.applying(keys, to: role) {
        case .failure(let error): model.captureError = (role, error.message)
        case .success(let updated): save(updated)
        }
    }

    private func cancelCapture() {
        guard model.capturing != nil else { return }
        monitor.cancelRecording()
        model.capturing = nil
    }

    private func save(_ settings: ShortcutSettings) {
        model.settings = settings
        model.captureError = nil
        monitor.settings = settings
        if let data = try? JSONEncoder().encode(settings) { defaults.set(data, forKey: Self.settingsKey) }
    }

    // MARK: - 選單

    private func menuActions() -> StatusMenuController.Actions {
        .init(
            toggleNote: { [weak self] in self?.toggleNote(.menu) },
            openMain: { [weak self] in self?.route(.menuOpen) },
            editVocab: { [weak self] in self?.route(.editVocab) },
            openSettings: { [weak self] in self?.route(.settings) },
            refreshLoginItem: { [weak self] in self?.refreshLoginItem() },
            toggleLoginItem: { [weak self] in self?.toggleLoginItem() },
            retryWorker: { [weak self] in self?.transcriber.retry() },
            relaunch: { [weak self] in self?.relaunch() },
            openPrivacy: { [weak self] pane in self?.openPrivacy(pane) },
            copyRecent: { [weak self] text in self?.copyText(text) },
            selectMic: { [weak self] sel in self?.selectMic(sel) },
            quit: { NSApp.terminate(nil) })
    }

    private func settingsActions() -> SettingsActions {
        .init(
            editShortcut: { [weak self] in self?.beginCapture($0) },
            resetShortcuts: { [weak self] in self?.save(.defaults) },
            selectMic: { [weak self] in self?.selectMic($0) },
            toggleLoginItem: { [weak self] in self?.toggleLoginItem() },
            setAppearance: { [weak self] in self?.setAppearance($0) },
            openLogs: { [weak self] in self?.openLogs() })
    }

    /// 外觀改了馬上生效：主視窗、設定、權限說明視窗；膠囊和提示卡一律黑底不變（PRD 主題色）。
    private func setAppearance(_ a: AppearanceSetting) {
        model.appearance = a
        defaults.set(a.rawValue, forKey: AppearanceSetting.key)
        mainWindow.window?.appearance = a.nsAppearance
        noteWindows.applyAppearance()
        permissionWindow.applyAppearance()
    }

    private func openLogs() {
        let dir = Paths.workerLog.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            model.logsError = "記錄檔資料夾建立失敗"
            return
        }
        model.logsError = NSWorkspace.shared.open(dir) ? nil : "打不開記錄檔資料夾"
    }

    private func refreshLoginItem() {
        model.loginItemEnabled = SMAppService.mainApp.status == .enabled
    }

    /// 只在第一次啟動時註冊一次；之後勾選一律反映系統實際狀態，不再自動加回去（決策 14、T23）。
    private func registerLoginItemOnFirstLaunch() {
        guard !defaults.bool(forKey: Self.loginItemRegisteredKey) else { return }
        defaults.set(true, forKey: Self.loginItemRegisteredKey)
        do {
            try SMAppService.mainApp.register()
        } catch {
            model.loginItemError = "登入項目註冊失敗"
        }
        refreshLoginItem()
    }

    private func toggleLoginItem() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
            model.loginItemError = nil
        } catch {
            model.loginItemError = service.status == .enabled ? "登入項目移除失敗" : "登入項目註冊失敗"
        }
        refreshLoginItem()
    }

    /// worker.log 一直往後接；每次 app 啟動先寫一行分隔，才分得出每次啟動的「模型載入完成（…）」。
    /// 寫不進去不影響轉錄（`LogFile` 略過）；轉錄程序自己開 log 失敗時會在 Transcriber 那邊變成啟動失敗。
    private func markWorkerLog() {
        LogFile.append("--- SayCaret 啟動 \(Date().formatted(.iso8601)) ---\n", to: Paths.workerLog)
    }

    // MARK: - 筆記（C2-6；規則在 Core 的 `WindowRouter`、`HintScheduler`、`MeetingReminder`，引擎在 `NoteController`）

    private func wireNotes() {
        notes.onHint = { [weak self] hint in self?.showHint(hint) }
        notes.onMeeting = { [weak self] event in self?.handleMeeting(event) }
        notes.micSelectionUID = { [weak self] in self?.model.micSelection?.uid }
        noteTimelineSink = notes.$timelineSec.sink { [weak self] in self?.model.noteTimelineSec = $0 }
        notes.onRecordingChanged = { [weak self] info in
            guard let self else { return }
            self.model.noteRecording = info
            if info != nil {
                // 開始筆記（任何方式）：編輯中的快捷鍵取消（T5）、開會提醒泡泡與「要關掉開會提醒嗎？」立刻收掉（T6）
                self.cancelCapture()
                self.hints.dismissMeetingCards()
                self.drainEndedHints()
                self.refreshHint()
            }
            self.updateDock(activate: false)
        }
        notes.reloadNotes()
        Task { await notes.recoverOnLaunch() }
        speakers.startBackfill(before: Date())  // 歷史錄音補算「我」的聲紋（speakers 第 1 條），程序 ready 後才送
        notes.startMeetingDetection()
    }

    private func handleMeeting(_ event: MeetingEvent) {
        switch event {
        case .showReminder(let bundleID, let appName):
            showHint(.meetingReminder(bundleID: bundleID, appName: appName, noteKey: model.settings.noteKeyName))
        case .showOffPrompt:
            showHint(.meetingReminderOff)
        case .dismissBubble:
            hints.dismissMeetingCards()
            drainEndedHints()
            refreshHint()
        }
    }

    /// 快捷鍵、選單、頁首鍵：沒在錄就開始，在錄就結束。
    private func toggleNote(_ entry: WindowRouter.NoteWindowEntry) {
        if notes.isRecording { stopNote() } else { startNote(entry) }
    }

    /// 同一時間最多一份（T6）：已經在錄就只把那份的視窗拉出來。`entry` 決定視窗要不要搶焦點。
    private func startNote(_ entry: WindowRouter.NoteWindowEntry) {
        if let id = notes.recording?.id {
            noteWindows.open(noteID: id, presentation: WindowRouter.presentation(of: entry))
            return
        }
        cancelCapture()
        Task {
            guard await notes.start(), let id = notes.recording?.id else { return }  // 失敗原因已經由 `onHint` 變成提示卡
            noteWindows.open(noteID: id, presentation: WindowRouter.presentation(of: entry))
        }
    }

    private func stopNote() {
        Task { _ = await notes.stop() }
    }

    private func notesPageActions() -> NotesPageActions {
        NotesPageActions(
            toggleNote: { [weak self] in self?.toggleNote(.notesPageStartButton) },
            openNote: { [weak self] id, entry in
                guard let self else { return }
                self.noteWindows.open(noteID: id, presentation: WindowRouter.presentation(of: entry))
            },
            requestDelete: { [weak self] note in self?.mainWindow.state.deletingNote = note })
    }

    /// 聽寫的第一下按下（決策 3）：筆記「我」那一軌開始暫存。按兩下轉鎖定時第二下沿用，不重複通知。
    private func beginNoteDictation() {
        guard !noteDictationOpen else { return }
        noteDictationOpen = true
        notes.dictationBegan()
    }

    private func endNoteDictation(discarded: Bool) {
        guard noteDictationOpen else { return }
        noteDictationOpen = false
        notes.dictationEnded(discarded: discarded)
    }

    /// `kill`（SIGTERM）跟選單「結束」一樣走 `applicationShouldTerminate`（決策 10）；預設處理會直接結束 process，
    /// 錄音中的筆記會被當成當掉（下次標「完成（曾中斷）」）。
    private func handleTerminateSignal() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { NSApp.terminate(nil) }
        source.resume()
        termSignal = source
    }

    /// 選單「結束」、登出、關機：錄音中的筆記照「結束」處理到寫完檔頭為止，不等整理（決策 10、T49）。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating else { return .terminateLater }
        terminating = true
        noteWindows.flushAll()
        Task {
            await notes.prepareForTermination()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func purgeHistory() {
        library.purgeExpired(now: Date()) { [weak self] ok in
            if !ok { self?.model.historyError = .purgeFailed }
        }
    }

    private func relaunch() {
        // 新的實例等舊的結束後才啟動，免得被單一實例檢查擋掉
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        do {
            try p.run()
        } catch {
            flash("無法重開，請從應用程式資料夾手動打開 SayCaret", error: true)
            return
        }
        NSApp.terminate(nil)
    }
}

extension Notification.Name {
    /// 第二個實例被手動打開時通知已在跑的那一個（PRD 再打開 SayCaret；`main.swift` 發、`AppController` 收）。
    static let sayCaretManualOpen = Notification.Name("com.oscarsekai.SayCaret.manualOpen")
}
