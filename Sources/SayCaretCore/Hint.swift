import Foundation

/// 提示卡：膠囊正上方說明發生什麼事、給處理按鈕的小卡片（CONTRACT 2.3）。文字與停留時間照 2.3 表。
public enum Hint: Equatable, Sendable {
    /// 只點一下快捷鍵（T8）；`key` 是按住講話快捷鍵的顯示名稱。
    case holdToTalk(key: String)
    /// 按住講話中按到其他鍵，而且已經講了話（T9）。
    case cancelledOtherKey(key: String)
    /// 到 20 分鐘上限（T2）。
    case limitReached
    /// 鎖定錄音 2 分鐘沒聲音自動結束（T4、T5）；`voiced` 是這次有沒有錄到聲音。
    case silence(voiced: Bool)
    /// 這次錄音用的是藍牙麥克風（T11）。
    case bluetooth
    /// 錄音中麥克風中斷或切換（T12）。
    case micInterrupted
    /// 沒有任何輸入裝置（T13）。
    case noMic
    /// 選的麥克風不在，這次改用系統預設（T15）；`fallback` 是系統預設裝置的名稱。
    case micUnavailable(fallback: String)
    /// 執行中輔助使用權限被撤銷（T16）。
    case accessibilityRevoked

    // MARK: 筆記（notetaker CONTRACT 2.2、2.3）

    /// 開會提醒（長條卡，T7）：`bundleID` 取 app 圖示（拿不到是 nil，改用麥克風圖示），`appName` 拿不到是 nil（寫「有 app」），
    /// `noteKey` 是筆記鍵名，未設定時是 nil（小字拿掉鍵名）。
    case meetingReminder(bundleID: String?, appName: String?, noteKey: String?)
    /// 連續 3 次沒理開會提醒後改問「要關掉開會提醒嗎？」（T10）：不自動消失，被別的卡取代後會再顯示回來。
    case meetingReminderOff
    /// 開始筆記時沒有麥克風權限，只錄電腦聲音。
    case noteNoMicPermission
    /// 筆記錄音中麥克風中斷，已改用系統預設；`fallback` 是新裝置的名稱（T17）。
    case noteMicInterrupted(fallback: String)
    /// 開始筆記時沒有任何輸入裝置（T17）。
    case noteNoMic
    /// 筆記開始 5 秒麥克風一筆資料都沒有，或中斷後自動重建連續失敗（T18）；按「重試」才再建。
    case noteMicSilent
    /// 電腦聲音（tap）建立失敗，只錄「我」（T12）。
    case noteTapFailed
    /// 電腦聲音那一軌一直是 0、重新接上也沒用（T52）。
    case noteTapSilent
    /// 不開始筆記：兩軌都建不起來（2.3），或筆記的資料夾、音檔建不起來。
    case noteStartFailed(NoteStartFailure)
    /// 15 分鐘沒聲音（T27）。
    case noteIdle
    /// 磁碟剩不到 1GB，筆記已結束並保存（T28）。
    case noteDiskLow

    public enum Button: Equatable, Sendable {
        case dontRemind, switchMic, openSoundSettings, chooseMic, openAccessibilitySettings
        // 筆記
        /// 開會提醒的「開始」：開始筆記，泡泡收掉。
        case startNote
        /// 開會提醒小字連結「這個 app 不再提醒」：加進不提醒清單、收掉泡泡，不開始筆記。
        case dontRemindApp
        /// 「要關掉開會提醒嗎？」的「關掉」：關掉設定的「偵測到開會時提醒」。
        case turnOffMeetingReminder
        /// 「繼續提醒」：沒理計數歸零。
        case keepMeetingReminder
        case openMicPermissionSettings
        /// 打開系統設定的「螢幕與系統錄音」（錄製系統音訊權限）。
        case openSystemAudioSettings
        /// T18 的「重試」：重新建立筆記的麥克風。
        case retryNoteMic
        case endNote, keepRecordingNote

        public var title: String {
            switch self {
            case .dontRemind: "不再提醒"
            case .switchMic: "換麥克風"
            case .openSoundSettings: "打開聲音設定"
            case .chooseMic: "選擇麥克風"
            case .openAccessibilitySettings, .openMicPermissionSettings, .openSystemAudioSettings: "打開設定"
            case .startNote: "開始"
            case .dontRemindApp: "這個 app 不再提醒"
            case .turnOffMeetingReminder: "關掉"
            case .keepMeetingReminder: "繼續提醒"
            case .retryNoteMic: "重試"
            case .endNote: "結束筆記"
            case .keepRecordingNote: "繼續錄"
            }
        }
    }

    public enum Layout: Equatable, Sendable {
        /// 一般提示卡：圖示、標題、說明、按鈕。
        case card
        /// 開會提醒的長條卡（設計稿「膠囊與提示卡」的 pillcard）：app 圖示、標題與小字、「開始」鍵，另有小字連結。
        case bar
    }

    public var layout: Layout {
        if case .meetingReminder = self { return .bar }
        return .card
    }

    public var title: String {
        switch self {
        case .holdToTalk(let key): "要按住\(Self.spaced(key, after: true))"
        case .cancelledOtherKey: "聽寫已取消"
        case .limitReached: "已達 20 分鐘上限"
        case .silence: "2 分鐘沒有聲音"
        case .bluetooth: "藍牙耳機不太適合聽寫"
        case .micInterrupted: "麥克風中斷或切換"
        case .noMic: "找不到麥克風"
        case .micUnavailable: "選的麥克風不在"
        case .accessibilityRevoked: "需要輔助使用權限"
        case .meetingReminder(_, let appName, _): "\(appName ?? "有 app") 正在用麥克風"
        case .meetingReminderOff: "要關掉開會提醒嗎？"
        case .noteNoMicPermission: "沒有麥克風權限"
        case .noteMicInterrupted: "麥克風中斷"
        case .noteNoMic: "找不到麥克風"
        case .noteMicSilent: "筆記收不到麥克風聲音"
        case .noteTapFailed: "錄不到電腦聲音"
        case .noteTapSilent: "聽不到電腦聲音"
        case .noteStartFailed: "無法開始筆記"
        case .noteIdle: "還在錄筆記嗎？"
        case .noteDiskLow: "磁碟空間不足"
        }
    }

    public var body: String {
        switch self {
        case .holdToTalk: "按住講話，放開就會出字"
        case .cancelledOtherKey(let key): "按到了其他鍵。只按住\(Self.spaced(key, after: false))來聽寫"
        case .limitReached: "這次聽寫最長 20 分鐘，已自動結束"
        case .silence(let voiced): voiced ? "已自動結束" : "沒有錄到聲音，已自動結束"
        case .bluetooth: "可能變慢、變不準"
        case .micInterrupted: "已結束這次聽寫"
        case .noMic: "請接上麥克風，或在聲音設定選一個輸入裝置"
        case .micUnavailable(let fallback): "這次改用 \(fallback)"
        case .accessibilityRevoked: "SayCaret 要有這個權限才能偵測快捷鍵、貼上文字"
        case .meetingReminder(_, _, let noteKey): NoteKeyLabel.meetingSubtitle(key: noteKey)
        case .meetingReminderOff: "你最近 3 次都沒有開始筆記"
        case .noteNoMicPermission: "這份筆記只錄電腦聲音"
        case .noteMicInterrupted(let fallback): "改用 \(fallback)"
        case .noteNoMic: "只錄電腦聲音"
        case .noteMicSilent: ""  // 規格「—」：沒有說明列
        case .noteTapFailed: "這份筆記只錄你的麥克風"
        case .noteTapSilent: "可能沒有「錄製系統音訊」權限"
        case .noteStartFailed(.noAudio): "找不到麥克風，也錄不到電腦聲音"
        case .noteStartFailed(.files): "筆記檔案建立失敗，請確認磁碟可以寫入"
        case .noteIdle: "已經 15 分鐘沒有聲音"
        case .noteDiskLow: "筆記已結束並保存"
        }
    }

    /// 第一個是主要按鈕。開會提醒長條卡的第二個（「這個 app 不再提醒」）畫成小字連結。
    public var buttons: [Button] {
        switch self {
        case .holdToTalk: [.dontRemind]
        case .bluetooth: [.switchMic, .dontRemind]
        case .noMic: [.openSoundSettings]
        case .micUnavailable: [.chooseMic]
        case .accessibilityRevoked: [.openAccessibilitySettings]
        case .cancelledOtherKey, .limitReached, .silence, .micInterrupted: []
        case .meetingReminder: [.startNote, .dontRemindApp]
        case .meetingReminderOff: [.turnOffMeetingReminder, .keepMeetingReminder]
        case .noteNoMicPermission: [.openMicPermissionSettings]
        case .noteMicSilent: [.retryNoteMic]
        case .noteTapFailed, .noteTapSilent: [.openSystemAudioSettings]
        case .noteIdle: [.endNote, .keepRecordingNote]
        case .noteMicInterrupted, .noteNoMic, .noteStartFailed, .noteDiskLow: []
        }
    }

    /// 提示卡左邊的圖示（ui-design PRD 提示卡表）。
    public var icon: HintIcon {
        switch self {
        case .holdToTalk: .hand
        case .cancelledOtherKey: .xmark
        case .bluetooth: .bluetooth
        case .noMic, .micUnavailable: .mic
        case .micInterrupted: .alert
        case .limitReached: .timer
        case .silence: .mute
        case .accessibilityRevoked: .shield
        case .meetingReminder, .noteNoMic, .noteMicSilent, .noteNoMicPermission: .mic
        case .meetingReminderOff, .noteIdle: .note
        case .noteMicInterrupted, .noteStartFailed, .noteDiskLow: .alert
        case .noteTapFailed, .noteTapSilent: .speaker
        }
    }

    /// 圖示的色調；顏色只用在圖示上。以後新增的提示沒有指定時用資訊圓圈、灰色。
    public var tone: HintTone {
        switch self {
        case .holdToTalk, .bluetooth, .micUnavailable, .limitReached: .orange
        case .cancelledOtherKey, .silence: .gray
        case .noMic, .micInterrupted, .accessibilityRevoked: .red
        // 設計稿「膠囊與提示卡」：還在錄筆記嗎＝橘（無 tone）、聽不到電腦聲音＝紅；其餘照同類的卡
        case .meetingReminder, .meetingReminderOff, .noteIdle, .noteDiskLow: .orange
        case .noteNoMicPermission, .noteMicInterrupted, .noteNoMic, .noteMicSilent, .noteTapFailed, .noteTapSilent,
             .noteStartFailed: .red
        }
    }

    /// 鍵名夾在中文之間時，跟中文相鄰的那側若是英文或符號就加空格（「要按住 Fn」「只按住右 ⌘ 來聽寫」）。
    /// `after`＝鍵名後面沒有字。
    private static func spaced(_ key: String, after: Bool) -> String {
        func isCJK(_ c: Character?) -> Bool { c?.unicodeScalars.first.map { (0x4E00...0x9FFF).contains($0.value) } ?? false }
        let lead = isCJK(key.first) ? "" : " "
        let trail = after || isCJK(key.last) ? "" : " "
        return lead + key + trail
    }

    /// 停留秒數。
    public var duration: TimeInterval {
        switch self {
        case .holdToTalk: 5
        case .bluetooth, .noMic, .micUnavailable, .accessibilityRevoked: 8
        case .cancelledOtherKey, .limitReached, .silence, .micInterrupted: 3
        case .meetingReminder: 10
        case .meetingReminderOff: 0  // 不自動消失（`autoDismisses` 是 false）
        case .noteMicInterrupted: 5
        case .noteNoMicPermission, .noteNoMic, .noteMicSilent, .noteTapFailed, .noteTapSilent, .noteStartFailed,
             .noteDiskLow: 8
        case .noteIdle: 30
        }
    }

    /// false＝不會自己消失，要按按鈕、被取代或呼叫端收掉（「要關掉開會提醒嗎？」）。
    public var autoDismisses: Bool { self != .meetingReminderOff }

    /// 被別的卡取代時暫存起來，取代它的卡消失後再顯示回來（T10）。
    var returnsAfterReplaced: Bool { self == .meetingReminderOff }

    /// 滑鼠移開後接著剩下的秒數倒數（T7），其他卡移開後重新計整段停留時間。
    var resumesRemainingAfterHover: Bool {
        if case .meetingReminder = self { return true }
        return false
    }

    /// 開會提醒的兩種卡：開始筆記時立刻收掉（T6）。
    public var isMeetingCard: Bool {
        switch self {
        case .meetingReminder, .meetingReminderOff: true
        default: false
        }
    }

    /// 「需要輔助使用權限」「找不到麥克風」不會被這幾種取代，後者直接不顯示（決策 9）。
    var yieldsToSticky: Bool {
        switch self {
        case .holdToTalk, .bluetooth, .micUnavailable, .meetingReminder: true
        default: false
        }
    }

    var isSticky: Bool { self == .accessibilityRevoked || self == .noMic }
}

public enum HintIcon: Sendable { case hand, xmark, bluetooth, mic, alert, timer, mute, shield, note, speaker }
public enum HintTone: Sendable { case orange, gray, red }

/// 提示卡排程（決策 9、11）：一次一張、新的取代舊的（有例外）、各自的停留時間、滑鼠移上去暫停、「要按住」1 分鐘最多一次。
/// 筆記加的規則：不自動消失的卡（「要關掉開會提醒嗎？」）被取代時暫存，取代它的卡消失後顯示回來；
/// 開會提醒滑鼠移開後接著剩下的秒數倒數；每張卡怎麼結束（停滿時間、被取代、被關掉）都記下來，給 `MeetingReminder` 分辨「沒理」。
/// 純邏輯，時間（秒）從參數進來；外殼在 `deadline` 呼叫 `advance(to:)`。
public struct HintScheduler: Sendable {
    public static let holdToTalkInterval: TimeInterval = 60

    /// 一張卡怎麼結束的。
    public enum EndReason: Equatable, Sendable {
        /// 停滿停留時間自己消失。
        case expired
        /// 被另一張卡取代。
        case replaced
        /// `dismiss()`、`dismissMeetingCards()`：按了卡上的按鈕或卡片被關掉。
        case dismissed
    }

    public struct Ended: Equatable, Sendable {
        public let hint: Hint
        public let reason: EndReason
    }

    public private(set) var current: Hint?
    /// 目前這張卡消失的時間；滑鼠在卡上或不自動消失時是 nil。
    public private(set) var deadline: TimeInterval?
    private var hovered = false
    private var lastHoldToTalkAt: TimeInterval?
    /// 滑鼠移進去時這張卡剩下的停留秒數（只有 `resumesRemainingAfterHover` 的卡用）。
    private var remaining: TimeInterval?
    /// 被取代而暫存的卡（只有 `returnsAfterReplaced` 的卡）。
    private var parked: Hint?
    private var ended: [Ended] = []

    public init() {}

    /// 回傳這張卡有沒有顯示出來。沒顯示（被擋下）時不會有結束紀錄。
    @discardableResult
    public mutating func show(_ hint: Hint, at t: TimeInterval) -> Bool {
        advance(to: t)
        if hint.yieldsToSticky, current?.isSticky == true { return false }
        if case .holdToTalk = hint {
            if let last = lastHoldToTalkAt, t - last < Self.holdToTalkInterval { return false }
            lastHoldToTalkAt = t
        }
        if let old = current {
            if old != hint {
                ended.append(Ended(hint: old, reason: .replaced))
                if old.returnsAfterReplaced { parked = old }
            }
        }
        if parked == hint { parked = nil }
        current = hint
        remaining = hint.duration
        deadline = hovered || !hint.autoDismisses ? nil : t + hint.duration
        return true
    }

    /// 滑鼠移進／移出卡片：移進暫停計時；移出後，開會提醒接著剩下的秒數，其他卡重新計整段停留時間。
    public mutating func setHovered(_ inside: Bool, at t: TimeInterval) {
        hovered = inside
        guard let current else { return }
        if inside {
            if current.resumesRemainingAfterHover, let deadline { remaining = max(0, deadline - t) }
            deadline = nil
        } else if current.autoDismisses {
            deadline = t + (current.resumesRemainingAfterHover ? remaining ?? current.duration : current.duration)
        }
    }

    public mutating func advance(to t: TimeInterval) {
        guard let d = deadline, t >= d - 1e-9, let card = current else { return }
        ended.append(Ended(hint: card, reason: .expired))
        removeCurrent()
    }

    /// 按了卡上的按鈕或卡片被關掉；有暫存的卡就顯示回來。
    public mutating func dismiss() {
        if let card = current { ended.append(Ended(hint: card, reason: .dismissed)) }
        removeCurrent()
    }

    /// 開始筆記時（任何方式）收掉開會提醒泡泡和「要關掉開會提醒嗎？」，包括暫存起來的那張（T6）；其他卡不動。
    public mutating func dismissMeetingCards() {
        if let card = current, card.isMeetingCard {
            ended.append(Ended(hint: card, reason: .dismissed))
            current = nil
            deadline = nil
            remaining = nil
        }
        if parked?.isMeetingCard == true { parked = nil }
    }

    /// 取走並清空「卡怎麼結束」的紀錄（最舊的在前）；外殼每次呼叫 `show`／`advance`／`dismiss` 之後取一次，
    /// 把開會提醒的結果轉給 `MeetingReminder.bubbleEnded`。
    public mutating func takeEnded() -> [Ended] {
        defer { ended = [] }
        return ended
    }

    private mutating func removeCurrent() {
        current = parked
        parked = nil
        deadline = nil
        remaining = nil
    }
}

extension Hint {
    /// 「聽寫已取消」只在被打斷前已經講了這麼久才提示（決策 10）。
    public static let cancelledMinVoicedMs = 600

    /// 熱鍵狀態機丟掉這次聽寫後要跳的卡；不跳是 nil。「要按住」的「不再提醒」與 1 分鐘限制由呼叫端與排程處理。
    public static func afterDiscard(_ reason: DiscardReason, voicedMs: Int, holdKey: String) -> Hint? {
        switch reason {
        case .tapTimeout: .holdToTalk(key: holdKey)
        case .otherKey: voicedMs >= cancelledMinVoicedMs ? .cancelledOtherKey(key: holdKey) : nil
        case .restart, .escape: nil  // Esc：使用者自己取消，膠囊閃「已取消」就夠（驗收修正 2）
        }
    }
}

/// 「無法開始筆記」的原因。
public enum NoteStartFailure: Equatable, Sendable {
    /// 麥克風和電腦聲音兩軌都建不起來（CONTRACT 2.3）。
    case noAudio
    /// 筆記資料夾或音檔建不起來（規格未定，DECISIONS 主控第 6 條）。
    case files
}
