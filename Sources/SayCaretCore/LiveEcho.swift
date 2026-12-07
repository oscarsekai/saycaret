import Foundation

/// 即時逐字稿藏起「我」那軌明顯的喇叭回音（驗收修正 3-C）。
///
/// 規則同轉錄程序 `dedup.is_echo`（CONTRACT 2.6）：「我」的段前後放寬 1.5 秒內的對方段接起來，
/// 「我」的 token 跟其中任一段連續文字的編輯距離 ≤ 0.4 × token 數就算回音；少於 4 個 token 不比。
/// 只藏不刪：`segments`／`live_segments` 照存，畫面才不顯示；整理完成後照舊由整理結果取代。
/// 簡繁不轉：即時版兩軌都已經由轉錄程序轉成台灣繁體。純函式。錯誤：無。副作用：無。
public enum LiveEcho {
    static let windowSec = 1.5
    static let minTokens = 4

    private static let variants: [Character: Character] = ["臺": "台", "裏": "裡", "着": "著", "麪": "麵"]

    /// 中文一字一個、英文與數字一詞一個；標點、空白、大小寫不計。
    public static func tokens(_ text: String) -> [String] {
        var out: [String] = []
        var word = ""
        for ch in text.lowercased() {
            let c = variants[ch] ?? ch
            if c.isASCII, c.isLetter || c.isNumber {
                word.append(c)
                continue
            }
            if !word.isEmpty { out.append(word); word = "" }
            if let v = c.unicodeScalars.first?.value, c.unicodeScalars.count == 1, (0x3400...0x9FFF).contains(v) {
                out.append(String(c))
            }
        }
        if !word.isEmpty { out.append(word) }
        return out
    }

    public static func isEcho(_ me: Note.Segment, them: [Note.Segment]) -> Bool {
        isEcho(tokens(me.text), me, them.map { ($0, tokens($0.text)) })
    }

    /// 要藏的段在 `segments` 裡的位置（只會是「我」的段）。
    public static func hidden(_ segments: [Note.Segment]) -> Set<Int> {
        let them = segments.filter { $0.track == .them }.map { ($0, tokens($0.text)) }
        guard !them.isEmpty else { return [] }
        var out: Set<Int> = []
        for (i, s) in segments.enumerated() where s.track == .me && isEcho(tokens(s.text), s, them) {
            out.insert(i)
        }
        return out
    }

    private static func isEcho(_ m: [String], _ me: Note.Segment, _ them: [(Note.Segment, [String])]) -> Bool {
        guard m.count >= minTokens else { return false }
        let lo = me.startSec - windowSec, hi = me.endSec + windowSec
        let hay = them.filter { $0.0.endSec > lo && $0.0.startSec < hi }
            .sorted { $0.0.startSec < $1.0.startSec }
            .flatMap(\.1)
        guard !hay.isEmpty else { return false }
        // 相似度 ≥ 0.6，用整數比較：5 × 編輯距離 ≤ 2 × token 數
        return 5 * bestSubstringDistance(m, hay) <= 2 * m.count
    }

    /// needle 跟 hay 裡任何一段連續子序列的最小編輯距離（起點不計成本）。
    static func bestSubstringDistance(_ needle: [String], _ hay: [String]) -> Int {
        var prev = [Int](repeating: 0, count: hay.count + 1)
        for (i, x) in needle.enumerated() {
            var cur = [i + 1]
            cur.reserveCapacity(hay.count + 1)
            for (j, y) in hay.enumerated() {
                cur.append(min(prev[j + 1] + 1, cur[j] + 1, prev[j] + (x == y ? 0 : 1)))
            }
            prev = cur
        }
        return prev.min() ?? 0
    }
}
