import Foundation

/// 主視窗「聽寫」頁要畫的全部內容（PRD 聽寫頁、T8–T16）：今天三格數字、依日期分組的列、搜尋、空狀態。
/// 純計算：歷史、現在時間、日曆、搜尋字、有錄音檔的紀錄、bundle id → app 名稱都從參數進來。錯誤：無。副作用：無。
public struct DictationFeed: Equatable, Sendable {
    public struct Stat: Equatable, Sendable {
        public let value: String
        public let unit: String?
        public init(value: String, unit: String?) { self.value = value; self.unit = unit }
    }

    public struct Stats: Equatable, Sendable {
        public let count: Stat
        public let characters: Stat
        public let typicalWait: Stat
    }

    public enum Badge: Equatable, Sendable { case corrected, failed }
    public enum RowButton: Equatable, Sendable { case play, copy, correct }

    public struct Row: Equatable, Identifiable, Sendable {
        public let id: String
        public let time: String
        public let meta: String
        public let app: String?
        /// 顯示文字；沒有文字時是「（沒有文字）」，`isPlaceholder` 為 true。
        public let text: String
        public let isPlaceholder: Bool
        public let badge: Badge?
        /// 改正過的紀錄原本的轉錄（刪除線灰字）。
        public let original: String?
        public let buttons: [RowButton]
    }

    public struct Group: Equatable, Identifiable, Sendable {
        public let title: String
        public let rows: [Row]
        public var id: String { title }
    }

    public enum Empty: Equatable, Sendable {
        case noHistory
        case noMatch(String)
    }

    public static let placeholder = "（沒有文字）"

    public let stats: Stats
    public let groups: [Group]
    public let empty: Empty?

    /// - Parameters:
    ///   - withAudio: 錄音檔還在的紀錄 id（呼叫端在聽寫頁出現、歷史變動時檢查）。
    ///   - appName: bundle id → app 名稱；查不到回 nil，列上改顯示 bundle id。
    public init(entries: [HistoryEntry], now: Date, calendar: Calendar, query: String, withAudio: Set<String>,
                appName: (String) -> String?) {
        stats = Self.stats(entries.filter { calendar.isDate($0.createdAt, inSameDayAs: now) && $0.status == .ok })
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matched = entries.filter { keyword.isEmpty || Self.matches($0, keyword) }
            .sorted { $0.createdAt > $1.createdAt }
        var groups: [Group] = []
        var currentDay: Date?
        var rows: [Row] = []
        func flush() {
            if let day = currentDay, !rows.isEmpty { groups.append(Group(title: Self.title(day, now: now, calendar), rows: rows)) }
            rows = []
        }
        for e in matched {
            let day = calendar.startOfDay(for: e.createdAt)
            if day != currentDay { flush(); currentDay = day }
            rows.append(Self.row(e, calendar: calendar, hasAudio: withAudio.contains(e.id), appName: appName))
        }
        flush()
        self.groups = groups
        empty = entries.isEmpty ? .noHistory : groups.isEmpty ? .noMatch(keyword) : nil
    }

    // MARK: - 數字

    private static func stats(_ today: [HistoryEntry]) -> Stats {
        let chars = today.reduce(0) { $0 + $1.displayText.filter { !$0.isWhitespace }.count }
        let latencies = today.compactMap(\.releaseLatencyMs).sorted()
        let wait: Stat
        if latencies.isEmpty {
            wait = Stat(value: "—", unit: nil)
        } else {
            // 取中位數（偶數筆取中間兩筆的平均），偶爾卡一次不會拉高整天的數字；
            // 先把毫秒四捨五入成整數，再以 100 毫秒為單位四捨五入（PRD：850→0.9、849→0.8）
            let mid = latencies.count / 2
            let median = latencies.count.isMultiple(of: 2)
                ? Double(latencies[mid - 1] + latencies[mid]) / 2 : Double(latencies[mid])
            let ms = median.rounded()
            let tenths = Int((ms / 100).rounded())
            wait = Stat(value: "\(tenths / 10).\(tenths % 10)", unit: "秒")
        }
        return Stats(count: Stat(value: grouped(today.count), unit: "次"),
                     characters: Stat(value: grouped(chars), unit: "字"), typicalWait: wait)
    }

    /// 千位加逗號；不跟著系統地區設定變。
    static func grouped(_ n: Int) -> String {
        let digits = Array(String(n))
        var out = ""
        for (i, d) in digits.enumerated() {
            if i > 0 && (digits.count - i) % 3 == 0 { out.append(",") }
            out.append(d)
        }
        return out
    }

    // MARK: - 分組與列

    private static let weekdays = ["星期日", "星期一", "星期二", "星期三", "星期四", "星期五", "星期六"]

    private static func title(_ day: Date, now: Date, _ cal: Calendar) -> String {
        let c = cal.dateComponents([.year, .month, .day, .weekday], from: day)
        // 年份看是不是今年，跟「昨天」無關：1/1 看到的昨天要寫年份
        let thisYear = cal.component(.year, from: now) == c.year
        let date = "\(thisYear ? "" : "\(c.year!)年")\(c.month!)月\(c.day!)日 \(weekdays[c.weekday! - 1])"
        switch RelativeDay(day, now: now, cal) {
        case .today: return "今天 · \(date)"
        case .yesterday: return "昨天 · \(date)"
        case .thisYear, .earlier: return date
        }
    }

    private static func row(_ e: HistoryEntry, calendar: Calendar, hasAudio: Bool, appName: (String) -> String?) -> Row {
        let mode = switch e.mode {
        case .hold: "按住"
        case .locked: "鎖定"
        case .simulate: "模擬"
        }
        let failed = e.status == .failed
        let text = failed ? "" : e.displayText
        var buttons: [RowButton] = hasAudio ? [.play] : []
        if !failed {
            if !text.isEmpty { buttons.append(.copy) }
            buttons.append(.correct)
        }
        return Row(
            id: e.id, time: RelativeDay.clock(e.createdAt, calendar), meta: "\(mode) · \(duration(e.durationSec))",
            app: e.appLabel(appName), text: text.isEmpty ? placeholder : text, isPlaceholder: text.isEmpty,
            badge: failed ? .failed : e.correctedText != nil ? .corrected : nil,
            original: failed ? nil : e.correctedText.map { _ in e.text }, buttons: buttons)
    }

    /// 先四捨五入到 0.1 秒；不到 60.0 寫「15.9 秒」，60.0 以上改用原始秒數四捨五入到秒寫「1 分 15 秒」（PRD 列）。
    static func duration(_ sec: Double) -> String {
        let tenths = (sec * 10).rounded()
        if tenths < 600 { return String(format: "%.1f 秒", tenths / 10) }
        let s = Int(sec.rounded())
        return "\(s / 60) 分 \(s % 60) 秒"
    }

    private static func matches(_ e: HistoryEntry, _ keyword: String) -> Bool {
        let fields = e.correctedText == nil ? [e.text] : [e.displayText, e.text]
        return fields.contains { $0.range(of: keyword, options: .caseInsensitive) != nil }
    }
}
