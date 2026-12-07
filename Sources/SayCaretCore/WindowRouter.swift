/// 主視窗側欄的項目（PRD 主視窗；順序：聽寫、筆記、詞庫），主視窗依 `allCases` 畫側欄與頁面。
public enum SidebarItem: String, CaseIterable, Sendable {
    case dictation, notes, vocab

    public var title: String {
        switch self {
        case .dictation: "聽寫"
        case .notes: "筆記"
        case .vocab: "詞庫"
        }
    }
}

/// 設定對話框的分類（PRD 設定對話框；順序照設計稿：一般、快捷鍵、麥克風、筆記、模型提供者、關於），
/// 對話框依 `allCases` 畫左邊清單。設計稿的「詞庫」分頁不做（詞庫在主視窗側欄）。
public enum SettingsCategory: String, CaseIterable, Sendable {
    case general, shortcuts, microphone, notes, provider, about

    public var title: String {
        switch self {
        case .general: "一般"
        case .shortcuts: "快捷鍵"
        case .microphone: "麥克風"
        case .notes: "筆記"
        case .provider: "模型提供者"
        case .about: "關於"
        }
    }
}

/// 什麼時候打開主視窗、打開哪一頁、設定對話框停在哪個分類、SayCaret 該不該出現在 Dock（PRD 主視窗、設定對話框、Dock 與 ⌘Tab；T1–T6、T21）。
/// 純函式。錯誤：無。副作用：無（外殼照 `Plan` 開關視窗）。
public enum WindowRouter {
    public enum Entry: Equatable, Sendable {
        /// 登入時自動啟動以外的啟動與再打開：Finder、Spotlight、`open`、Dock 圖示、第二實例通知、重開後；分不出時也算這個。
        case manualOpen
        case loginLaunch
        /// 選單「打開 SayCaret」。
        case menuOpen
        /// 選單「編輯詞庫…」。
        case editVocab
        /// 選單「設定…」、⌘,。
        case settings
        /// 螢幕上方選單「關於 SayCaret」。
        case about
        /// 提示卡「換麥克風」「選擇麥克風」。
        case chooseMic
        /// 權限說明視窗按「完成」。
        case permissionDone
        /// 從筆記視窗要打開 SayCaret 的設定（T30「選擇模型提供者」、T41 問答輸入框的提示）：主視窗拉到前面，
        /// 在上面跳出設定對話框停在 `category`（已開著就切過去）；筆記視窗留在原處。
        /// 主視窗上有其他對話框（改正、刪除確認…）時不跳，等它關掉（`Plan.deferredSettings`）。
        case settingsFromNote(SettingsCategory)
        /// 要看筆記清單（主視窗切到「筆記」頁）。
        case notesList

        /// 會換頁或跳設定的入口：改正對話框開著時讓步。
        var yieldsToCorrection: Bool {
            switch self {
            case .editVocab, .settings, .about, .chooseMic, .notesList: true
            case .manualOpen, .loginLaunch, .menuOpen, .permissionDone, .settingsFromNote: false
            }
        }
    }

    public struct Snapshot: Equatable, Sendable {
        /// 看得到或縮到 Dock 都算開著。
        public var mainOpen: Bool
        public var permissionOpen: Bool
        /// 設定對話框開著時的分類；關著是 nil。
        public var settingsCategory: SettingsCategory?
        public var correctionOpen: Bool
        /// 缺輔助使用或輸入監控（麥克風、「請重開 SayCaret」不算）。
        public var permissionMissing: Bool
        /// 主視窗上有改正對話框以外的對話框（例如刪除筆記的確認）。
        public var otherDialogOpen: Bool

        public init(mainOpen: Bool, permissionOpen: Bool, settingsCategory: SettingsCategory?, correctionOpen: Bool,
                    permissionMissing: Bool, otherDialogOpen: Bool = false) {
            self.mainOpen = mainOpen
            self.permissionOpen = permissionOpen
            self.settingsCategory = settingsCategory
            self.correctionOpen = correctionOpen
            self.permissionMissing = permissionMissing
            self.otherDialogOpen = otherDialogOpen
        }
    }

    public struct Plan: Equatable, Sendable {
        public enum Main: Equatable, Sendable {
            case none
            /// 拉到最前面（含從 Dock 叫回來），頁面、搜尋、捲動、開著的對話框都不變。
            case bringToFront
            /// 原本關著：打開並顯示「聽寫」頁、搜尋清空、捲到最上面。
            case openFresh
        }

        public var main: Main
        public var showPermission: Bool
        public var page: SidebarItem?
        /// 要顯示（或切到）的設定分類；nil＝不動。
        public var settings: SettingsCategory?
        public var closeSettings: Bool
        public var closePermission: Bool
        /// 現在不跳、等主視窗上的對話框關掉後再顯示（或切到）的設定分類；外殼記下來，對話框一關就照這個分類再走一次入口。
        /// 沒有要等的是 nil。
        public var deferredSettings: SettingsCategory?

        public init(main: Main = .none, showPermission: Bool = false, page: SidebarItem? = nil,
                    settings: SettingsCategory? = nil, closeSettings: Bool = false, closePermission: Bool = false,
                    deferredSettings: SettingsCategory? = nil) {
            self.main = main
            self.showPermission = showPermission
            self.page = page
            self.settings = settings
            self.closeSettings = closeSettings
            self.closePermission = closePermission
            self.deferredSettings = deferredSettings
        }
    }

    public static func plan(_ entry: Entry, _ s: Snapshot) -> Plan {
        // 改正對話框裡可能有還沒存的改正：只拉到前面，不關對話框、不換頁、不跳設定（PRD 對話框衝突）
        if entry.yieldsToCorrection && s.correctionOpen { return Plan(main: .bringToFront) }
        let open: Plan.Main = s.mainOpen ? .bringToFront : .openFresh
        // 筆記視窗要開設定：有別的對話框（改正對話框也算，裡面可能有還沒存的東西）就先等，不丟掉這次要求
        if case .settingsFromNote(let category) = entry, s.correctionOpen || s.otherDialogOpen {
            return Plan(main: .bringToFront, deferredSettings: category)
        }
        switch entry {
        case .loginLaunch:
            return Plan()
        case .manualOpen:
            if s.mainOpen { return Plan(main: .bringToFront) }
            if s.permissionMissing && !s.permissionOpen { return Plan(showPermission: true) }
            return Plan(main: .openFresh)
        case .menuOpen:
            return Plan(main: open)
        case .permissionDone:
            return Plan(main: open, closePermission: true)
        case .editVocab:
            return Plan(main: open, page: .vocab, closeSettings: s.settingsCategory != nil)
        case .settings:
            return Plan(main: open, settings: s.settingsCategory == nil ? .general : nil)
        case .about:
            return Plan(main: open, settings: .about)
        case .chooseMic:
            return Plan(main: open, settings: .microphone)
        case .settingsFromNote(let category):
            return Plan(main: open, settings: category)
        case .notesList:
            return Plan(main: open, page: .notes, closeSettings: s.settingsCategory != nil)
        }
    }

    /// 主視窗、權限說明視窗或任何一個筆記視窗開著時是一般 app（Dock、⌘Tab、螢幕上方選單）；全部關掉後只剩選單列圖示（T56）。
    /// 只開著筆記視窗時點 Dock 圖示，走 `.manualOpen` 的規則打開主視窗。
    public static func showsInDock(mainOpen: Bool, permissionOpen: Bool, noteWindowOpen: Bool = false) -> Bool {
        mainOpen || permissionOpen || noteWindowOpen
    }

    /// 筆記視窗打開的方式（PRD What Changes 焦點規則）。
    public enum NoteWindowEntry: Sendable {
        // 不搶正在用的 app 的焦點
        case shortcut, menu, meetingReminder, capsuleNoteButton
        // 點 SayCaret 自己畫面上的東西去打開某份筆記：拉到前面並拿到焦點
        case capsuleTimer, notesPageBanner, notesPageList, notesPageStartButton
    }

    public enum NoteWindowPresentation: Equatable, Sendable {
        /// `orderFrontRegardless`，不啟動 app（CONTRACT 決策 15、T2）。
        case showWithoutActivating
        /// 照一般方式拉到前面並拿到焦點（視窗被關掉了就重新打開）。
        case bringToFrontAndFocus
    }

    public static func presentation(of entry: NoteWindowEntry) -> NoteWindowPresentation {
        switch entry {
        case .shortcut, .menu, .meetingReminder, .capsuleNoteButton: .showWithoutActivating
        case .capsuleTimer, .notesPageBanner, .notesPageList, .notesPageStartButton: .bringToFrontAndFocus
        }
    }
}
