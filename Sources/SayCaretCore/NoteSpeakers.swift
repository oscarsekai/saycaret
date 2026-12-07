import Foundation

/// 筆記說話者表的一列（speakers 第 7 條）：代號 → 顯示名字、對應的記住的人、顏色序號。「我」不在表裡。
public struct NoteSpeaker: Codable, Equatable, Sendable, Identifiable {
    /// 代號（`s1`、`s2`…），段的 `speaker` 對到這裡。
    public var id: String
    /// 使用者取的名字或記住的人的名字；nil＝沒名字，顯示「說話者 N」。
    public var name: String?
    /// 「說話者 N」的 N；有名字的是 nil（N 只編給沒名字的群，第 5 條）。
    public var number: Int?
    /// 對應的記住的人；對應的人在設定被刪掉時，照第 6 條當成沒對應。
    public var personID: String?
    /// 顏色序號（第 12 條）：改名不換，合併後用目標的。
    public var colorIndex: Int

    public init(id: String, name: String?, number: Int?, personID: String?, colorIndex: Int) {
        self.id = id; self.name = name; self.number = number; self.personID = personID; self.colorIndex = colorIndex
    }

    public var displayName: String { name ?? "說話者 \(number ?? 0)" }

    enum CodingKeys: String, CodingKey { case id, name, number, personID = "person_id", colorIndex = "color" }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(number, forKey: .number)
        try c.encode(personID, forKey: .personID)
        try c.encode(colorIndex, forKey: .colorIndex)
    }
}

/// 「我」在段裡的代號。
public let meSpeakerID = "me"

extension Note {
    /// 有說話者表的筆記（整理時分好人）；沒有的只標「我／對方」，點名字不開選單（第 10 條）。
    public var hasSpeakerTable: Bool { speakers != nil }

    public func speaker(_ id: String) -> NoteSpeaker? { speakers?.first { $0.id == id } }

    /// 一段前面的標籤（第 11 條）：「我」、記住的人的名字、「說話者 N」；沒分說話者的照軌標「我／對方」。
    public func speakerLabel(_ segment: Segment) -> String {
        guard hasSpeakerTable, let code = segment.speaker else { return segment.track.label }
        if code == meSpeakerID { return Track.me.label }
        return speaker(code)?.displayName ?? segment.track.label
    }

    /// 這段的說話者顏色序號；「我」與沒分說話者的是 nil（「我」沿用現有的顏色，第 12 條）。
    public func speakerColorIndex(_ segment: Segment) -> Int? {
        guard hasSpeakerTable, let code = segment.speaker, code != meSpeakerID else { return nil }
        return speaker(code)?.colorIndex
    }

    /// 這段標的是不是「我」（有說話者表時看代號，沒有就看軌）。
    public func isMe(_ segment: Segment) -> Bool {
        guard hasSpeakerTable, let code = segment.speaker else { return segment.track == .me }
        return code == meSpeakerID
    }
}

/// 名字的比對與檢查（第 6 條）。純函式。
public enum SpeakerName {
    /// 比對用：前後空白去掉、全形英數字當半形、英文不分大小寫。
    public static func key(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let half = trimmed.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? trimmed
        return half.lowercased()
    }

    public static func same(_ a: String, _ b: String) -> Bool { key(a) == key(b) }

    /// 擋下的原因（固定中文）；可以用回 nil。保留的名字：「我」「對方」、「說話者」加數字（有沒有空格都算）。
    public static func problem(_ name: String) -> String? {
        let k = key(name)
        if k.isEmpty { return "名字不能是空的" }
        if k == "我" || k == "對方" { return "這是保留的名字" }
        if k.hasPrefix("說話者") {
            let rest = k.dropFirst(3).trimmingCharacters(in: .whitespaces)
            if !rest.isEmpty && rest.allSatisfy({ $0.isASCII && $0.isNumber }) { return "這是保留的名字" }
        }
        return nil
    }
}

/// 整理完成時建出說話者表（第 5、7、12 條）。純函式。
public enum NoteSpeakerTable {
    public struct Group: Equatable, Sendable {
        public var id: String
        public var personID: String?
        public init(id: String, personID: String?) { self.id = id; self.personID = personID }
    }

    public struct Built: Equatable, Sendable {
        public var speakers: [NoteSpeaker]
        public var nextSpeakerNumber: Int
        public var nextColorIndex: Int
        /// 這份筆記認出、而且還在清單上的人（寫回時把「最後出現」往後改）。
        public var recognized: [String]
    }

    /// `groups` 依第一次開口排（轉錄程序給的順序，跟段的時間再核一次）。認出的人用目前的名字；
    /// 已經被刪掉的人（整理期間在設定刪掉）改標「說話者 N」。編號只給沒名字的群，依第一次開口排。
    public static func build(groups: [Group], segments: [Note.Segment], people: [KnownPerson]) -> Built {
        let first = Dictionary(segments.enumerated().compactMap { i, s in s.speaker.map { ($0, i) } },
                               uniquingKeysWith: min)
        let ordered = groups.enumerated().sorted {
            (first[$0.element.id] ?? Int.max, $0.offset) < (first[$1.element.id] ?? Int.max, $1.offset)
        }.map(\.element).filter { first[$0.id] != nil }
        var out: [NoteSpeaker] = []
        var number = 1
        var recognized: [String] = []
        for (k, g) in ordered.enumerated() {
            if let pid = g.personID, let person = people.first(where: { $0.id == pid }) {
                out.append(NoteSpeaker(id: g.id, name: person.name, number: nil, personID: pid, colorIndex: k))
                recognized.append(pid)
            } else {
                out.append(NoteSpeaker(id: g.id, name: nil, number: number, personID: nil, colorIndex: k))
                number += 1
            }
        }
        return Built(speakers: out, nextSpeakerNumber: number, nextColorIndex: ordered.count, recognized: recognized)
    }
}
