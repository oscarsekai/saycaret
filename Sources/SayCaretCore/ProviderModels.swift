import Foundation

/// 設定 › 模型提供者的下拉選單裡一個模型。`id` 是傳給 CLI `--model`／`-m` 的值，`name` 給人看。
public struct ProviderModel: Equatable, Sendable {
    public var id: String
    public var name: String
    public init(id: String, name: String) { self.id = id; self.name = name }
}

/// 各家模型清單從哪裡來、怎麼解析（驗收修正 1-A）。
/// 解析都是純函式；子程序在 `ProviderRunner.listModels`。
public enum ProviderModelList {
    /// 抓清單的逾時。
    public static let timeoutSeconds: Double = 30

    /// Claude Code 沒有列模型的指令（`claude --help` 只說 `--model` 接受別名或完整名稱），用固定的別名。
    public static let claudeAliases = ["fable", "opus", "sonnet", "haiku"].map { ProviderModel(id: $0, name: $0) }

    /// 抓清單的參數；nil＝不用跑子程序（Claude Code 用固定清單）。
    public static func arguments(for kind: ProviderKind) -> [String]? {
        switch kind {
        case .codex: ["debug", "models"]
        case .antigravity: ["models"]
        case .claude: nil
        }
    }

    /// `codex debug models` 的 JSON：只取 `visibility == "list"`（`hide` 是內部用的），照 `priority` 小到大排（沒有的排最後）。
    /// 錯誤：不是 JSON、沒有 `models` 陣列 → nil。
    public static func parseCodex(_ data: Data) -> [ProviderModel]? {
        struct Entry: Decodable {
            var slug: String?
            var display_name: String?
            var visibility: String?
            var priority: Int?
        }
        struct Root: Decodable { var models: [Entry] }
        guard let root = try? JSONDecoder().decode(Root.self, from: data) else { return nil }
        return root.models.enumerated()
            .filter { $0.element.visibility == "list" && !($0.element.slug ?? "").isEmpty }
            .sorted { ($0.element.priority ?? .max, $0.offset) < ($1.element.priority ?? .max, $1.offset) }
            .map { ProviderModel(id: $0.element.slug!, name: $0.element.display_name ?? $0.element.slug!) }
    }

    /// `agy models`：每行 `<id>\t<顯示名>`；沒有 tab 的行（開頭的 `Fetching available models...`、空行）略過。照輸出順序。
    public static func parseAntigravity(_ text: String) -> [ProviderModel] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, !parts[0].isEmpty else { return nil }
            return ProviderModel(id: parts[0], name: parts[1].isEmpty ? parts[0] : parts[1])
        }
    }

    static func parse(_ kind: ProviderKind, stdout: Data) -> Result<[ProviderModel], ProviderError> {
        let models: [ProviderModel]?
        switch kind {
        case .codex: models = parseCodex(stdout)
        case .antigravity: models = parseAntigravity(String(decoding: stdout, as: UTF8.self))
        case .claude: models = claudeAliases
        }
        guard let models else { return .failure(.failed("看不懂模型清單的格式")) }
        return models.isEmpty ? .failure(.failed("清單裡沒有模型")) : .success(models)
    }
}

/// 某一家模型清單目前的狀態。
public enum ProviderModelCatalog: Equatable, Sendable {
    case loading
    case loaded([ProviderModel])
    /// 原因（接在「抓不到模型清單：」後面）。
    case failed(String)
}

/// 模型下拉選單的內容（規則見驗收修正 1-A）。
public enum ProviderModelMenu {
    public struct Option: Equatable, Sendable {
        /// nil＝CLI 預設。
        public var value: String?
        public var title: String
        public init(value: String?, title: String) { self.value = value; self.title = title }
    }

    public static let defaultTitle = "CLI 預設"

    /// 第一項「CLI 預設」，下面是清單。已存的值不在清單裡（以前手填的）照樣列出、標「（不在清單）」，不默默清掉；
    /// 讀取中或抓失敗時只剩「CLI 預設」和已存的值。
    public static func options(catalog: ProviderModelCatalog?, saved: String?) -> [Option] {
        var result = [Option(value: nil, title: defaultTitle)]
        guard case .loaded(let models) = catalog else {
            if let saved { result.append(Option(value: saved, title: saved)) }
            return result
        }
        if let saved, !models.contains(where: { $0.id == saved }) {
            result.append(Option(value: saved, title: "\(saved)（不在清單）"))
        }
        return result + models.map { Option(value: $0.id, title: $0.name) }
    }

    /// 下拉選單上顯示的字：讀取中是「讀取模型清單…」，其他是目前選的那一項。
    public static func title(catalog: ProviderModelCatalog?, saved: String?) -> String {
        if catalog == .loading { return "讀取模型清單…" }
        return options(catalog: catalog, saved: saved).first { $0.value == saved }?.title ?? saved ?? defaultTitle
    }

    /// 選單下方的小字；只有抓失敗時有。
    public static func note(catalog: ProviderModelCatalog?) -> String? {
        if case .failed(let reason) = catalog { return "抓不到模型清單：\(reason)" }
        return nil
    }
}

/// 同一次 app 執行期間記住各家的模型清單；執行檔路徑變了才重抓。
/// 抓失敗的結果不記：下次打開「模型提供者」分類再試一次（登入、網路恢復後不用重開 app；DECISIONS 主控 #20）。
public struct ProviderModelCache: Sendable {
    private var entries: [ProviderKind: (executable: String, catalog: ProviderModelCatalog)] = [:]

    public init() {}

    public func catalog(_ kind: ProviderKind) -> ProviderModelCatalog? { entries[kind]?.catalog }

    /// 要不要開始抓：沒抓過、上次失敗、或路徑變了 → 標成讀取中、回 true；抓過或正在抓同一個路徑 → false。
    public mutating func begin(_ kind: ProviderKind, executable: String) -> Bool {
        if let e = entries[kind], e.executable == executable {
            if case .failed = e.catalog {} else { return false }
        }
        entries[kind] = (executable, .loading)
        return true
    }

    /// 抓完。路徑已經換掉（舊的那次比較晚回來）就不理。
    public mutating func finish(_ kind: ProviderKind, executable: String, _ result: Result<[ProviderModel], ProviderError>) {
        guard entries[kind]?.executable == executable else { return }
        switch result {
        case .success(let models): entries[kind] = (executable, .loaded(models))
        case .failure(let e): entries[kind] = (executable, .failed(e.reason))
        }
    }

    /// 找不到執行檔：清單顯示失敗原因，之後找到了就重抓。
    public mutating func executableMissing(_ kind: ProviderKind) {
        entries[kind] = ("", .failed(ProviderError.notFound.reason))
    }
}
