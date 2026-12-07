/// 權限說明視窗的內容（PRD 權限說明視窗；T41–T44）：三列各自的狀態與按鈕、進度、完成或要重開。
/// 純 struct；權限狀態由外殼每秒檢查後帶進來。錯誤：無。副作用：無。
public struct PermissionSheet: Equatable, Sendable {
    public enum Mic: Equatable, Sendable { case granted, denied, notDetermined }
    public enum Kind: Equatable, Sendable { case microphone, accessibility, inputMonitoring }
    public enum RowState: Equatable, Sendable {
        case allowed
        /// 還沒允許、排在最前面：浮起來、主要按鈕。
        case current
        /// 排在後面、也還沒允許：一般樣式的按鈕（可以不照順序處理）。
        case pending
    }
    public enum Action: Equatable, Sendable {
        /// 麥克風還沒問過：按鈕「允許」，跳系統詢問。
        case requestMic
        /// 「打開系統設定」對應頁。
        case openSettings(Kind)
    }
    public enum Screen: Equatable, Sendable { case list, done, needsRelaunch }

    public struct Row: Equatable, Sendable {
        public let kind: Kind
        public let title: String
        public let detail: String
        public let state: RowState
        /// 已允許時是 nil。
        public let action: Action?

        public var buttonTitle: String? {
            switch action {
            case .requestMic: "允許"
            case .openSettings: "打開系統設定"
            case nil: nil
            }
        }
    }

    public let rows: [Row]
    public let screen: Screen
    public let holdKey: String

    /// - Parameter inputMonitoring: 輸入監控已允許（外殼看快捷鍵監聽已在跑，或系統回報已允許）。
    /// - Parameter needsRelaunch: 現有的「請重開 SayCaret」狀態成立。
    public init(mic: Mic, accessibility: Bool, inputMonitoring: Bool, needsRelaunch: Bool, holdKey: String) {
        self.holdKey = holdKey
        let items: [(Kind, String, String, Bool, Action)] = [
            (.microphone, "麥克風", "用來聽你說話。錄音只在這台電腦轉錄。", mic == .granted,
             mic == .notDetermined ? .requestMic : .openSettings(.microphone)),
            (.accessibility, "輔助使用", "用來把轉好的文字貼到游標所在的 app。", accessibility, .openSettings(.accessibility)),
            (.inputMonitoring, "輸入監控", "用來偵測你按住 \(holdKey)。SayCaret 不會記錄你打的字。", inputMonitoring,
             .openSettings(.inputMonitoring)),
        ]
        var foundCurrent = false
        rows = items.map { kind, title, detail, allowed, action in
            if allowed { return Row(kind: kind, title: title, detail: detail, state: .allowed, action: nil) }
            defer { foundCurrent = true }
            return Row(kind: kind, title: title, detail: detail, state: foundCurrent ? .pending : .current, action: action)
        }
        screen = foundCurrent ? .list : needsRelaunch ? .needsRelaunch : .done
    }

    public var grantedCount: Int { rows.filter { $0.state == .allowed }.count }
    public var progress: String { "\(grantedCount) / \(rows.count) 已完成" }
    /// 完成畫面不顯示「稍後再說」；需要重開時仍有。
    public var showsLater: Bool { screen != .done }
    public var doneText: String { "完成，在任何地方按住 \(holdKey) 試試看" }
    public static let relaunchText = "還差一步：重開 SayCaret，快捷鍵才會生效"
}
