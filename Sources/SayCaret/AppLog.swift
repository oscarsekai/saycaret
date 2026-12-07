import Foundation
import SayCaretCore

/// `~/Library/Logs/SayCaret/app.log`：麥克風開始延遲、中斷、權限變化這類實機才看得到的事（驗收與 DECISIONS 的實測用）。
/// 超過 5MB 輪替成 `app.log.1`（lean-memory 第 10 條，規則在 Core 的 `LogFile`）。
/// 錯誤：寫不進去就略過，不影響聽寫。副作用：附加寫檔（背景佇列）。
enum AppLog {
    private static let q = DispatchQueue(label: "saycaret.applog")
    private static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/SayCaret/app.log")

    static func write(_ message: String) {
        let line = "\(Date().formatted(.iso8601)) \(message)\n"
        q.async { LogFile.append(line, to: url) }
    }
}
