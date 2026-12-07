import Foundation

public enum KeyEvent: Equatable, Sendable {
    case down(Key, isRepeat: Bool = false)
    case up(Key)
    /// 滑鼠按下（任何鍵）。只用來判斷「按到其他鍵」，不影響按著的鍵（決策 8）。
    case otherInput
}

public enum HotkeyAction: Equatable, Sendable {
    /// 開始新的一次錄音（`locked` 時直接是鎖定錄音）。
    case start(locked: Bool)
    /// 目前的按住錄音轉成鎖定錄音，已錄的保留。
    case lock
    /// 結束並送出（saycaret-mvp 決策 8 的「錄音結束那一刻」）。
    case finish(reason: FinishReason)
    /// 丟掉目前的錄音。
    case discard(reason: DiscardReason)
    /// 點一下放開了，等 0.4 秒內的第二下；這段期間音訊不送出。
    case awaitSecondTap
    /// 按下的鍵剛好湊齊筆記快捷鍵：沒在錄筆記就開始，在錄就結束（決策 13）。不影響聽寫的狀態與錄音，
    /// 聽寫中（含鎖定錄音）觸發時兩邊都不中斷（T47）。
    case toggleNote
}

public enum FinishReason: Equatable, Sendable {
    /// 按住講話放開，或鎖定中按住講話再放開。
    case released
    /// 鎖定中按了鎖定錄音快捷鍵。
    case lockKey
    /// 到 1200 秒上限。
    case limit
    /// 狀態機外面觸發的結束（沒聲音自動停、麥克風中斷、權限撤銷）；狀態機不會送出，外殼呼叫 `endExternally()` 後自己用。
    case external
}

public enum DiscardReason: Equatable, Sendable {
    /// 只點一下，0.4 秒內沒有第二下。
    case tapTimeout
    /// 按住時（或等第二下時）按到其他鍵或點了滑鼠。
    case otherKey
    /// 等第二下時按下第二下：丟掉第一下，接著 `.start(locked: true)`，麥克風沿用。
    case restart
    /// 錄音中（按住、鎖定、等第二下）按了 Esc：使用者主動取消（驗收修正 2）。
    case escape
}

public struct HotkeyResult: Equatable, Sendable {
    public var actions: [HotkeyAction] = []
    /// false＝這個事件不傳給前景 app。
    public var pass = true
}

/// 熱鍵狀態機與快捷鍵比對（CONTRACT 2.1、2.10）。純邏輯：事件和時間從參數進來，回傳要做的動作與是否攔下事件。
public struct HotkeyEngine: Sendable {
    public static let tapThreshold: TimeInterval = 0.3
    public static let secondTapWindow: TimeInterval = 0.4
    public static let maxRecording: TimeInterval = 1200

    private enum Phase: Equatable {
        case idle
        case holding(since: TimeInterval)
        case awaitingSecondTap(releasedAt: TimeInterval)
        case locked(since: TimeInterval)  // since 是 1200 秒上限的起點
    }

    /// 「一次按壓」：從沒按著任何鍵時按下第一顆，到全部放開。
    private struct Press {
        var holdCompleted = false
        var lockCompleted = false
        var enteredLock = false
        var finished = false
        var holdArmed = false  // 鎖定中按住講話湊齊了，放開時結束
        var combo = false  // 按住講話按著時按了其他鍵
        var otherInput = false  // 這次按壓按過按住講話以外的鍵，或點過滑鼠（決策 19）
    }

    public var settings: ShortcutSettings
    public private(set) var pressedKeys: Set<Key> = []
    private var phase: Phase = .idle
    private var press: Press?
    private var intercepted: Set<Key> = []

    public init(settings: ShortcutSettings) { self.settings = settings }

    public var isRecording: Bool {
        switch phase {
        case .holding, .locked: true
        case .idle, .awaitingSecondTap: false
        }
    }

    /// 這次錄音最初按下的時間（1200 秒上限與膠囊倒數的起點）；沒在錄音時是 nil。
    public var recordingSince: TimeInterval? {
        switch phase {
        case .holding(let t), .locked(let t): t
        case .idle, .awaitingSecondTap: nil
        }
    }

    /// 下一個計時到期的時間點；外殼在這個時間呼叫 `advance(to:)`。
    public var nextDeadline: TimeInterval? {
        switch phase {
        case .idle: nil
        case .holding(let t), .locked(let t): t + Self.maxRecording
        case .awaitingSecondTap(let t): t + Self.secondTapWindow
        }
    }

    /// 清掉按鍵狀態（錄新快捷鍵結束後用；那段期間的事件沒有餵進來）。
    public mutating func resetKeys() {
        pressedKeys = []
        press = nil
        intercepted = []
    }

    /// 這次按壓到目前為止只按著按住講話那組、沒按過其他鍵也沒點滑鼠（決策 19：麥克風提示卡要等確定是聽寫才顯示）。
    public var isPureHoldPress: Bool {
        guard let press else { return false }
        return !press.otherInput && pressedKeys == settings.hold.keys
    }

    /// 狀態機外面決定結束或沒開始（擋下錄音、沒聲音自動停、麥克風中斷、權限撤銷）時呼叫：回到待命、取消計時，
    /// 這次按壓剩下的事件忽略，下一次按快捷鍵照常開始（決策 6）。
    public mutating func endExternally() {
        phase = .idle
        press?.finished = true
    }

    /// 點膠囊的「聽寫」＝按一次鎖定錄音快捷鍵（ui-design PRD 膠囊）：待命時直接進入鎖定錄音，之後用快捷鍵或點膠囊結束都一樣。
    /// 不是待命時沒有作用。
    public mutating func startLocked(at t: TimeInterval) -> [HotkeyAction] {
        guard phase == .idle else { return [] }
        phase = .locked(since: t)
        return [.start(locked: true)]
    }

    public mutating func advance(to t: TimeInterval) -> [HotkeyAction] {
        fireTimers(until: t, inclusive: true)
    }

    public mutating func handle(_ event: KeyEvent, at t: TimeInterval, synthetic: Bool = false) -> HotkeyResult {
        if synthetic { return HotkeyResult() }  // app 自己送的 ⌘V
        switch event {
        case .otherInput:
            var result = HotkeyResult(actions: fireTimers(until: t, inclusive: false))
            otherInput(into: &result)
            return result
        case .down(let key, let isRepeat):
            if isRepeat || pressedKeys.contains(key) {
                return HotkeyResult(pass: !intercepted.contains(key))
            }
            var result = HotkeyResult(actions: fireTimers(until: t, inclusive: false))
            if key == .escape, phase != .idle, !settings.hold.keys.contains(key), !settings.lock.keys.contains(key) {
                cancelByEscape(at: t, into: &result)
            } else {
                keyDown(key, at: t, into: &result)
            }
            return result
        case .up(let key):
            var result = HotkeyResult(actions: fireTimers(until: t, inclusive: false))
            result.pass = intercepted.remove(key) == nil
            guard pressedKeys.remove(key) != nil else { return result }
            keyUp(key, at: t, into: &result)
            if pressedKeys.isEmpty { press = nil }
            return result
        }
    }

    /// 某顆鍵按下的這一刻，讓這組快捷鍵剛好全部按著、且沒有按著其他鍵；含一般鍵時要是一般鍵最後按下。
    private func completes(_ shortcut: Shortcut, with key: Key) -> Bool {
        shortcut.keys.contains(key) && pressedKeys == shortcut.keys && (!shortcut.hasRegularKey || !key.isModifier)
    }

    private func completesNote(with key: Key) -> Bool {
        guard let note = settings.note, !key.isModifier, note.keys.contains(where: { $0.code == key.code }) else { return false }
        return sideless(pressedKeys) == sideless(note.keys)
    }

    private mutating func keyDown(_ key: Key, at t: TimeInterval, into result: inout HotkeyResult) {
        if pressedKeys.isEmpty { press = Press() }
        pressedKeys.insert(key)
        if !settings.hold.keys.contains(key) { press?.otherInput = true }
        let hold = completes(settings.hold, with: key)
        let lock = completes(settings.lock, with: key)
        // 筆記快捷鍵（未設定時沒有）：修飾鍵不分左右，不多不少；湊齊那刻觸發，一般鍵的 keyDown／keyUp 都吞掉（不打出 µ）。
        // 按住講話的鍵還按著時湊不齊，這次聽寫照舊當按到其他鍵丟掉（T47）
        if completesNote(with: key) {
            result.actions.append(.toggleNote)
            intercepted.insert(key)
            result.pass = false
        }
        if (hold || lock) && !key.isModifier {
            intercepted.insert(key)
            result.pass = false
        }
        guard var p = press, !p.finished else { return }
        defer { press = p }
        // 還有機會湊齊鎖定錄音（例如按住 Fn 時按 Space 之前先按到鎖定組合的另一顆）就不算其他鍵
        let stillBuildingLock = pressedKeys.isSubset(of: settings.lock.keys)
        let newLock = lock && !p.lockCompleted
        let newHold = hold && !p.holdCompleted
        if lock { p.lockCompleted = true }
        if hold { p.holdCompleted = true }

        switch phase {
        case .idle, .awaitingSecondTap:
            let waiting = phase != .idle
            if (newLock || newHold) && !p.enteredLock {
                if waiting { result.actions.append(.discard(reason: .restart)) }
                if newHold && !waiting {
                    result.actions.append(.start(locked: false))
                    phase = .holding(since: t)
                } else {
                    result.actions.append(.start(locked: true))
                    phase = .locked(since: t)
                    p.enteredLock = true
                }
            } else if waiting && !settings.hold.keys.contains(key) && !stillBuildingLock {
                result.actions.append(.discard(reason: .otherKey))
                phase = .idle
            }
        case .holding(let since):
            if newLock {
                result.actions.append(.lock)
                phase = .locked(since: since)
                p.enteredLock = true
            } else if !stillBuildingLock {
                result.actions.append(.discard(reason: .otherKey))
                phase = .idle
                p.finished = true
            }
        case .locked:
            if p.enteredLock { return }
            if newLock {
                result.actions.append(.finish(reason: .lockKey))
                phase = .idle
                p.finished = true
            } else if newHold {
                p.holdArmed = true
            } else if p.holdArmed && !stillBuildingLock {
                p.combo = true
            }
        }
    }

    private mutating func keyUp(_ key: Key, at t: TimeInterval, into result: inout HotkeyResult) {
        guard var p = press, !p.finished, settings.hold.keys.contains(key) else { return }
        defer { press = p }
        switch phase {
        case .holding(let since):
            if t - since >= Self.tapThreshold {
                result.actions.append(.finish(reason: .released))
                phase = .idle
                p.finished = true
            } else {
                result.actions.append(.awaitSecondTap)
                phase = .awaitingSecondTap(releasedAt: t)
            }
        case .locked:
            if !p.enteredLock && p.holdArmed && !p.combo {
                result.actions.append(.finish(reason: .released))
                phase = .idle
                p.finished = true
            }
        case .idle, .awaitingSecondTap:
            break
        }
    }

    private mutating func fireTimers(until t: TimeInterval, inclusive: Bool) -> [HotkeyAction] {
        // 0.2 + 0.4 在浮點是 0.6000000000000001；容許 1µs 誤差，才符合「剛好 0.4 秒」的界線
        let epsilon = 1e-6
        guard let deadline = nextDeadline, inclusive ? deadline <= t + epsilon : deadline < t - epsilon else { return [] }
        if case .awaitingSecondTap = phase {
            phase = .idle
            return [.discard(reason: .tapTimeout)]
        }
        phase = .idle
        press?.finished = true
        return [.finish(reason: .limit)]
    }

    /// 驗收修正 2：按住、鎖定、等第二下時按 Esc → 丟掉這次。
    /// 不管帶什麼修飾鍵都算（按住講話時手還按著右 ⌘）。Esc 的按下、重複、放開都吃掉，不傳給前景 app
    /// （例如終端機裡的 Claude Code 會被 Esc 中斷）；這次按壓剩下的事件忽略，放開右 ⌘ 不再觸發開始或結束。
    /// 待命時（含放開後還在轉錄）不經過這裡，Esc 原樣放行。
    private mutating func cancelByEscape(at t: TimeInterval, into result: inout HotkeyResult) {
        if pressedKeys.isEmpty { press = Press() }
        pressedKeys.insert(.escape)
        press?.otherInput = true
        press?.finished = true
        intercepted.insert(.escape)
        result.pass = false
        result.actions.append(.discard(reason: .escape))
        phase = .idle
    }

    /// 滑鼠按下：按住時當成按了其他鍵（丟掉，不出「點一下」的提示），等第二下時也是其他鍵；鎖定中與待命不影響（決策 8）。
    private mutating func otherInput(into result: inout HotkeyResult) {
        press?.otherInput = true
        switch phase {
        case .holding:
            result.actions.append(.discard(reason: .otherKey))
            phase = .idle
            press?.finished = true
        case .awaitingSecondTap:
            result.actions.append(.discard(reason: .otherKey))
            phase = .idle
        case .idle, .locked:
            break
        }
    }
}
