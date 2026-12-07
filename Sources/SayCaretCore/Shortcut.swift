import Foundation

/// 一顆實體按鍵，用 macOS 虛擬 keycode 表示。修飾鍵左右是不同的 keycode（CONTRACT 2.10）。
public struct Key: Hashable, Codable, Sendable, Comparable {
    public let code: UInt16
    public init(_ code: UInt16) { self.code = code }
    public static func key(_ code: UInt16) -> Key { Key(code) }
    public static func < (a: Key, b: Key) -> Bool { a.code < b.code }

    public static let fn = Key(63)
    public static let leftCommand = Key(55), rightCommand = Key(54)
    public static let leftShift = Key(56), rightShift = Key(60)
    public static let leftOption = Key(58), rightOption = Key(61)
    public static let leftControl = Key(59), rightControl = Key(62)
    public static let space = Key(49), escape = Key(53), tab = Key(48)
    public static let upArrow = Key(126), downArrow = Key(125), leftArrow = Key(123), rightArrow = Key(124)
    public static let q = Key(12), w = Key(13), a = Key(0), m = Key(46)
    public static let digit3 = Key(20), digit4 = Key(21), digit5 = Key(23)

    public enum Family: Hashable, Sendable { case fn, command, option, control, shift }

    public var family: Family? {
        switch self {
        case .fn: .fn
        case .leftCommand, .rightCommand: .command
        case .leftOption, .rightOption: .option
        case .leftControl, .rightControl: .control
        case .leftShift, .rightShift: .shift
        default: nil
        }
    }

    public var isModifier: Bool { family != nil }
    var isRightSide: Bool { [.rightCommand, .rightOption, .rightControl, .rightShift].contains(self) }

    /// 顯示用名稱；沒寫左右的指左邊。
    public var displayName: String {
        let symbol: String? = switch family {
        case .fn: "Fn"
        case .command: "⌘"
        case .option: "⌥"
        case .control: "⌃"
        case .shift: "⇧"
        case nil: nil
        }
        if let symbol { return isRightSide ? "右 \(symbol)" : symbol }
        return Key.regularNames[code] ?? "鍵 \(code)"
    }

    private static let regularNames: [UInt16: String] = {
        var names: [UInt16: String] = [
            49: "Space", 53: "Esc", 48: "Tab", 36: "Return", 51: "Delete", 117: "⌦",
            126: "↑", 125: "↓", 123: "←", 124: "→", 115: "Home", 119: "End", 116: "PageUp", 121: "PageDown",
            122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9",
            109: "F10", 103: "F11", 111: "F12", 50: "`", 27: "-", 24: "=", 33: "[", 30: "]", 42: "\\",
            41: ";", 39: "'", 43: ",", 47: ".", 44: "/",
        ]
        let letters: [(UInt16, String)] = [
            (0, "A"), (11, "B"), (8, "C"), (2, "D"), (14, "E"), (3, "F"), (5, "G"), (4, "H"), (34, "I"),
            (38, "J"), (40, "K"), (37, "L"), (46, "M"), (45, "N"), (31, "O"), (35, "P"), (12, "Q"), (15, "R"),
            (1, "S"), (17, "T"), (32, "U"), (9, "V"), (13, "W"), (7, "X"), (16, "Y"), (6, "Z"),
            (29, "0"), (18, "1"), (19, "2"), (20, "3"), (21, "4"), (23, "5"), (22, "6"), (26, "7"), (28, "8"), (25, "9"),
        ]
        for (c, n) in letters { names[c] = n }
        return names
    }()
}

/// 1–3 顆鍵的集合。
public struct Shortcut: Hashable, Codable, Sendable, ExpressibleByArrayLiteral {
    public let keys: Set<Key>
    public init(_ keys: Set<Key>) { self.keys = keys }
    public init(arrayLiteral elements: Key...) { keys = Set(elements) }

    var hasRegularKey: Bool { keys.contains { !$0.isModifier } }

    /// 設定裡的鍵帽，一顆鍵一個：Fn、⌘、⇧、⌥、⌃，最後是一般鍵（ui-design 設計稿「右 ⌘」「右 ⇧」的順序）。
    public var keycapNames: [String] {
        let order: [Key.Family] = [.fn, .command, .shift, .option, .control]
        let mods = keys.filter(\.isModifier).sorted { order.firstIndex(of: $0.family!)! < order.firstIndex(of: $1.family!)! }
        return (mods + keys.filter { !$0.isModifier }.sorted()).map(\.displayName)
    }

    /// 例：「Fn」「右 ⌥」「⌃⌥」「Fn＋Space」。
    public var displayName: String {
        let order: [Key.Family] = [.control, .option, .shift, .command]
        let fn = keys.contains(.fn) ? ["Fn"] : []
        let mods = keys.filter { $0.isModifier && $0 != .fn }
            .sorted { order.firstIndex(of: $0.family!)! < order.firstIndex(of: $1.family!)! }
            .map(\.displayName)
        let regular = keys.filter { !$0.isModifier }.sorted().map(\.displayName)
        let anyRight = mods.contains { $0.hasPrefix("右") }
        // 修飾鍵習慣連著寫（⌃⌥、⌘Q）；有「右 ⌥」這種帶字的就全部用＋分開，免得看不清楚
        if anyRight || mods.isEmpty {
            return (fn + mods + regular).joined(separator: "＋")
        }
        let modGroup = mods.joined() + regular.joined(separator: "＋")
        return (fn + [modGroup]).joined(separator: "＋")
    }
}

extension Shortcut {
    /// 筆記快捷鍵的預設：⌥＋M（CONTRACT 決策 13）。
    public static let defaultNote: Shortcut = [.leftOption, .m]
}

/// 三組快捷鍵：按住講話、鎖定錄音、開始／結束筆記。
///
/// `note` 是 nil＝「未設定」：只會出現在讀到的設定就已經跟另外兩組衝突時（決策 13），`noteUnsetReason` 是設定對話框那一列要顯示的原因。
/// 使用者不能自己把它清成未設定；未設定時改另外兩組不跟它比對。
/// Codable：舊的 JSON 沒有 `note` 欄位時讀成預設 ⌥M（再檢查衝突）；未設定時不寫出 `note`，下次讀入會再檢查一次。
public struct ShortcutSettings: Codable, Equatable, Sendable {
    public var hold: Shortcut
    public var lock: Shortcut
    public private(set) var note: Shortcut?
    public private(set) var noteUnsetReason: String?

    /// `note` 跟 hold／lock 衝突（或本身不合規則）時，改成未設定並記下原因，不丟錯。
    public init(hold: Shortcut, lock: Shortcut, note: Shortcut = .defaultNote) {
        self.hold = hold
        self.lock = lock
        let draft = ShortcutSettings(hold: hold, lock: lock, unchecked: note)
        if let error = draft.validate(note.keys, as: .note) {
            self.note = nil
            noteUnsetReason = error.message
        } else {
            self.note = note
            noteUnsetReason = nil
        }
    }

    private init(hold: Shortcut, lock: Shortcut, unchecked note: Shortcut?) {
        self.hold = hold
        self.lock = lock
        self.note = note
        noteUnsetReason = nil
    }

    public static let defaults = ShortcutSettings(hold: [.fn], lock: [.fn, .space])

    private enum CodingKeys: String, CodingKey { case hold, lock, note }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(hold: try c.decode(Shortcut.self, forKey: .hold), lock: try c.decode(Shortcut.self, forKey: .lock),
                  note: try c.decodeIfPresent(Shortcut.self, forKey: .note) ?? .defaultNote)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(hold, forKey: .hold)
        try c.encode(lock, forKey: .lock)
        try c.encodeIfPresent(note, forKey: .note)
    }

    /// 顯示筆記鍵名的地方用；未設定是 nil，那些地方要拿掉鍵名（PRD What Changes）。
    public var noteKeyName: String? { note?.displayName }

    /// 筆記錄音中三組都不能編輯（T5）；「編輯」鍵反灰，那一區顯示這句。
    public static let lockedWhileRecordingMessage = "筆記錄音中不能改快捷鍵"

    func shortcut(for role: ShortcutRole) -> Shortcut? {
        switch role {
        case .hold: hold
        case .lock: lock
        case .note: note
        }
    }

    /// 檢查把 `keys` 設成 `role` 這一組行不行：先是單組規則，再跟另外兩組比（未設定的那組不比）。
    /// 回傳第一個不過的規則；通過是 nil。
    public func validate(_ keys: Set<Key>, as role: ShortcutRole) -> ShortcutError? {
        if let e = validateSingle(keys, as: role) { return e }
        let others = ShortcutRole.allCases.filter { $0 != role }.compactMap { r in shortcut(for: r).map { (r, $0) } }
        // 決策 13 的表，由上往下：完全相同 → 筆記跟按住講話或鎖定錄音共用任何鍵；
        // 按住講話與鎖定錄音之間照 saycaret-mvp 2.10 原樣（訊息不帶組名）
        for (r, other) in others where keys == other.keys {
            return role == .note || r == .note ? .usedBy(r) : .alreadyUsed
        }
        if role != .note, let e = validateHoldLock(keys, as: role, other: shortcut(for: role == .hold ? .lock : .hold)!) {
            return e
        }
        let mine = sideless(keys)
        for (r, other) in others where role == .note ? r != .note : r == .note {
            if !mine.isDisjoint(with: sideless(other.keys)) { return .sharesKey(with: r) }
        }
        return nil
    }

    /// 驗證後換成新的鍵；不過就回傳錯誤，原設定不變。成功時筆記快捷鍵的「未設定」原因照舊（不能自己清掉）。
    public func applying(_ keys: Set<Key>, to role: ShortcutRole) -> Result<ShortcutSettings, ShortcutError> {
        if let e = validate(keys, as: role) { return .failure(e) }
        var s = self
        switch role {
        case .hold: s.hold = Shortcut(keys)
        case .lock: s.lock = Shortcut(keys)
        case .note:
            s.note = Shortcut(keys)
            s.noteUnsetReason = nil
        }
        return .success(s)
    }
}

public enum ShortcutRole: CaseIterable, Sendable {
    case hold, lock, note

    /// 設定對話框那一列的名稱，也是錯誤訊息裡的「{另一組}」。
    public var title: String {
        switch self {
        case .hold: "按住講話"
        case .lock: "鎖定錄音"
        case .note: "開始／結束筆記"
        }
    }
}

public enum ShortcutError: Error, Equatable, Sendable {
    case tooManyKeys, needsModifier, bothSides, notAllowed, alreadyUsed, partialOverlap
    /// 筆記快捷鍵至少要有一個非修飾鍵。
    case needsRegularKey
    /// 涉及筆記快捷鍵時跟另一組完全相同；帶另一組（決策 13）。
    case usedBy(ShortcutRole)
    /// 筆記快捷鍵跟按住講話或鎖定錄音共用了鍵（不分左右）；帶另一組。
    case sharesKey(with: ShortcutRole)

    public var message: String {
        switch self {
        case .tooManyKeys: "最多 3 個鍵"
        case .needsModifier: "快捷鍵要包含修飾鍵"
        case .bothSides: "不能同時用同一個鍵的左右兩顆"
        case .notAllowed: "這個快捷鍵不允許"
        case .alreadyUsed: "這個快捷鍵已被使用"
        case .partialOverlap: "兩組快捷鍵不能部分重疊"
        case .needsRegularKey: "筆記快捷鍵要包含一般鍵（例如 M）"
        case .usedBy(let role): "已被「\(role.title)」使用"
        case .sharesKey(let role): "跟「\(role.title)」共用了鍵"
        }
    }
}

/// 照 CONTRACT 2.10 的順序檢查，回傳第一個不過的規則；通過回傳 nil。只管按住講話與鎖定錄音兩組；
/// 三組一起比對用 `ShortcutSettings.validate(_:as:)`。
public func validateShortcut(_ keys: Set<Key>, as role: ShortcutRole, other: Shortcut) -> ShortcutError? {
    precondition(role != .note, "筆記快捷鍵要用 ShortcutSettings.validate")
    return validateSingle(keys, as: role) ?? validateHoldLock(keys, as: role, other: other)
}

/// 單組規則 1–4（最多 3 鍵、要有修飾鍵、不能左右同鍵、黑名單）；筆記另加「至少一個非修飾鍵」。
private func validateSingle(_ keys: Set<Key>, as role: ShortcutRole) -> ShortcutError? {
    if keys.count > 3 { return .tooManyKeys }
    if !keys.contains(where: \.isModifier) { return .needsModifier }
    let families = keys.compactMap(\.family)
    if Set(families).count != families.count { return .bothSides }
    if blockedCombos.contains(sideless(keys)) { return .notAllowed }
    if role == .note && !keys.contains(where: { !$0.isModifier }) { return .needsRegularKey }
    return nil
}

/// 按住講話與鎖定錄音之間的規則（規則 5、6），saycaret-mvp 原樣。
private func validateHoldLock(_ keys: Set<Key>, as role: ShortcutRole, other: Shortcut) -> ShortcutError? {
    if keys == other.keys { return .alreadyUsed }
    let (hold, lock) = role == .hold ? (keys, other.keys) : (other.keys, keys)
    // 「有沒有重疊」修飾鍵不分左右（CONTRACT 例子：按住講話右 ⌥、鎖定錄音左 ⌥＋Space 算部分重疊），
    // 「鎖定錄音整組包含按住講話」分左右，跟實際按鍵比對一致
    if !sideless(hold).isDisjoint(with: sideless(lock)) && !hold.isStrictSubset(of: lock) { return .partialOverlap }
    return nil
}

enum SidelessKey: Hashable { case modifier(Key.Family), regular(UInt16) }

func sideless(_ keys: Set<Key>) -> Set<SidelessKey> {
    Set(keys.map { k in k.family.map(SidelessKey.modifier) ?? .regular(k.code) })
}

/// 系統或常用快捷鍵，錄成 SayCaret 的快捷鍵會蓋掉它們；比對時修飾鍵不分左右。
private let blockedCombos: Set<Set<SidelessKey>> = [
    [.modifier(.command), .regular(Key.q.code)],
    [.modifier(.command), .regular(Key.w.code)],
    [.modifier(.command), .regular(Key.tab.code)],
    [.modifier(.command), .regular(Key.space.code)],
    [.modifier(.control), .regular(Key.space.code)],
    [.modifier(.command), .modifier(.shift), .regular(Key.digit3.code)],
    [.modifier(.command), .modifier(.shift), .regular(Key.digit4.code)],
    [.modifier(.command), .modifier(.shift), .regular(Key.digit5.code)],
]

/// 錄新快捷鍵：記下同時按著的鍵的聯集，全部放開時交出結果（CONTRACT 2.10「錄新快捷鍵」）。
public struct ShortcutRecorder: Sendable {
    public enum Outcome: Equatable, Sendable {
        case captured(Set<Key>)
        case cancelled  // 單獨按 Esc
    }

    private var pressed: Set<Key> = []
    private var union: Set<Key> = []

    public init() {}

    public mutating func handle(_ event: KeyEvent) -> Outcome? {
        switch event {
        case .down(let key, _):
            pressed.insert(key)
            union.insert(key)
            return nil
        case .up(let key):
            guard pressed.remove(key) != nil, pressed.isEmpty else { return nil }
            defer { union = [] }
            return union == [.escape] ? .cancelled : .captured(union)
        case .otherInput:
            return nil
        }
    }
}
