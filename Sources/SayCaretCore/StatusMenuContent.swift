import Foundation

/// 設定裡選的麥克風（dictation-polish 決策 12）：用 UID 比對，名稱只拿來在裝置不在時顯示。沒有選（nil）＝系統預設。
public struct MicSelection: Codable, Equatable, Sendable {
    public let uid: String
    public let name: String
    public init(uid: String, name: String) { self.uid = uid; self.name = name }
}

/// 一支輸入裝置的顯示資訊（Core Audio 的查詢在 app 端）。
public struct MicDevice: Equatable, Sendable {
    public let uid: String
    public let name: String
    public let isBluetooth: Bool
    public init(uid: String, name: String, isBluetooth: Bool) {
        self.uid = uid; self.name = name; self.isBluetooth = isBluetooth
    }
}

/// 選單與設定「麥克風」的一個選項。
public struct MicOption: Equatable, Sendable {
    public let name: String
    /// 選這一項要存的值；系統預設是 nil。
    public let selection: MicSelection?
    public let selected: Bool
    public let connected: Bool
    public let isBluetooth: Bool

    public var menuTitle: String { connected ? name : "\(name)（未連接）" }
}

/// 選單列選單要顯示的文字（PRD 選單；T29、T30）。純函式。錯誤：無。副作用：無。
public enum StatusMenuContent {
    public struct Recent: Equatable, Sendable {
        public let header: String
        /// 換行換成空格；兩行截斷由畫面處理。
        public let body: String
        /// 點了複製的完整顯示文字。
        public let copyText: String
    }

    /// 最新一筆顯示文字不是空的成功紀錄；沒有就是 nil（這格不出現）。
    public static func recent(entries: [HistoryEntry], now: Date, calendar: Calendar,
                              appName: (String) -> String?) -> Recent? {
        guard let e = entries.filter({ $0.status == .ok && !$0.displayText.isEmpty })
            .max(by: { $0.createdAt < $1.createdAt })
        else { return nil }
        let parts = ["最近一次", time(e.createdAt, now: now, calendar), e.appLabel(appName)]
        let body = e.displayText.replacingOccurrences(of: "\r\n", with: " ").components(separatedBy: .newlines)
            .joined(separator: " ")
        return Recent(header: parts.compactMap { $0 }.joined(separator: " · "), body: body, copyText: e.displayText)
    }

    /// 今天「15:42」、昨天「昨天 15:42」、今年「11/24 15:42」、更早「2025/12/31 15:42」；昨天優先。月日不補 0、時分補 0。
    private static func time(_ d: Date, now: Date, _ cal: Calendar) -> String {
        let c = cal.dateComponents([.year, .month, .day], from: d)
        let hm = RelativeDay.clock(d, cal)
        switch RelativeDay(d, now: now, cal) {
        case .today: return hm
        case .yesterday: return "昨天 \(hm)"
        case .thisYear: return "\(c.month!)/\(c.day!) \(hm)"
        case .earlier: return "\(c.year!)/\(c.month!)/\(c.day!) \(hm)"
        }
    }

    /// 選單「開始筆記」「結束筆記」（T55）：錄音中變「結束筆記」，右邊照樣顯示快捷鍵；未設定時 `shortcut` 是 nil（不顯示）。
    public struct NoteItem: Equatable, Sendable {
        public let title: String
        public let shortcut: String?
    }

    public static func noteItem(recording: Bool, noteKey: String?) -> NoteItem {
        let button = NoteKeyLabel.pageHeaderButton(recording: recording, key: noteKey)
        return NoteItem(title: button.title, shortcut: button.key)
    }

    /// 系統預設、每個輸入裝置，選的那支不在時多一項（打勾在它身上）。
    public static func micOptions(devices: [MicDevice], selection: MicSelection?) -> [MicOption] {
        var options = [MicOption(name: "系統預設", selection: nil, selected: selection == nil, connected: true,
                                 isBluetooth: false)]
        options += devices.map {
            MicOption(name: $0.name, selection: MicSelection(uid: $0.uid, name: $0.name), selected: $0.uid == selection?.uid,
                      connected: true, isBluetooth: $0.isBluetooth)
        }
        if let selection, !devices.contains(where: { $0.uid == selection.uid }) {
            options.append(MicOption(name: selection.name, selection: selection, selected: true, connected: false,
                                     isBluetooth: false))
        }
        return options
    }

    public static func micTitle(devices: [MicDevice], selection: MicSelection?) -> String {
        let chosen = micOptions(devices: devices, selection: selection).first(where: \.selected)!
        return "麥克風：\(chosen.menuTitle)"
    }
}
