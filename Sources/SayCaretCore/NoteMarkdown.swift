import Foundation

/// 筆記的 Markdown 與匯出檔名（CONTRACT 3.4、2.8，PRD T44）。純函式，時區從參數進來。
public enum NoteMarkdown {
    /// 複製為 Markdown／匯出 .md 的內容。
    public static func render(_ note: Note, timeZone: TimeZone = .current) -> String {
        var out = "# \(note.title)\n\n"
        out += "\(stamp(note.createdAt, "yyyy-MM-dd HH:mm", timeZone)) · \(duration(note.durationSec))\n\n"
        out += "## 我的重點\n\n\(note.highlights.isEmpty ? "（無）" : note.highlights)\n\n"
        if let s = note.summary {
            out += "## 摘要\n\n> 由 \(s.provider.displayName) 產生 · \(stamp(s.createdAt, "yyyy-MM-dd HH:mm", timeZone))\n\n"
            out += demoteHeadings(s.text) + "\n\n"
        }
        out += "## 逐字稿\n\n"
        for seg in note.segments {
            let who = note.speakerLabel(seg)
            out += "**[\(NoteTime.format(seg.startSec))] \(who)：** \(seg.text)  \n"
        }
        return out
    }

    /// 匯出檔名：`YYYY-MM-DD HHmm <標題>.md`。標題的 `/`、`:` 換成 `-`、去前後空白、最多 200 個 UTF-8 位元組
    /// （不切斷字元）；`exists` 回傳 true 時加 ` (2)`、` (3)`…。
    public static func exportFileName(_ note: Note, timeZone: TimeZone = .current, exists: (String) -> Bool) -> String {
        let head = stamp(note.createdAt, "yyyy-MM-dd HHmm", timeZone)
        let title = truncate(sanitize(note.title), maxBytes: 200)
        let base = title.isEmpty ? head : "\(head) \(title)"
        var name = base + ".md"
        var n = 2
        while exists(name) {
            name = "\(base) (\(n)).md"
            n += 1
        }
        return name
    }

    private static func sanitize(_ title: String) -> String {
        title.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func truncate(_ s: String, maxBytes: Int) -> String {
        var out = "", bytes = 0
        for ch in s {
            let n = String(ch).utf8.count
            if bytes + n > maxBytes { break }
            out.append(ch)
            bytes += n
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// 長度四捨五入到分鐘；不到 1 分鐘寫「不到 1 分鐘」。
    private static func duration(_ sec: Double) -> String {
        let minutes = Int((sec / 60).rounded())
        return minutes < 1 ? "不到 1 分鐘" : "\(minutes) 分鐘"
    }

    /// 摘要內文的標題降一級（`#` 開頭的每一行多加一個 `#`）。
    private static func demoteHeadings(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.hasPrefix("#") ? "#" + $0 : String($0) }.joined(separator: "\n")
    }

    private static func stamp(_ date: Date, _ format: String, _ tz: TimeZone) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = tz
        f.dateFormat = format
        return f.string(from: date)
    }
}
