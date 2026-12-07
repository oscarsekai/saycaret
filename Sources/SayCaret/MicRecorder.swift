import AVFoundation
import CoreAudio
import SayCaretCore

/// 一個麥克風錄音實例（決策 14、15）。可以同時有多個實例，各自一個 `AVAudioEngine`、各自的回呼，互不影響
/// （聽寫一個；筆記會另開一個）。每次 `start` 都建新的 engine，固定用開始時指定的那支裝置。
///
/// 啟動在背景佇列做，`start` 馬上回來（.workstreams/mic-hang）：音訊系統出狀況時 `inputNode` 會在 HAL 裡打轉不回來，
/// 在主執行緒上等就整個 app 卡死。結果經 `onLaunch` 回報恰好一次；超過 `MicLaunchGate.timeout` 當成無法啟動。
///
/// 錯誤：啟動任何一步失敗都變成 `Launch.failed`，不碰 input node 的後續步驟（格式不符時 `installTap` 會丟 Objective-C
/// exception，Swift 接不到）；上一次啟動卡住還沒回來時 `start` 直接丟 `MicLaunchFailure.previousStuck`。錄音中出狀況
/// 從 `onInterrupted` 回報，每次 `start` 最多一次。
/// 副作用：開關麥克風；0.25 秒一塊的 16kHz PCM 在背景佇列呼叫 `onChunk`；`onLevel`、`onInterrupted`、`onLaunch` 在主執行緒。
/// `start`／`stop` 從主執行緒呼叫。
final class MicRecorder: @unchecked Sendable {
    enum Interruption: Equatable {
        /// 引擎設定變更（取樣率、聲道數改變時引擎會自己停）。
        case configurationChanged
        /// 正在用的裝置不在了。
        case deviceLost
        /// 收到第一個 buffer 之後超過 1 秒沒有下一個。
        case stalled
        /// 開始後一直沒有任何 buffer（`startupTimeout`）：當成麥克風無法啟動。
        case neverStarted
    }

    /// 一次 `start` 的結果。
    enum Launch: Equatable {
        case started
        case failed(MicLaunchFailure)
        /// 結果出來前呼叫端就 `stop` 了。
        case cancelled
    }

    static let stallTimeout: TimeInterval = 1

    /// 收到的音訊要送去哪；nil 時麥克風照開但音訊丟掉（點一下等第二下的期間，saycaret-mvp 2.1）。
    var onChunk: ((Data) -> Void)? {
        get { q.sync { chunkHandler } }
        set { q.sync { chunkHandler = newValue } }
    }
    /// 每塊硬體音訊的 RMS（約 30Hz）；HUD 波紋用。
    var onLevel: (@MainActor (Float) -> Void)?
    var onInterrupted: (@MainActor (Interruption) -> Void)?

    private(set) var isRunning = false
    /// 這次錄音實際用的裝置。
    private(set) var device: AudioInputDevice?

    private let startupTimeout: TimeInterval
    private let q: DispatchQueue
    /// `AVAudioEngine` 與裝置監聽的 HAL 呼叫都在這裡做。序列佇列：卡住時後面的工作排著等，不會越開越多執行緒。
    private let engineQ: DispatchQueue
    // 以下只在主執行緒
    private var gate = MicLaunchGate()
    private var launchID = 0
    private var launchHandler: (@MainActor (Launch) -> Void)?
    /// 逾時之後還沒回來的那次（回來時記一行 log）。
    private var lateLaunchID: Int?
    // 以下只在 engineQ
    private var engine: AVAudioEngine?
    private var tapFormat: AVAudioFormat?
    private var configObserver: NSObjectProtocol?
    private var watchedDevice: AudioDeviceID?
    private var aliveListener: AudioObjectPropertyListenerBlock?
    private var devicesListener: AudioObjectPropertyListenerBlock?
    // 以下在 q 上讀寫
    private var pipeline: AudioPipeline?
    private var chunkHandler: ((Data) -> Void)?
    private var watchdog: DispatchSourceTimer?
    private var run = 0  // 每次 start 加一；舊的回呼看到不同就略過
    private var startedAt: TimeInterval = 0
    private var firstBufferAt: TimeInterval?
    private var lastBufferAt: TimeInterval = 0
    private var interrupted = false
    private var warmupRebuilt = false

    /// - Parameter startupTimeout: 開始後多久都沒有 buffer 就算無法啟動（聽寫 3 秒，決策 15）。
    init(label: String, startupTimeout: TimeInterval = 3) {
        q = DispatchQueue(label: "saycaret.mic.\(label)")
        engineQ = DispatchQueue(label: "saycaret.mic.\(label).engine")
        self.startupTimeout = startupTimeout
        q.setSpecific(key: Self.queueKey, value: ObjectIdentifier(q))
    }

    /// 送出啟動、馬上回來；結果在 `onLaunch` 回報恰好一次（已經在錄時立刻回報 `.started`）。
    /// 上一次啟動卡住超過時限還沒回來時丟 `MicLaunchFailure.previousStuck`，這時不回報 `onLaunch`。
    func start(device: AudioInputDevice, onLaunch: @escaping @MainActor (Launch) -> Void) throws {
        guard !isRunning else { return MainActor.assumeIsolated { onLaunch(.started) } }
        let now = ProcessInfo.processInfo.systemUptime
        guard case .launch(let id) = gate.request(at: now) else {
            AppLog.write("mic 上一次啟動還卡在系統音訊沒回來，這次不啟動")
            throw MicLaunchFailure.previousStuck
        }
        let r = q.sync {
            run += 1
            startedAt = now
            firstBufferAt = nil
            interrupted = false
            warmupRebuilt = false
            return run
        }
        self.device = device
        isRunning = true
        launchID = id
        launchHandler = onLaunch
        startWatchdog(run: r)
        engineQ.async { [self] in
            let failure = launch(device, run: r)
            DispatchQueue.main.async { MainActor.assumeIsolated { self.launchReturned(id: id, failure: failure) } }
        }
        // 多等 50ms，避免計時器比 systemUptime 早一點點觸發、還沒到時限
        DispatchQueue.main.asyncAfter(deadline: .now() + MicLaunchGate.timeout + 0.05) { [weak self] in
            MainActor.assumeIsolated { self?.launchDeadlinePassed() }
        }
    }

    /// 停止前把還不滿一塊的剩餘音訊交給目前的 `onChunk`。引擎在背景佇列停（卡住時排在後面，不擋主執行緒）。
    func stop() {
        guard isRunning else { return }
        isRunning = false
        gate.cancel()
        if let handler = launchHandler {
            launchHandler = nil
            MainActor.assumeIsolated { handler(.cancelled) }
        }
        q.sync {
            run += 1
            watchdog?.cancel()
            watchdog = nil
            if let rest = pipeline?.flush() { chunkHandler?(rest) }
            pipeline = nil
        }
        engineQ.async { [self] in
            stopEngine()
            unwatchDevice()
        }
        device = nil
    }

    // MARK: - 啟動（主執行緒這一側）

    private func launchReturned(id: Int, failure: MicLaunchFailure?) {
        if let report = gate.returned(id: id, failure: failure) { return finishLaunch(report) }
        if lateLaunchID == id {
            lateLaunchID = nil
            AppLog.write("mic 逾時的那次啟動回來了：\(failure.map { "\($0)" } ?? "成功，已停掉")")
        }
    }

    private func launchDeadlinePassed() {
        guard let report = gate.advance(to: ProcessInfo.processInfo.systemUptime) else { return }
        lateLaunchID = launchID
        AppLog.write("mic 啟動超過 \(Int(MicLaunchGate.timeout)) 秒沒回來；那次回來之前不再啟動")
        finishLaunch(report)
    }

    private func finishLaunch(_ report: MicLaunchGate.Report) {
        let handler = launchHandler
        launchHandler = nil
        switch report {
        case .started:
            MainActor.assumeIsolated { handler?(.started) }
        case .failed(let failure):
            AppLog.write("mic 無法啟動：\(failure)")
            stop()  // 清乾淨：看門狗、引擎、監聽（卡住時排在那次後面）
            MainActor.assumeIsolated { handler?(.failed(failure)) }
        }
    }

    // MARK: - 引擎（engineQ）

    /// setDevice 失敗時清乾淨、換新引擎再試一次（`MicLaunchGate.retries`）；失敗都記下當時的輸入裝置清單。
    /// 呼叫端在這之前就停掉了就不啟動，回傳 nil（結果不會再回報）。
    private func launch(_ device: AudioInputDevice, run r: Int) -> MicLaunchFailure? {
        var attempt = 1
        while q.sync(execute: { run == r }) {
            do {
                try startEngine(device: device, run: r)
                if attempt > 1 { AppLog.write("mic 換新引擎重試成功") }
                watchDevice(device, run: r)
                return nil
            } catch {
                let failure = error as? MicLaunchFailure ?? .engineStart((error as NSError).code)
                AppLog.write("mic 啟動失敗（第 \(attempt) 次）：\(failure)；輸入裝置：\(AudioDevices.summary())")
                guard MicLaunchGate.retries(after: failure, attempt: attempt) else { return failure }
                attempt += 1
            }
        }
        return nil
    }

    /// 順序固定（決策 14）：確認裝置在 → 設定裝置 → 讀格式並檢查 → installTap → start。
    private func startEngine(device: AudioInputDevice, run r: Int) throws {
        guard AudioDevices.isAlive(device.id) else { throw MicLaunchFailure.deviceGone }
        let engine = AVAudioEngine()
        // 設定裝置本身就會觸發一次設定變更，觀察者要先掛上（見 configurationChanged）
        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in self?.configurationChanged(run: r, device: device) }
        var started = false
        var tapInstalled = false
        var parked = false
        // 失敗時拆乾淨再丟出去；引擎在這個佇列上釋放（setDevice 失敗的除外，見下面 parkFailedEngine）
        defer {
            if !started {
                NotificationCenter.default.removeObserver(observer)
                if tapInstalled { engine.inputNode.removeTap(onBus: 0) }
                if !parked { engine.stop() }
            }
        }
        let input = engine.inputNode
        guard let unit = input.audioUnit else { throw MicLaunchFailure.setDevice(-1) }
        var id = device.id
        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                          &id, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard status == noErr else {
            parked = true
            Self.parkFailedEngine(engine)
            throw MicLaunchFailure.setDevice(status)
        }
        let hw = input.inputFormat(forBus: 0)
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0, hw.sampleRate > 0, hw.channelCount > 0 else {
            throw MicLaunchFailure.noInputFormat
        }
        guard format.sampleRate == hw.sampleRate else { throw MicLaunchFailure.formatMismatch }
        guard let p = AudioPipeline(inputFormat: format) else { throw MicLaunchFailure.noConverter }
        q.sync { if run == r { pipeline = p } }
        let levelHandler = onLevel
        // 1600 frames ≈ 48kHz 下 33ms，波紋才跟得上講話
        input.installTap(onBus: 0, bufferSize: 1600, format: format) { [weak self] buffer, _ in
            guard let self else { return }
            if let levelHandler, let rms = Self.rms(buffer) {
                DispatchQueue.main.async { MainActor.assumeIsolated { levelHandler(rms) } }
            }
            self.q.async {
                guard self.run == r else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if self.firstBufferAt == nil {
                    self.firstBufferAt = now
                    AppLog.write("mic 第一個 buffer：\(Int((now - self.startedAt) * 1000))ms，裝置 \(device.name)"
                        + "（藍牙：\(device.isBluetooth)，\(Int(format.sampleRate))Hz）")
                }
                self.lastBufferAt = now
                guard let chunks = self.pipeline?.push(buffer) else { return }
                for c in chunks { self.chunkHandler?(c) }
            }
        }
        tapInstalled = true
        engine.prepare()
        do {
            try engine.start()
        } catch {
            throw MicLaunchFailure.engineStart((error as NSError).code)
        }
        started = true
        self.engine = engine
        tapFormat = format
        configObserver = observer
    }

    /// setDevice 失敗（'nope'）的引擎留著、整個程序都不釋放。
    /// 實測（.workstreams/mic-hang）：釋放它之後緊接著建的新引擎，`inputNode` 會在 HAL 裡永久打轉（3/3），
    /// 留著不放下一個新引擎都正常（3/3）。這種失敗很少見，一次留一個沒啟動過的引擎，不佔麥克風。
    private static func parkFailedEngine(_ engine: AVAudioEngine) {
        parkingLock.lock()
        parkedEngines.append(engine)
        let n = parkedEngines.count
        parkingLock.unlock()
        AppLog.write("mic setDevice 失敗的引擎留著不釋放（目前 \(n) 個）")
    }

    private static let parkingLock = NSLock()
    nonisolated(unsafe) private static var parkedEngines: [AVAudioEngine] = []

    private func stopEngine() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }

    /// 暖機期（還沒收到第一個 buffer）的設定變更不算中斷（決策 15）。
    /// 實測：設定輸入裝置一定會觸發一次設定變更，通知在 start 之後才到時引擎被停掉、收不到 buffer（約 1/4 的機率）；
    /// 重建引擎再設一次裝置會再撞上同一件事，所以格式沒變就在同一個引擎上再 start。格式變了（AirPods 切成通話模式）
    /// 才用同一支裝置重建一次。都失敗就交給 3 秒的「無法啟動」。見 DECISIONS。
    private func configurationChanged(run r: Int, device: AudioInputDevice) {
        let warm = q.sync { () -> Bool? in
            guard run == r else { return nil }
            return firstBufferAt == nil
        }
        guard let warm else { return }
        guard warm else {
            AppLog.write("mic 設定變更（錄音中）")
            return interrupt(.configurationChanged, run: r)
        }
        // 通知可能在 startEngine 裡設定裝置時就發出；排在 engineQ 上，會等這次啟動做完才跑
        engineQ.async { [self] in
            guard let engine, q.sync(execute: { run == r && firstBufferAt == nil }) else { return }
            if engine.isRunning { return }
            let input = engine.inputNode
            let hw = input.inputFormat(forBus: 0)
            if hw.sampleRate == tapFormat?.sampleRate && hw.channelCount == tapFormat?.channelCount {
                do {
                    try engine.start()
                    AppLog.write("mic 暖機期設定變更：同一個引擎重新 start")
                    return
                } catch {
                    AppLog.write("mic 暖機期重新 start 失敗：\(error)")
                }
            }
            guard !q.sync(execute: { warmupRebuilt }) else { return }
            q.sync { warmupRebuilt = true }
            AppLog.write("mic 暖機期設定變更：格式變成 \(Int(hw.sampleRate))Hz \(hw.channelCount)ch，重建引擎")
            stopEngine()
            do {
                try startEngine(device: device, run: r)
            } catch {
                interrupt(.neverStarted, run: r)
            }
        }
    }

    // MARK: - 中斷偵測（決策 15）；watchDevice／unwatchDevice 在 engineQ

    private func watchDevice(_ device: AudioInputDevice, run r: Int) {
        let check: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            let present = AudioDevices.isAlive(device.id) && AudioDevices.inputs().contains { $0.uid == device.uid }
            if !present { self.interrupt(.deviceLost, run: r) }
        }
        var alive = AudioDevices.address(kAudioDevicePropertyDeviceIsAlive)
        var devices = AudioDevices.address(kAudioHardwarePropertyDevices)
        let a = AudioObjectAddPropertyListenerBlock(device.id, &alive, q, check)
        let d = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devices, q, check)
        // 註冊失敗時裝置消失仍會被 1 秒看門狗抓到（只是晚 1 秒），記下來就好
        if a != noErr || d != noErr { AppLog.write("mic 裝置監聽註冊失敗（\(a)、\(d)）") }
        watchedDevice = device.id
        aliveListener = check
        devicesListener = check
    }

    private func unwatchDevice() {
        if let aliveListener, let id = watchedDevice {
            var alive = AudioDevices.address(kAudioDevicePropertyDeviceIsAlive)
            AudioObjectRemovePropertyListenerBlock(id, &alive, q, aliveListener)
        }
        if let devicesListener {
            var devices = AudioDevices.address(kAudioHardwarePropertyDevices)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devices, q, devicesListener)
        }
        watchedDevice = nil
        aliveListener = nil
        devicesListener = nil
    }

    private func startWatchdog(run r: Int) {
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 0.2, repeating: 0.2)
        t.setEventHandler { [weak self] in
            guard let self, self.run == r else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if self.firstBufferAt == nil {
                if now - self.startedAt > self.startupTimeout { self.interrupt(.neverStarted, run: r) }
            } else if now - self.lastBufferAt > Self.stallTimeout {
                self.interrupt(.stalled, run: r)
            }
        }
        t.resume()
        q.async { self.watchdog = t }
    }

    /// 任何執行緒都可以呼叫；同一次 `start` 只回報第一次。
    private func interrupt(_ reason: Interruption, run r: Int) {
        let fire: () -> Bool = { [self] in
            guard run == r, !interrupted else { return false }
            interrupted = true
            return true
        }
        let first = DispatchQueue.getSpecific(key: Self.queueKey) == ObjectIdentifier(q) ? fire() : q.sync(execute: fire)
        guard first else { return }
        AppLog.write("mic 中斷：\(reason)")
        let handler = onInterrupted
        DispatchQueue.main.async { MainActor.assumeIsolated { handler?(reason) } }
    }

    private static let queueKey = DispatchSpecificKey<ObjectIdentifier>()

    private static func rms(_ buffer: AVAudioPCMBuffer) -> Float? {
        guard let ch = buffer.floatChannelData, buffer.frameLength > 0 else { return nil }
        let n = Int(buffer.frameLength)
        var sum: Float = 0
        for i in 0..<n { sum += ch[0][i] * ch[0][i] }
        return (sum / Float(n)).squareRoot()
    }
}
