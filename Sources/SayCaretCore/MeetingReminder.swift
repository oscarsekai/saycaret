import Foundation

/// 開會提醒狀態機（CONTRACT 2.2、T7–T11）：以 app（bundle id）為單位，別的 app 連續用麥克風滿 10 秒就提醒一次。
///
/// 純邏輯，時間（秒）與輸入都從參數進來，輸出動作；不碰 Core Audio、NSRunningApplication、UserDefaults。
/// 外殼（C1-3 的 2 秒輪詢）的接法：
/// 1. 每 2 秒讀出「正在用麥克風的 app 的 bundle id」（排除 SayCaret 自己的 PID、拿不到 bundle id 的另用 id），呼叫 `update`；
///    `nextDeadline` 比下一次輪詢早時也在那個時間呼叫 `advance(to:)`。
/// 2. 照回傳的 `Action` 顯示或收掉 `Hint.meetingReminder`／`.meetingReminderOff`（app 名稱與圖示由外殼用 bundle id 解析）。
/// 3. 每次對 `HintScheduler` 呼叫 `show`／`advance`／`dismiss` 之後，用 `takeEnded()` 取出開會提醒卡的結束原因，
///    傳給 `bubbleEnded`：停滿時間自己消失才算「沒理」。
/// 4. 用任何方式開始筆記 → `noteStarted`；卡上的按鈕 → `ignoreApp`／`turnOffReminders`／`keepReminding`。
/// 5. 每次收到 `.settingsChanged`（或自己改了 `settings`）就把 `settings` 存進 UserDefaults；啟動時用存的值建立。
///
/// 錯誤：無（讀不到 process 清單時外殼不呼叫 `update`，log 一行即可，CONTRACT 3 表）。副作用：無。
public struct MeetingReminder: Sendable {
    /// 連續在用滿幾秒才提醒。
    public static let triggerAfter: TimeInterval = 10
    /// 放開麥克風滿幾秒算這一場結束。
    public static let sessionGap: TimeInterval = 60
    /// 連續幾次沒理後改問「要關掉開會提醒嗎？」。
    public static let missedLimit = 3
    /// Wispr Flow（決策 11、T9）。
    public static let wisprFlowBundleID = "com.electron.wispr-flow"
    public static let sayCaretBundleID = "com.oscarsekai.SayCaret"
    /// 一律不提醒的 app（T9）：不放在使用者能移除的清單裡，移除了也不會開始提醒。
    public static let alwaysExcluded: Set<String> = [wisprFlowBundleID, sayCaretBundleID]

    public struct IgnoredApp: Codable, Hashable, Sendable {
        public let bundleID: String
        /// 設定對話框清單顯示的名稱。
        public let name: String
        public init(bundleID: String, name: String) { self.bundleID = bundleID; self.name = name }
    }

    /// 要存進 UserDefaults 的部分（T9、T10）。
    public struct Settings: Codable, Equatable, Sendable {
        /// 「偵測到開會時提醒」開關，預設開。
        public var enabled: Bool
        /// 「不提醒的 app」清單（使用者自己加的；`alwaysExcluded` 不在裡面）。
        public var ignoredApps: [IgnoredApp]
        /// 連續沒理的次數；重開 app 後仍保留。
        public var missedCount: Int

        public init(enabled: Bool = true, ignoredApps: [IgnoredApp] = [], missedCount: Int = 0) {
            self.enabled = enabled
            self.ignoredApps = ignoredApps
            self.missedCount = missedCount
        }

        private enum CodingKeys: String, CodingKey { case enabled, ignoredApps, missedCount }

        /// 舊版預設把 Wispr Flow 放在清單裡；讀回來時拿掉（現在一律不提醒，清單不必再顯示它）。
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = try c.decode(Bool.self, forKey: .enabled)
            ignoredApps = try c.decode([IgnoredApp].self, forKey: .ignoredApps)
                .filter { !MeetingReminder.alwaysExcluded.contains($0.bundleID) }
            missedCount = try c.decode(Int.self, forKey: .missedCount)
        }
    }

    /// 目前顯示中（或被別的卡暫時蓋住）的泡泡。
    public enum Bubble: Equatable, Sendable {
        case reminder(bundleID: String)
        case offPrompt
    }

    public enum Action: Equatable, Sendable {
        /// 顯示 `Hint.meetingReminder`。
        case showReminder(bundleID: String)
        /// 顯示 `Hint.meetingReminderOff`（不自動消失）。
        case showOffPrompt
        /// 收掉開會提醒卡（`HintScheduler.dismissMeetingCards()`）。
        case dismissBubble
        /// `settings` 變了，存起來。
        case settingsChanged
    }

    public private(set) var settings: Settings
    public private(set) var bubble: Bubble?

    private struct AppState {
        /// 目前這段連續使用的開始；沒在用是 nil。
        var inUseSince: TimeInterval?
        var releasedAt: TimeInterval?
        /// 這一場已經提醒過（或視為提醒過）。
        var reminded = false
    }

    private var apps: [String: AppState] = [:]
    private var micUsers: Set<String> = []
    private var recordingNote = false
    private var dictating = false
    private let selfBundleID: String?

    /// - Parameter selfBundleID: SayCaret 自己的 bundle id；也排除（外殼另外照 PID 排除，這裡是第二道）。
    public init(settings: Settings = Settings(), selfBundleID: String? = nil) {
        self.settings = settings
        self.selfBundleID = selfBundleID
    }

    // MARK: 輸入

    /// 每次輪詢呼叫。
    /// - Parameters:
    ///   - micUsers: 現在正在用麥克風的 app。
    ///   - recordingNote: 正在錄筆記（沒在錄筆記才會提醒；錄音期間在用麥克風的 app 這場算已提醒過）。
    ///   - dictating: 正在聽寫（聽寫中不跳；聽寫結束後那個 app 還在用且滿 10 秒就會跳）。
    public mutating func update(micUsers: Set<String>, recordingNote: Bool, dictating: Bool,
                                at t: TimeInterval) -> [Action] {
        self.micUsers = micUsers
        self.recordingNote = recordingNote
        self.dictating = dictating
        return evaluate(at: t)
    }

    /// 沒有新輪詢結果但計時到了（`nextDeadline`）：照最後一次的輸入重算。
    public mutating func advance(to t: TimeInterval) -> [Action] { evaluate(at: t) }

    /// 用任何方式開始筆記（提醒、膠囊、選單、筆記頁、快捷鍵）：沒理計數歸零、收掉泡泡、
    /// 此刻在用麥克風的 app 這場都標成已提醒過（T6、T8、T10）。之後的 `update` 要帶 `recordingNote: true`。
    public mutating func noteStarted(micUsers: Set<String>, at t: TimeInterval) -> [Action] {
        var actions: [Action] = []
        self.micUsers = micUsers
        recordingNote = true
        if settings.missedCount != 0 {
            settings.missedCount = 0
            actions.append(.settingsChanged)
        }
        actions += evaluate(at: t)
        if bubble != nil {
            bubble = nil
            actions.append(.dismissBubble)
        }
        return actions
    }

    /// 泡泡結束了（來自 `HintScheduler.takeEnded()` 裡開會提醒卡的紀錄）。
    /// 一般泡泡只有 `.expired`（停滿時間、期間沒開始筆記）算「沒理」，計數加 1；被取代或按了按鈕都不算。
    /// 「要關掉開會提醒嗎？」被取代時什麼都不做（排程會在取代它的卡消失後顯示回來）。
    public mutating func bubbleEnded(_ reason: HintScheduler.EndReason) -> [Action] {
        switch bubble {
        case .reminder:
            bubble = nil
            guard reason == .expired else { return [] }
            settings.missedCount += 1
            return [.settingsChanged]
        case .offPrompt:
            if reason != .replaced { bubble = nil }
            return []
        case nil:
            return []
        }
    }

    /// 泡泡上「這個 app 不再提醒」：加進清單、收掉泡泡，不開始筆記，不算沒理（T9）。
    public mutating func ignoreApp(bundleID: String, name: String) -> [Action] {
        if !settings.ignoredApps.contains(where: { $0.bundleID == bundleID }) {
            settings.ignoredApps.append(IgnoredApp(bundleID: bundleID, name: name))
        }
        apps[bundleID] = nil
        var actions: [Action] = [.settingsChanged]
        if bubble == .reminder(bundleID: bundleID) {
            bubble = nil
            actions.append(.dismissBubble)
        }
        return actions
    }

    /// 設定對話框清單移除一個不提醒的 app。
    public mutating func removeIgnored(bundleID: String) -> [Action] {
        guard settings.ignoredApps.contains(where: { $0.bundleID == bundleID }) else { return [] }
        settings.ignoredApps.removeAll { $0.bundleID == bundleID }
        return [.settingsChanged]
    }

    /// 「偵測到開會時提醒」開關（設定對話框，或「要關掉開會提醒嗎？」的「關掉」）；關掉時收掉泡泡。
    public mutating func setEnabled(_ enabled: Bool) -> [Action] {
        guard settings.enabled != enabled else { return [] }
        settings.enabled = enabled
        var actions: [Action] = [.settingsChanged]
        if !enabled, bubble != nil {
            bubble = nil
            actions.append(.dismissBubble)
        }
        return actions
    }

    /// 「要關掉開會提醒嗎？」的「關掉」。
    public mutating func turnOffReminders() -> [Action] { setEnabled(false) }

    /// 「繼續提醒」：沒理計數歸零，卡收掉。
    public mutating func keepReminding() -> [Action] {
        if bubble == .offPrompt { bubble = nil }
        guard settings.missedCount != 0 else { return [] }
        settings.missedCount = 0
        return [.settingsChanged]
    }

    // MARK: 計時

    /// 下一個需要重算的時間點；沒有就是 nil（輪詢照常進行）。
    public var nextDeadline: TimeInterval? {
        var times: [TimeInterval] = []
        for (id, st) in apps {
            if let since = st.inUseSince, !st.reminded, isRelevant(id), settings.enabled, !recordingNote, !dictating {
                times.append(since + Self.triggerAfter)
            }
            if let released = st.releasedAt { times.append(released + Self.sessionGap) }
        }
        return times.min()
    }

    // MARK: 內部

    private func isRelevant(_ id: String) -> Bool {
        id != selfBundleID && !Self.alwaysExcluded.contains(id) && !settings.ignoredApps.contains { $0.bundleID == id }
    }

    private mutating func evaluate(at t: TimeInterval) -> [Action] {
        // 0.2 + 10 之類的浮點誤差：容許 1µs，才符合「剛好滿 10 秒」的界線
        let epsilon = 1e-6
        let relevant = micUsers.filter(isRelevant)

        // 每個 app 的使用狀態
        for id in relevant {
            var st = apps[id] ?? AppState()
            if let released = st.releasedAt, t - released >= Self.sessionGap - epsilon { st = AppState() }  // 新的一場
            st.releasedAt = nil
            if st.inUseSince == nil { st.inUseSince = t }
            apps[id] = st
        }
        for (id, var st) in apps where !relevant.contains(id) {
            if !isRelevant(id) { apps[id] = nil; continue }
            if st.releasedAt == nil { st.releasedAt = t }
            st.inUseSince = nil
            if t - st.releasedAt! >= Self.sessionGap - epsilon { apps[id] = nil } else { apps[id] = st }
        }

        var actions: [Action] = []
        // 筆記錄音期間在用麥克風的 app 這場算已提醒過（T8）；錄音中不出現提醒（T11）
        if recordingNote {
            for id in relevant { apps[id]?.reminded = true }
            if bubble != nil {
                bubble = nil
                actions.append(.dismissBubble)
            }
            return actions
        }
        guard settings.enabled, !dictating else { return actions }

        let candidates = relevant.compactMap { id -> (id: String, since: TimeInterval)? in
            guard let st = apps[id], !st.reminded, let since = st.inUseSince, t - since >= Self.triggerAfter - epsilon
            else { return nil }
            return (id, since)
        }
        .sorted { ($0.since, $0.id) < ($1.since, $1.id) }
        guard let first = candidates.first else { return actions }

        // 同時有好幾個 app 滿 10 秒，只提醒最早滿的，其他這場也算已提醒過；泡泡還在時新滿的也一樣不另外跳
        for c in candidates { apps[c.id]?.reminded = true }
        guard bubble == nil else { return actions }
        if settings.missedCount >= Self.missedLimit {
            bubble = .offPrompt
            actions.append(.showOffPrompt)
        } else {
            bubble = .reminder(bundleID: first.id)
            actions.append(.showReminder(bundleID: first.id))
        }
        return actions
    }
}
