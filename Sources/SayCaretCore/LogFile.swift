import Foundation

/// app.log、worker.log 的輪替（lean-memory 第 10 條）：超過 5MB 就把目前的檔改名成 `.1`（蓋掉舊的 `.1`），再開新檔。
/// 錯誤：改名或寫入失敗就照常附加或略過，不影響聽寫（契約表「log 輪替」）。副作用：改名、附加寫檔。
public enum LogFile {
    public static let limit = 5 * 1024 * 1024

    /// 檔案超過 `limit` 位元組就改名成 `<檔名>.1`；沒超過或不存在什麼都不做。
    public static func rotateIfNeeded(_ url: URL) {
        let fm = FileManager.default
        guard let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > limit else { return }
        let old = URL(fileURLWithPath: url.path + ".1")
        try? fm.removeItem(at: old)
        try? fm.moveItem(at: url, to: old)  // 改名失敗：照常附加在原檔
    }

    /// 寫入前先檢查輪替，再把一行附加到檔尾（檔案或資料夾不存在就建）。
    public static func append(_ line: String, to url: URL) {
        let data = Data(line.utf8)
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        rotateIfNeeded(url)
        guard let h = try? FileHandle(forWritingTo: url) else {
            try? data.write(to: url)
            return
        }
        defer { try? h.close() }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: data)
    }
}
