/// 顯示筆記鍵名的所有地方共用的規則（PRD What Changes）：筆記快捷鍵是「未設定」（nil）時一律拿掉鍵名，
/// 包括膠囊說明「開始筆記」、開會提醒小字「要開始筆記嗎？」、筆記頁頁首「開始筆記」、選單項目右邊。
/// 日後新增顯示筆記鍵名的地方也走這裡。純函式。錯誤：無。副作用：無。
public enum NoteKeyLabel {
    /// 「開始筆記 ⌥M」；沒有鍵名時只有「開始筆記」。
    public static func text(_ base: String, key: String?) -> String {
        guard let key, !key.isEmpty else { return base }
        return "\(base) \(key)"
    }

    /// 開會提醒小字（2.2）：「要開始筆記嗎？⌥M」，沒有鍵名時「要開始筆記嗎？」。
    public static func meetingSubtitle(key: String?) -> String {
        guard let key, !key.isEmpty else { return "要開始筆記嗎？" }
        return "要開始筆記嗎？\(key)"
    }

    /// 筆記頁頁首右邊的鍵（T42）：錄音中變「結束筆記」，鍵名照樣顯示（未設定時不顯示）。
    public static func pageHeaderButton(recording: Bool, key: String?) -> Button {
        Button(title: recording ? "結束筆記" : "開始筆記", key: key.flatMap { $0.isEmpty ? nil : $0 })
    }

    public struct Button: Equatable, Sendable {
        public let title: String
        /// 畫成鍵帽；nil＝不畫。
        public let key: String?
    }
}
