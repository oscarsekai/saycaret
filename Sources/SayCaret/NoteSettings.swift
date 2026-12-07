import Combine
import Foundation
import SayCaretCore

/// 筆記相關設定（UserDefaults 包裝）。C2 的設定對話框「筆記」「模型提供者」分類直接綁這個。
///
/// 錯誤：UserDefaults 沒有失敗路徑；讀到壞掉的 JSON 就退回預設值。副作用：改任何 `@Published` 屬性都立刻寫 UserDefaults。
@MainActor
final class NoteSettings: ObservableObject {
    private let defaults: UserDefaults

    /// 開會提醒的開關、不提醒的 app、沒理計數（`MeetingReminder.Settings`，決策 11、2.2）。
    @Published var meetingReminder: MeetingReminder.Settings { didSet { saveJSON(meetingReminder, Keys.meeting) } }
    /// 預設匯出資料夾的路徑；nil＝沒設定（匯出時跳存檔視窗，2.8）。
    @Published var exportFolder: String? { didSet { defaults.set(exportFolder, forKey: Keys.exportFolder) } }
    /// 摘要提示詞；沒改過就是 `NotePrompt.defaultSummaryPrompt`。
    @Published var summaryPrompt: String { didSet { defaults.set(summaryPrompt, forKey: Keys.summaryPrompt) } }
    /// 預設提供者；nil＝「無」（決策 12）。
    @Published var defaultProvider: ProviderKind? { didSet { defaults.set(defaultProvider?.rawValue, forKey: Keys.provider) } }
    /// 各家路徑與模型（nil＝預設）。UserDefaults 照舊存成兩份 `rawValue` → 字串的字典（`Keys.paths`、`Keys.models`）。
    @Published private(set) var providers: [ProviderKind: ProviderConfig]
    /// 各家是否確認過「要把逐字稿送給它」（T31）。
    @Published private(set) var confirmed: Set<String>
    /// 這台 Mac 打開過說話者改名框（speakers 第 8 條：第一次才顯示「會記住這個人的聲紋」小字）。
    @Published var speakerRenameHintShown: Bool { didSet { defaults.set(speakerRenameHintShown, forKey: Keys.renameHint) } }

    private enum Keys {
        static let meeting = "note.meetingReminder"
        static let exportFolder = "note.exportFolder"
        static let summaryPrompt = "note.summaryPrompt"
        static let provider = "note.defaultProvider"
        static let paths = "note.providerPaths"
        static let models = "note.providerModels"
        static let confirmed = "note.providerConfirmed"
        static let renameHint = "note.speakerRenameHintShown"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        meetingReminder = Self.loadJSON(MeetingReminder.Settings.self, defaults, Keys.meeting) ?? MeetingReminder.Settings()
        exportFolder = defaults.string(forKey: Keys.exportFolder)
        summaryPrompt = defaults.string(forKey: Keys.summaryPrompt) ?? NotePrompt.defaultSummaryPrompt
        defaultProvider = defaults.string(forKey: Keys.provider).flatMap(ProviderKind.init(rawValue:))
        let paths = defaults.dictionary(forKey: Keys.paths) as? [String: String] ?? [:]
        let models = defaults.dictionary(forKey: Keys.models) as? [String: String] ?? [:]
        providers = Dictionary(uniqueKeysWithValues: ProviderKind.allCases.map {
            ($0, ProviderConfig(kind: $0, path: paths[$0.rawValue], model: models[$0.rawValue]))
        })
        confirmed = Set(defaults.stringArray(forKey: Keys.confirmed) ?? [])
        speakerRenameHintShown = defaults.bool(forKey: Keys.renameHint)
    }

    /// 設定對話框「恢復預設」。
    func resetSummaryPrompt() { summaryPrompt = NotePrompt.defaultSummaryPrompt }

    func config(_ kind: ProviderKind) -> ProviderConfig { providers[kind] ?? ProviderConfig(kind: kind) }

    /// 空白或 nil＝清掉，用預設。
    func setPath(_ kind: ProviderKind, _ path: String?) {
        providers[kind, default: ProviderConfig(kind: kind)].path = Self.nonBlank(path)
        defaults.set(providers.compactMapValues(\.path).mapKeys(\.rawValue), forKey: Keys.paths)
    }

    func setModel(_ kind: ProviderKind, _ model: String?) {
        providers[kind, default: ProviderConfig(kind: kind)].model = Self.nonBlank(model)
        defaults.set(providers.compactMapValues(\.model).mapKeys(\.rawValue), forKey: Keys.models)
    }

    func isConfirmed(_ kind: ProviderKind) -> Bool { confirmed.contains(kind.rawValue) }

    func confirm(_ kind: ProviderKind) {
        confirmed.insert(kind.rawValue)
        defaults.set(Array(confirmed), forKey: Keys.confirmed)
    }

    private static func nonBlank(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    private func saveJSON<T: Encodable>(_ value: T, _ key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }

    private static func loadJSON<T: Decodable>(_ type: T.Type, _ d: UserDefaults, _ key: String) -> T? {
        d.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }
}

private extension Dictionary {
    func mapKeys<K: Hashable>(_ f: (Key) -> K) -> [K: Value] { Dictionary<K, Value>(uniqueKeysWithValues: map { (f($0.key), $0.value) }) }
}
