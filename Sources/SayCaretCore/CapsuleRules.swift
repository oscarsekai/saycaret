import CoreGraphics
import Foundation

/// 螢幕下方膠囊現在顯示什麼（程式內舊名 HUD）。
public enum CapsuleState: Equatable, Sendable {
    /// 待命：細條。沒在錄音、沒在轉錄、沒在顯示短訊息；提示卡、模型載入中、錯誤都不影響。
    case idle
    /// `since` 是錄音開始（最初按下）的 systemUptime，倒數用。
    case recording(locked: Bool, loading: Bool, since: TimeInterval)
    case transcribing
    case message(String)
    /// 帶錯誤圖示的短訊息：留著，直到按聽寫快捷鍵或點膠囊（lean-memory 第 16 條）。
    case errorMessage(String)
    /// 筆記錄音中、沒在聽寫：紅點加計時。計時用筆記引擎的時間軸秒數（只算有錄到的部分，跟筆記視窗、橫幅一致，T50），
    /// 不放在狀態裡：每秒都在變，放進來狀態就每秒「改變」一次。
    case noteRecording
    /// 筆記錄音中聽寫：紅點加聽寫波紋，計時暫時不顯示；`locked`＝鎖定錄音（另有停止鍵）。
    case noteDictating(locked: Bool, loading: Bool)

    public enum Recording: Sendable { case hold, locked }

    /// 聽寫錄音優先（聽寫的樣子優先於紅點計時；筆記錄音中就是「筆記中聽寫」），其次短訊息（錯誤要看得到，
    /// 顯示完回到紅點計時），再來筆記紅點計時，最後轉錄中（dictation-polish 2.5：錄音中又有上一次在轉錄時顯示錄音；
    /// 筆記錄音中聽寫放開後的轉錄也只顯示紅點計時，T16）。會後整理、產生摘要不影響膠囊（算待命），所以不是參數。
    /// - Parameter noteRecording: 正在錄筆記。
    /// - Parameter flashIsError: `flash` 是錯誤（留著的那種，lean-memory 第 16 條）。
    public static func from(recording: Recording?, loading: Bool, recordingSince: TimeInterval, flash: String?,
                            flashIsError: Bool = false, pending: Int, noteRecording: Bool = false) -> CapsuleState {
        if let recording {
            if noteRecording { return .noteDictating(locked: recording == .locked, loading: loading) }
            return .recording(locked: recording == .locked, loading: loading, since: recordingSince)
        }
        if let flash { return flashIsError ? .errorMessage(flash) : .message(flash) }
        if noteRecording { return .noteRecording }
        return pending > 0 ? .transcribing : .idle
    }

    /// 畫面要不要定時重讀時間：只有聽寫倒數（`since` 起算）與筆記紅點計時（時間軸秒數不發布）會隨時間變。
    /// 其他狀態不重讀，待命時膠囊不會一直重算（lean-memory T25：閒置 CPU < 1%）。
    public var needsClock: Bool {
        switch self {
        case .recording, .noteRecording: true
        case .idle, .transcribing, .message, .errorMessage, .noteDictating: false
        }
    }
}

/// 膠囊的滑過、點擊規則（PRD 膠囊；T32–T36、T49）。純函式。錯誤：無。副作用：無。
public enum CapsuleRules {
    /// 感應範圍：看得到的形狀往外 8 點。
    public static let hoverMargin: CGFloat = 8
    /// 展開動畫 0.38 秒，加上停著 0.3 秒才出現標籤。
    public static let tipDelay: TimeInterval = 0.68

    public enum Click: Equatable, Sendable {
        /// 等於按一次鎖定錄音快捷鍵。
        case startLocked
        /// 等於鎖定錄音中再按一次鎖定錄音快捷鍵。
        case finishLocked
        /// 開始筆記（展開後的「筆記」鍵）。
        case startNote
        /// 筆記視窗拉到前面並拿到焦點（紅點計時；視窗被關掉了就重新打開）。
        case openNoteWindow
        /// 收掉留著的錯誤提示（只收掉，不開始聽寫；lean-memory 第 16 條）。
        case dismissMessage
    }

    /// 待命滑過展開後的兩個鍵（左到右）。
    public enum ExpandedButton: CaseIterable, Sendable { case dictation, note }

    public static func sensingRect(visible: CGRect) -> CGRect { visible.insetBy(dx: -hoverMargin, dy: -hoverMargin) }

    /// 看的是滑鼠目前的位置，不只是移入那一刻：轉錄完回到待命時滑鼠還在膠囊上就直接展開。
    public static func isExpanded(_ state: CapsuleState, mouseInside: Bool) -> Bool { state == .idle && mouseInside }

    /// - Parameter expandedFor: 這次展開到現在幾秒；沒展開是 nil。
    public static func showsTip(expandedFor: TimeInterval?, hintShowing: Bool) -> Bool {
        guard let expandedFor, !hintShowing else { return false }
        return expandedFor >= tipDelay - 1e-9
    }

    /// 點膠囊本體。待命時（展開前）等於點「聽寫」；展開後點哪個鍵用 `click(button:)`。
    /// 膠囊是聽寫的樣子（含筆記中聽寫）時，點一下一律是結束這次鎖定錄音，不會拉出筆記視窗（T16）；
    /// 按住模式下點擊算「其他鍵」，由熱鍵狀態機處理（dictation-polish 決策 8），這裡不回應。
    public static func click(_ state: CapsuleState) -> Click? {
        switch state {
        case .idle: .startLocked
        case .recording(locked: true, _, _), .noteDictating(locked: true, _): .finishLocked
        case .noteRecording: .openNoteWindow
        case .errorMessage: .dismissMessage
        case .recording, .noteDictating, .transcribing, .message: nil
        }
    }

    /// 展開後點某個鍵：「聽寫」開始鎖定錄音（T4），「筆記」開始筆記（T2）。
    public static func click(button: ExpandedButton) -> Click {
        switch button {
        case .dictation: .startLocked
        case .note: .startNote
        }
    }

    /// 滑鼠停在「筆記」鍵上的說明；筆記快捷鍵未設定時拿掉鍵名（T1、T5）。
    public static func noteTip(noteKey: String?) -> String { NoteKeyLabel.text("開始筆記", key: noteKey) }

    /// 膠囊上筆記計時：不到 1 小時 `m:ss`，之後 `h:mm:ss`（2.1）；小數捨去，負數當 0。
    public static func timerText(seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let (h, m, s) = (total / 3600, total % 3600 / 60, total % 60)
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// 「已複製」只在膠囊待命時顯示；其他時候剪貼簿照樣更新，但不顯示、不排隊。
    public static func showsCopied(_ state: CapsuleState) -> Bool { state == .idle }
}
