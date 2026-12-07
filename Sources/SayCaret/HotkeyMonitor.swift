import AppKit
import CoreGraphics
import SayCaretCore

/// app 自己送出的事件（貼上用的 ⌘V）帶這個標記，熱鍵監聽看到就略過（決策 7）。
let syntheticEventMarker: Int64 = 0x5341_5943  // "SAYC"

/// CGEventTap 外殼（決策 9、2.10）：把 flagsChanged／keyDown／keyUp 轉成 `KeyEvent` 餵給 `HotkeyEngine`，
/// 依結果決定要不要把事件傳給前景 app。tap 跑在自己的執行緒，callback 裡只做比對；動作丟回主執行緒。
///
/// 另外開一個 listen-only 的滑鼠 tap（掛在同一條執行緒）：滑鼠按下算「其他鍵」，不延遲也不擋住滑鼠（決策 8）。
///
/// 錯誤：`start()` 建立 tap 失敗回傳 false（通常是缺輔助使用或輸入監控權限）。
/// 副作用：攔截系統鍵盤事件、監聽滑鼠按下；動作在主執行緒呼叫 `onActions`。`stop()` 作廢 tap（權限被撤銷時，決策 16）。
final class HotkeyMonitor: @unchecked Sendable {
    /// 錄新快捷鍵時設定；這段期間所有實體按鍵都交給它、不傳給任何 app，原本的快捷鍵暫停（T38）。
    private var recorder: ShortcutRecorder?
    private var onRecorded: ((ShortcutRecorder.Outcome) -> Void)?

    private let lock = NSLock()
    private var engine: HotkeyEngine
    private var tap: CFMachPort?
    private var mouseTap: CFMachPort?
    private var runLoop: CFRunLoop?
    private var deadlineTimer: DispatchSourceTimer?
    private let timerQueue = DispatchQueue(label: "saycaret.hotkey.timer")
    private let onActions: ([HotkeyAction]) -> Void

    init(settings: ShortcutSettings, onActions: @escaping ([HotkeyAction]) -> Void) {
        engine = HotkeyEngine(settings: settings)
        self.onActions = onActions
    }

    var settings: ShortcutSettings {
        get { lock.withLock { engine.settings } }
        set { lock.withLock { engine.settings = newValue } }
    }

    func beginRecording(_ done: @escaping (ShortcutRecorder.Outcome) -> Void) {
        lock.withLock {
            recorder = ShortcutRecorder()
            onRecorded = done
        }
    }

    func cancelRecording() {
        lock.withLock {
            recorder = nil
            onRecorded = nil
            engine.resetKeys()
        }
    }

    /// 狀態機外面決定結束或沒開始錄音：讓引擎回到待命、取消 1200 秒計時，這次按壓剩下的事件忽略（決策 6）。
    func endExternally() {
        lock.withLock { engine.endExternally() }
        scheduleDeadline(nil)
    }

    /// 清掉按著的鍵（權限撤銷時漏收的放開事件不會留下來，決策 16）。
    func resetKeys() {
        lock.withLock { engine.resetKeys() }
    }

    /// 膠囊的感應範圍（CG 全域座標，左上原點）；滑鼠 tap 看到點在這裡面就不當成其他鍵。
    var capsuleArea: CGRect? {
        get { lock.withLock { _capsuleArea } }
        set { lock.withLock { _capsuleArea = newValue } }
    }
    private var _capsuleArea: CGRect?

    /// 點膠囊的「聽寫」＝按一次鎖定錄音快捷鍵（ui-design PRD 膠囊）。錄新快捷鍵中或不是待命時沒有作用。
    /// 1200 秒上限照樣計時；回傳的動作由呼叫端在主執行緒處理。
    func startLocked() -> [HotkeyAction] {
        let now = ProcessInfo.processInfo.systemUptime
        let (actions, deadline): ([HotkeyAction], TimeInterval?) = lock.withLock {
            guard recorder == nil else { return ([], nil) }
            return (engine.startLocked(at: now), engine.nextDeadline)
        }
        scheduleDeadline(deadline)
        return actions
    }

    /// 這次按壓到目前為止只按著按住講話那組（決策 19）。
    var isPureHoldPress: Bool { lock.withLock { engine.isPureHoldPress } }

    /// 這次錄音最初按下的時間（systemUptime）。
    var recordingSince: TimeInterval? { lock.withLock { engine.recordingSince } }

    var isRunning: Bool { lock.withLock { tap != nil } }

    func start() -> Bool {
        if isRunning { return true }
        let mask: CGEventMask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
        let mouseMask = Self.mouseDownTypes.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                           eventsOfInterest: mask, callback: hotkeyTapCallback, userInfo: refcon)
        else { return false }
        // 滑鼠 tap 建不起來只少了「點擊算其他鍵」，快捷鍵照常可用
        let mousePort = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
                                          eventsOfInterest: mouseMask, callback: hotkeyTapCallback, userInfo: refcon)
        if mousePort == nil { AppLog.write("滑鼠監聽建立失敗：按住講話時點擊不會算成其他鍵") }
        lock.withLock { tap = port; mouseTap = mousePort }
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            for p in [port, mousePort].compactMap({ $0 }) {
                CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, p, 0), .commonModes)
                CGEvent.tapEnable(tap: p, enable: true)
            }
            lock.withLock { runLoop = CFRunLoopGetCurrent() }
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "saycaret.hotkey"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        return true
    }

    /// 停掉並作廢 tap、結束 tap 執行緒。權限被撤銷時 tap 還開著可能卡住整台 Mac 的輸入（決策 16）。
    func stop() {
        let (ports, loop) = lock.withLock {
            defer { tap = nil; mouseTap = nil; runLoop = nil }
            return ([tap, mouseTap].compactMap { $0 }, runLoop)
        }
        for p in ports {
            CGEvent.tapEnable(tap: p, enable: false)
            CFMachPortInvalidate(p)  // 作廢時一併從 run loop 移除它的 source
        }
        if let loop { CFRunLoopStop(loop) }
        scheduleDeadline(nil)
    }

    /// 探測現在還能不能建攔截用的 tap：`AXIsProcessTrusted()` 在 app 被從輔助使用清單「移除」時可能仍回傳 true（決策 16）。
    /// mask 只放平常不會發生的事件，建完立刻作廢，不會攔到任何東西。結果見 DECISIONS。
    /// 輔助使用權限現在真的有效：`AXIsProcessTrusted()` 加上探測（權限撤銷判斷與 `Paster` 共用）。
    static func isAccessibilityUsable() -> Bool { AXIsProcessTrusted() && canCreateTap() }

    static func canCreateTap() -> Bool {
        let mask: CGEventMask = 1 << CGEventType.tabletProximity.rawValue
        guard let probe = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .defaultTap,
                                            eventsOfInterest: mask, callback: { _, _, e, _ in Unmanaged.passUnretained(e) },
                                            userInfo: nil)
        else { return false }
        CFMachPortInvalidate(probe)
        return true
    }

    fileprivate func process(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // 系統停用 tap（callback 太慢或使用者輸入）→ 立刻重新啟用
            for p in lock.withLock({ [tap, mouseTap] }).compactMap({ $0 }) { CGEvent.tapEnable(tap: p, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        if Self.mouseDownTypes.contains(type) {
            mouseDown(at: event.location)
            return Unmanaged.passUnretained(event)
        }
        let synthetic = event.getIntegerValueField(.eventSourceUserData) == syntheticEventMarker
        guard let keyEvent = Self.keyEvent(type, event) else { return Unmanaged.passUnretained(event) }
        let now = ProcessInfo.processInfo.systemUptime

        lock.lock()
        if !synthetic, recorder != nil {
            let outcome = recorder!.handle(keyEvent)
            let done = onRecorded
            if outcome != nil { recorder = nil; onRecorded = nil; engine.resetKeys() }
            lock.unlock()
            if let outcome { DispatchQueue.main.async { done?(outcome) } }
            return nil
        }
        // 漏收放開事件（例如 tap 被停用的那一刻）會讓引擎以為鍵還按著；新按下時先對照硬體狀態補上放開
        var actions: [HotkeyAction] = []
        if case .down(let key, false) = keyEvent, !synthetic {
            for stale in engine.pressedKeys where stale != key && !Self.isHeld(stale, flags: event.flags) {
                actions += engine.handle(.up(stale), at: now).actions
            }
        }
        let result = engine.handle(keyEvent, at: now, synthetic: synthetic)
        actions += result.actions
        let deadline = engine.nextDeadline
        lock.unlock()

        scheduleDeadline(deadline)
        if !actions.isEmpty { DispatchQueue.main.async { self.onActions(actions) } }
        return result.pass ? Unmanaged.passUnretained(event) : nil
    }

    private func mouseDown(at location: CGPoint) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        // 點在膠囊感應範圍裡的是點膠囊，不算「按到其他鍵」：按住講話中點膠囊沒有作用（ui-design PRD 膠囊）
        if recorder != nil || _capsuleArea?.contains(location) == true { lock.unlock(); return }
        let actions = engine.handle(.otherInput, at: now).actions
        let deadline = engine.nextDeadline
        lock.unlock()
        scheduleDeadline(deadline)
        if !actions.isEmpty { DispatchQueue.main.async { self.onActions(actions) } }
    }

    private func scheduleDeadline(_ deadline: TimeInterval?) {
        timerQueue.async { [self] in
            deadlineTimer?.cancel()
            deadlineTimer = nil
            guard let deadline else { return }
            let t = DispatchSource.makeTimerSource(queue: timerQueue)
            t.schedule(deadline: .now() + max(0, deadline - ProcessInfo.processInfo.systemUptime))
            t.setEventHandler { [weak self] in self?.fireDeadline() }
            t.resume()
            deadlineTimer = t
        }
    }

    private func fireDeadline() {
        lock.lock()
        let actions = engine.advance(to: ProcessInfo.processInfo.systemUptime)
        let next = engine.nextDeadline
        lock.unlock()
        if next != nil { scheduleDeadline(next) }
        if !actions.isEmpty { DispatchQueue.main.async { self.onActions(actions) } }
    }

    /// 修飾鍵（含 Fn）看這個事件帶的旗標：方向鍵的事件本來就帶 SecondaryFn，所以只會漏判「已放開」，不會誤判；
    /// 一般鍵看硬體狀態。
    private static func isHeld(_ key: Key, flags: CGEventFlags) -> Bool {
        if let bit = deviceBits[key] { return flags.rawValue & bit != 0 }
        if key == .fn { return flags.contains(.maskSecondaryFn) }
        return CGEventSource.keyState(.hidSystemState, key: CGKeyCode(key.code))
    }

    private static let mouseDownTypes: [CGEventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown]

    private static let deviceBits: [Key: UInt64] = [
        .leftControl: 0x0001, .leftShift: 0x0002, .rightShift: 0x0004, .leftCommand: 0x0008,
        .rightCommand: 0x0010, .leftOption: 0x0020, .rightOption: 0x0040, .rightControl: 0x2000,
    ]

    /// 修飾鍵用 flagsChanged 的 keycode 分左右，放開或按下看 device 相依的旗標位元；Fn 只看 keycode 63（2.10）。
    private static func keyEvent(_ type: CGEventType, _ event: CGEvent) -> KeyEvent? {
        let key = Key(UInt16(event.getIntegerValueField(.keyboardEventKeycode)))
        switch type {
        case .keyDown:
            return .down(key, isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
        case .keyUp:
            return .up(key)
        case .flagsChanged:
            guard key == .fn || deviceBits[key] != nil else { return nil }  // Caps Lock 等不支援的修飾鍵照常傳
            return isHeld(key, flags: event.flags) ? .down(key) : .up(key)
        default:
            return nil
        }
    }
}

private func hotkeyTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                               refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    return Unmanaged<HotkeyMonitor>.fromOpaque(refcon).takeUnretainedValue().process(type, event)
}
