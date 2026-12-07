import Foundation

/// 某個時間相對「現在」是哪一天；聽寫頁的分組標題與選單「最近一次」共用同一套判斷（昨天優先於今年）。
/// 純函式。錯誤：無。副作用：無。
enum RelativeDay: Equatable {
    case today, yesterday, thisYear, earlier

    init(_ d: Date, now: Date, _ cal: Calendar) {
        if cal.isDate(d, inSameDayAs: now) {
            self = .today
        } else if let y = cal.date(byAdding: .day, value: -1, to: now), cal.isDate(d, inSameDayAs: y) {
            self = .yesterday
        } else if cal.component(.year, from: d) == cal.component(.year, from: now) {
            self = .thisYear
        } else {
            self = .earlier
        }
    }

    /// 時分補 0：「09:05」。
    static func clock(_ d: Date, _ cal: Calendar) -> String {
        let c = cal.dateComponents([.hour, .minute], from: d)
        return String(format: "%02d:%02d", c.hour!, c.minute!)
    }
}

extension HistoryEntry {
    /// 列與「最近一次」上的 app 名稱：查不到名稱（app 被刪了）顯示 bundle id；沒記錄是 nil（DECISIONS 28）。
    func appLabel(_ appName: (String) -> String?) -> String? { frontApp.map { appName($0) ?? $0 } }
}
