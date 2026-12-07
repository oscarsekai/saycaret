import AVFoundation
import AppKit
import Foundation
import SayCaretCore

/// 筆記的音訊來源：真的硬體（`NoteRecorder`）或模擬模式（`NoteSimulator` 用檔案餵）。`NoteController` 只認這個介面，
/// 所以模擬模式跑的是同一條開始、結束、整理、摘要路徑。
@MainActor
protocol NoteAudioSource: AnyObject {
    var onHint: ((Hint) -> Void)? { get set }
    var onTracks: ((NoteTracksAvailable) -> Void)? { get set }
    /// 錄音自己要求結束（磁碟不足，T28）。
    var onRequestStop: (() -> Void)? { get set }
    var onLevel: ((Note.Track, Float) -> Void)? { get set }
    var onTimeline: ((Double) -> Void)? { get set }
    func start() async -> NoteRecorder.Started?
    func stop() -> NoteIngest.Summary
    func dictationBegan()
    func dictationEnded(discarded: Bool)
    func retryMic()
}

/// 一份筆記的兩軌硬體錄音（CONTRACT 2.3）：麥克風（「我」，筆記專用的 `MicRecorder` 實例）加 process tap（「對方」），
/// 音訊交給 `NoteIngest` 寫檔、補靜音、送轉錄；這裡管看門狗、重建、tap 健康檢查、15 分鐘沒聲音、磁碟、睡眠。
/// 由 `NoteController` 擁有；模擬模式不經過這裡（直接餵 `NoteIngest`）。
///
/// 錯誤：失敗都變成提示卡（`onHint`）與軌數變化（`onTracks`），不丟例外；`start` 兩軌都建不起來時回傳 nil。
/// 副作用：開關麥克風與 tap、註冊系統睡眠與裝置通知、每 0.5 秒一個計時器。主執行緒使用。
@MainActor
final class NoteRecorder: NoteAudioSource {
    struct Started {
        let tracks: NoteTracksAvailable
        /// 音檔要不要留：沒有輸入裝置時「我」那一軌的檔照留（補靜音，等新裝置接回）；權限被拒、啟動失敗才不留。
        let keepsMeFile: Bool
        let keepsThemFile: Bool
        init(tracks: NoteTracksAvailable, keepsMeFile: Bool = true, keepsThemFile: Bool = true) {
            self.tracks = tracks; self.keepsMeFile = keepsMeFile; self.keepsThemFile = keepsThemFile
        }
    }

    var onHint: ((Hint) -> Void)?
    var onTracks: ((NoteTracksAvailable) -> Void)?
    var onRequestStop: (() -> Void)?
    /// 音量（0…1 的 RMS，主執行緒，約 30Hz）。
    var onLevel: ((Note.Track, Float) -> Void)?
    /// 時間軸秒數，約每 0.5 秒。
    var onTimeline: ((Double) -> Void)?

    let ingest: NoteIngest
    private let folder: URL
    private let micSelectionUID: String?
    private let mic = MicRecorder(label: "note", startupTimeout: 1e9)  // 開始後 5 秒的規則由 NoteMicRules 管
    private let tap = SystemAudioTap()
    private var micRules = NoteMicRules()
    private var tapHealth: TapHealth
    private var idleWatch = NoteIdleWatch()
    private var timer: Timer?
    private var deviceWatcher: AudioDeviceWatcher?
    private var observers: [NSObjectProtocol] = []
    private var micOn = false
    private var tapOn = false
    private var tapWanted = false
    private var tapRetryAt: TimeInterval = 0
    private var sleeping = false
    private var lastTick: TimeInterval = 0
    private var lastDiskCheck: TimeInterval = 0
    private var diskReadLogged = false
    private var lastIdleCheck: TimeInterval = 0
    private var lastPlayingCheck: TimeInterval = 0
    private var lastMeLevel: TimeInterval = 0
    private var lastThemLevel: TimeInterval = 0
    private var tracks: NoteTracksAvailable = .both

    /// - Parameters:
    ///   - micSelectionUID: 設定裡選的麥克風 uid；nil＝系統預設。
    init(folder: URL, ingest: NoteIngest, micSelectionUID: String?) {
        self.folder = folder
        self.ingest = ingest
        self.micSelectionUID = micSelectionUID
        tapHealth = TapHealth(startedAt: ProcessInfo.processInfo.systemUptime)
    }

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    // MARK: - 開始（2.3 開始前的檢查表）

    /// 建麥克風與 tap。權限詢問在第一次啟動時由系統跳出：麥克風尚未決定時這裡會等使用者回答。
    /// 兩軌都建不起來回傳 nil（呼叫端清掉資料夾、跳「無法開始筆記」）。
    func start() async -> Started? {
        var hints: [Hint] = []
        var micOK = false
        var meFile = true
        var auth = AVCaptureDevice.authorizationStatus(for: .audio)
        if auth == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            auth = AVCaptureDevice.authorizationStatus(for: .audio)
        }
        if auth != .authorized {
            hints.append(.noteNoMicPermission)
            meFile = false
        } else if let device = chooseDevice(hints: &hints) {
            // 等背景啟動的結果（最多 MicLaunchGate.timeout），主執行緒不卡
            micOK = await withCheckedContinuation { done in
                let sent = startMic(device) { [weak self] launch in
                    if case .failed(let failure) = launch {
                        AppLog.write("筆記麥克風無法啟動：\(failure)")
                        self?.micOn = false
                    }
                    done.resume(returning: launch == .started)
                }
                if !sent { done.resume(returning: false) }
            }
            if !micOK { hints.append(.noteNoMic); meFile = false }
        } else {
            // 沒有任何輸入裝置（2.3、T17）：跟錄音中失去裝置一樣，「我」補靜音，有新裝置接上時自動接回；檔案照留
            hints.append(.noteNoMic)
            _ = micRules.noInputDevice()
        }
        if !meFile { ingest.dropTrack(.me) }

        tapWanted = true
        let tapOK = startTap()
        if !tapOK {
            tapWanted = false
            hints.append(.noteTapFailed)
            ingest.dropTrack(.them)
        }
        guard micOK || tapOK else {
            mic.stop()
            return nil
        }
        micOn = micOK
        tracks = micOK && tapOK ? .both : (micOK ? .meOnly : .themOnly)
        for h in hints { onHint?(h) }
        let t = now
        lastTick = t; lastDiskCheck = t; lastIdleCheck = t; lastPlayingCheck = t
        startTimerAndObservers()
        return Started(tracks: tracks, keepsMeFile: meFile, keepsThemFile: tapOK)
    }

    /// 2.3：選的麥克風不在 → 系統預設並跳卡；沒有任何輸入裝置 → nil（呼叫端跳卡）。
    private func chooseDevice(hints: inout [Hint]) -> AudioInputDevice? {
        let inputs = AudioDevices.inputs()
        guard let fallback = AudioDevices.defaultInput() ?? inputs.first else { return nil }
        guard let uid = micSelectionUID else { return fallback }
        if let chosen = inputs.first(where: { $0.uid == uid }) { return chosen }
        hints.append(.micUnavailable(fallback: fallback.name))
        return fallback
    }

    /// 送出啟動；被擋下（上一次啟動卡住還沒回來）回傳 false。送出了的話結果在 `launched` 回報恰好一次。
    private func startMic(_ device: AudioInputDevice, launched: @escaping @MainActor (MicRecorder.Launch) -> Void) -> Bool {
        mic.onChunk = { [weak self] chunk in
            guard let self else { return }
            self.ingest.push(.me, chunk)
            DispatchQueue.main.async { MainActor.assumeIsolated { self.micRules.chunkReceived() } }
        }
        mic.onLevel = { [weak self] rms in self?.level(.me, rms) }
        mic.onInterrupted = { [weak self] _ in self?.micInterrupted() }
        do {
            try mic.start(device: device, onLaunch: launched)
        } catch {
            AppLog.write("筆記麥克風無法啟動：\(error)")
            micOn = false
            return false
        }
        micOn = true
        micRules.micStarted(at: now)
        return true
    }

    private func startTap() -> Bool {
        tap.onChunk = { [weak self] chunk in
            guard let self else { return }
            let zero = !chunk.contains { $0 != 0 }
            self.ingest.push(.them, chunk)
            DispatchQueue.main.async { MainActor.assumeIsolated { self.tapChunk(allZero: zero) } }
        }
        tap.onLevel = { [weak self] rms in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.level(.them, rms) } }
        }
        tap.onEvent = { [weak self] event in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.tapOn else { return }
                    let actions = event == .outputDeviceChanged ? self.tapHealth.outputDeviceChanged()
                        : self.tapHealth.mainDeviceDied()
                    self.apply(actions)
                }
            }
        }
        do {
            try tap.start()
        } catch {
            AppLog.write("筆記 tap 無法建立：\(error)")
            tapOn = false
            return false
        }
        tapOn = true
        return true
    }

    // MARK: - 結束

    /// 停麥克風與 tap（麥克風會先把還不滿一塊的音訊交出），補齊兩軌、寫完檔頭。
    func stop() -> NoteIngest.Summary {
        timer?.invalidate()
        timer = nil
        for o in observers { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        observers = []
        deviceWatcher = nil
        mic.onInterrupted = nil
        mic.stop()
        micOn = false
        tap.stop()
        tapOn = false
        return ingest.finish()
    }

    // MARK: - 聽寫（決策 3）

    func dictationBegan() { ingest.dictationBegan() }
    func dictationEnded(discarded: Bool) { ingest.dictationEnded(discarded: discarded) }

    // MARK: - 麥克風規則（NoteMicRules）

    private func micInterrupted() {
        guard !sleeping, micOn else { return }
        apply(micRules.interrupted(at: now))
    }

    /// T18 卡的「重試」。
    func retryMic() {
        micRules.retry()
        rebuildMic(announce: false)
    }

    private func apply(_ actions: [NoteMicRules.Action]) {
        for a in actions {
            switch a {
            case .rebuildWithSystemDefault(let announce): rebuildMic(announce: announce)
            case .giveUp:
                mic.stop()
                micOn = false
                updateTracks()
                onHint?(.noteMicSilent)
            case .showNoDataHint: onHint?(.noteMicSilent)
            case .noInputDevice:
                mic.stop()
                micOn = false
                updateTracks()
                onHint?(.noteNoMic)
            }
        }
    }

    /// 2.3：用系統預設輸入裝置重建；沒有任何輸入裝置 → 「我」補靜音（時間軸自動補），等新裝置接上。
    private func rebuildMic(announce: Bool) {
        mic.onInterrupted = nil
        mic.stop()
        micOn = false
        guard let device = AudioDevices.defaultInput() ?? AudioDevices.inputs().first else {
            updateTracks()
            apply(micRules.noInputDevice())
            return
        }
        let sent = startMic(device) { [weak self] launch in
            guard let self else { return }
            switch launch {
            case .started:
                if announce { self.onHint?(.noteMicInterrupted(fallback: device.name)) }
            case .failed:
                // 背景啟動失敗或逾時：跟建不起來一樣，當成又中斷了一次
                self.micOn = false
                self.updateTracks()
                self.apply(self.micRules.interrupted(at: self.now))
            case .cancelled:
                break
            }
        }
        if sent {
            updateTracks()
        } else {
            // 建不起來當成又中斷了一次，交給規則決定重試或放棄
            updateTracks()
            apply(micRules.interrupted(at: now))
        }
    }

    private func devicesChanged() {
        guard !sleeping, !micOn, AudioDevices.defaultInput() != nil else { return }
        apply(micRules.inputDeviceAppeared())
    }

    // MARK: - tap 健康檢查（TapHealth）

    private func tapChunk(allZero: Bool) {
        guard tapOn else { return }
        apply(tapHealth.chunk(allZero: allZero, at: now))
    }

    private func apply(_ actions: [TapHealth.Action]) {
        for a in actions {
            switch a {
            case .rebuild(let reason):
                AppLog.write("筆記 tap 重建：\(reason)")
                rebuildTap()
            case .showSilentHint: onHint?(.noteTapSilent)
            }
        }
    }

    /// 完整順序：停 IOProc → 銷毀 IOProc → 銷毀 aggregate → 銷毀 tap → 重建（`SystemAudioTap.stop`／`start`）。
    /// 重建期間「對方」沒資料，時間軸自動補靜音（決策 17）；不跳卡。重建失敗時 5 秒後再試。
    private func rebuildTap() {
        tap.stop()
        tapOn = false
        guard tapWanted, !sleeping else { return }
        if startTap() {
            tapRetryAt = 0
        } else {
            tapRetryAt = now + 5
        }
        tapHealth.rebuilt(at: now)
        updateTracks()
    }

    private func updateTracks() {
        let new: NoteTracksAvailable
        switch (micOn, tapOn || (tapWanted && !tapOn)) {
        case (true, true): new = .both
        case (true, false): new = .meOnly
        case (false, true): new = .themOnly
        case (false, false): new = tracks
        }
        guard new != tracks else { return }
        tracks = new
        onTracks?(new)
    }

    // MARK: - 計時器、睡眠、裝置

    private func startTimerAndObservers() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        deviceWatcher = AudioDeviceWatcher { [weak self] in self?.devicesChanged() }
        let nc = NSWorkspace.shared.notificationCenter
        observers.append(nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.willSleep() }
        })
        observers.append(nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didWake() }
        })
    }

    /// T50：睡眠時兩軌停止寫入（拆掉麥克風與 tap，不補靜音，兩軌都沒資料時間軸不動）。
    private func willSleep() {
        sleeping = true
        mic.onInterrupted = nil
        mic.stop()
        micOn = false
        tap.stop()
        tapOn = false
    }

    /// 醒來重建 tap 與麥克風實例，接著寫。
    private func didWake() {
        sleeping = false
        if tapWanted {
            if startTap() { tapRetryAt = 0 } else { tapRetryAt = now + 5 }
            tapHealth.rebuilt(at: now)
        }
        if !micRules.isGivenUp { rebuildMic(announce: false) }
        updateTracks()
    }

    private func tick() {
        let t = now
        guard !sleeping else { return }
        apply(micRules.advance(to: t))
        apply(tapHealth.advance(to: t))
        if tapWanted, !tapOn, tapRetryAt > 0, t >= tapRetryAt { rebuildTap() }
        if t - lastPlayingCheck >= 2 {
            lastPlayingCheck = t
            let playing = tap.othersPlaying()
            apply(tapHealth.setOthersPlaying(playing, at: t))
        }
        let status = ingest.status()
        onTimeline?(status.timelineSec)
        if t - lastIdleCheck >= 5 {
            lastIdleCheck = t
            if idleWatch.check(timelineMs: Int(status.timelineSec * 1000), lastVoicedMe: status.lastVoicedMeMs,
                               lastVoicedThem: status.lastVoicedThemMs) { onHint?(.noteIdle) }
        }
        if t - lastDiskCheck >= NoteDiskRule.checkInterval {
            lastDiskCheck = t
            var free: Int64?
            do {
                free = try folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                    .volumeAvailableCapacityForImportantUsage
                diskReadLogged = false
            } catch {
                // NoteDiskRule：讀不到不結束，log 一行（連續讀不到只記第一次）
                if !diskReadLogged { AppLog.write("筆記錄音：讀不到磁碟可用空間，這次不檢查：\(error)") }
                diskReadLogged = true
            }
            if NoteDiskRule.shouldStop(availableBytes: free) { onRequestStop?() }
        }
    }

    /// 音量最多 30Hz 往上送。
    private func level(_ track: Note.Track, _ rms: Float) {
        let t = now
        if track == .me {
            guard t - lastMeLevel >= 1.0 / 30 else { return }
            lastMeLevel = t
        } else {
            guard t - lastThemLevel >= 1.0 / 30 else { return }
            lastThemLevel = t
        }
        onLevel?(track, min(1, rms * 4))
    }
}
