import Foundation

/// 主視窗「詞庫」頁（PRD 詞庫頁、T17–T20）：讀寫 `vocab.txt`（一行一個詞），每次改動前先重讀檔案、在最新內容上改再整個寫回。
///
/// 錯誤怎麼表現：`banner`。檔案在但讀不到（沒權限、不是文字）→ `.readFailed`，不顯示清單、不寫檔，下一次讀檔成功時消失；
/// 寫不進去（含第一次建立檔案失敗）→ `.writeFailed`，清單回到檔案實際內容，只在下一次寫檔成功時消失。
/// 副作用：讀寫 `url` 的檔案（必要時建立資料夾）。
public struct VocabEditor: Sendable {
    public enum Banner: Equatable, Sendable { case readFailed, writeFailed }

    public let url: URL
    public private(set) var words: [String] = []
    private var readFailed = false
    private var writeFailed = false

    public init(url: URL) {
        self.url = url
        reload()
    }

    /// 讀不到優先：讀不到時頁面也不能改，寫入錯誤沒有意義。
    public var banner: Banner? { readFailed ? .readFailed : writeFailed ? .writeFailed : nil }
    public var canEdit: Bool { !readFailed }

    /// 檔案內容 → 詞：每行去掉前後空白、略過空行、重複只留第一次（跟轉錄程序 `parse_vocab` 同規則）。
    public static func parse(_ text: String) -> [String] {
        var seen = Set<String>()
        return text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// 切到詞庫頁、主視窗回到前景時呼叫。
    public mutating func reload() {
        _ = readLatest()
    }

    /// 加入輸入框的文字（換行分成多個詞）。回傳 true＝輸入框可以清空；空白、讀不到、寫不進去時回傳 false。
    @discardableResult
    public mutating func add(_ input: String) -> Bool {
        let new = Self.parse(input)
        guard !new.isEmpty, let latest = readLatest() else { return false }
        let merged = latest + new.filter { !latest.contains($0) }
        if merged == latest { return true }  // 已經有的詞：檔案不變（T18）
        return write(merged)
    }

    public mutating func remove(_ word: String) {
        guard let latest = readLatest() else { return }
        write(latest.filter { $0 != word })
    }

    // MARK: -

    /// 回傳 nil＝讀不到（不能改）。檔案不存在＝空清單。
    private mutating func readLatest() -> [String]? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            readFailed = false
            words = []
            return []
        }
        guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else {
            readFailed = true
            words = []
            return nil
        }
        readFailed = false
        words = Self.parse(text)
        return words
    }

    @discardableResult
    private mutating func write(_ list: [String]) -> Bool {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            // 不用 .atomic：原子寫入是寫暫存檔再改名，唯讀的檔案也會被換掉，使用者設成唯讀就是不想被改
            try Data(Self.serialize(list).utf8).write(to: url)
            writeFailed = false
            words = list
            return true
        } catch {
            writeFailed = true
            _ = readLatest()
            return false
        }
    }

    private static func serialize(_ list: [String]) -> String {
        list.isEmpty ? "" : list.joined(separator: "\n") + "\n"
    }
}
