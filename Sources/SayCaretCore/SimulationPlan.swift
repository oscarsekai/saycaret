import Foundation

/// `--simulate-plan` 的計畫檔（lean-memory 第 11 條）：照步驟依序做，評估組用。
/// 錯誤：格式錯、未知步驟名、缺檔案 → `Problem`（第幾步、什麼錯）；呼叫端印出後非 0 結束，不啟動轉錄程序（T29）。
/// 副作用：無（檔案在不在由參數判斷）。
public struct SimulationPlan: Equatable, Sendable {
    public enum Step: Equatable, Sendable {
        /// 一次聽寫：即時速度餵，`final` 後存歷史並送取聲紋（跟正式 app 一樣）。
        case dictate(wav: URL)
        /// 一份筆記：至少一軌，餵完並等整理完。
        case note(me: URL?, them: URL?)
        /// 等閒置重開並等新程序就緒。
        case waitRecycle
        /// 把語音模型檔趕出系統檔案快取。
        case evictModelCache
        /// 量模擬 app 與轉錄程序的 phys_footprint；`waitSec`：量之前先等幾秒（lean-memory 第 12 條「final 後 2 秒」）。
        case sample(label: String?, waitSec: Double = 0)
    }

    public struct Problem: Error, Equatable, Sendable {
        /// 從 1 算起；0＝整份檔案的問題。
        public let step: Int
        public let message: String
        public init(step: Int, message: String) { self.step = step; self.message = message }
    }

    public let steps: [Step]

    /// - Parameter fileExists: 檢查步驟裡的錄音檔在不在。
    public static func parse(_ data: Data, fileExists: (URL) -> Bool) throws(Problem) -> SimulationPlan {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = root["steps"] as? [Any] else {
            throw Problem(step: 0, message: "計畫要是 {\"steps\": [...]}")
        }
        var steps: [Step] = []
        for (i, item) in raw.enumerated() {
            let n = i + 1
            guard let obj = item as? [String: Any], let type = obj["type"] as? String else {
                throw Problem(step: n, message: "步驟要是有 type 的物件")
            }
            func file(_ key: String) throws(Problem) -> URL? {
                guard let v = obj[key] else { return nil }
                guard let path = v as? String else { throw Problem(step: n, message: "\(key) 要是檔案路徑字串") }
                let url = URL(fileURLWithPath: path)
                guard fileExists(url) else { throw Problem(step: n, message: "檔案不存在：\(path)") }
                return url
            }
            switch type {
            case "dictate":
                guard let wav = try file("wav") else { throw Problem(step: n, message: "dictate 缺 wav") }
                steps.append(.dictate(wav: wav))
            case "note":
                let me = try file("me"), them = try file("them")
                guard me != nil || them != nil else { throw Problem(step: n, message: "note 的 me 和 them 至少要給一個") }
                steps.append(.note(me: me, them: them))
            case "wait_recycle": steps.append(.waitRecycle)
            case "evict_model_cache": steps.append(.evictModelCache)
            case "sample":
                let wait = obj["wait_sec"].map { $0 as? Double ?? -1 } ?? 0
                guard wait >= 0 else { throw Problem(step: n, message: "wait_sec 要是 0 以上的秒數") }
                steps.append(.sample(label: obj["label"] as? String, waitSec: wait))
            default: throw Problem(step: n, message: "未知的步驟：\(type)")
            }
        }
        return SimulationPlan(steps: steps)
    }
}
