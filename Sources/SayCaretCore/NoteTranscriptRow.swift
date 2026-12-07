import Foundation

/// 一條灰字（還沒定稿，CONTRACT 2.5）：每軌最多一條，同一軌收到 `segment` 就清掉。
public struct NotePartial: Equatable, Sendable {
    public var startSec: Double
    public var text: String
    public init(startSec: Double, text: String) { self.startSec = startSec; self.text = text }
}

/// 逐字稿分頁的一行：定稿的段，或還在講的灰字。純函式。錯誤：無。副作用：無。
public struct NoteTranscriptRow: Identifiable, Equatable, Sendable {
    /// 定稿段是 `s<索引>`、灰字是 `p-<軌>`，同一次結果裡不重複。
    public let id: String
    public let track: Note.Track
    public let startSec: Double
    public let text: String
    public let isLive: Bool
    /// 定稿段在 `Note.segments` 的索引（點名字開說話者選單用）；灰字是 nil。
    public let segment: Int?
    /// 段前面的標籤（speakers 第 11 條）：「我」、記住的人的名字、「說話者 N」；沒分說話者的、灰字照軌標「我／對方」。
    public let label: String
    /// 用「我」的顏色（第 12 條）；不是「我」的用 `colorIndex` 或「對方」的顏色。
    public let isMe: Bool
    /// 說話者表的顏色序號；「我」、沒分說話者的、灰字是 nil。
    public let colorIndex: Int?

    public init(id: String, track: Note.Track, startSec: Double, text: String, isLive: Bool, segment: Int? = nil,
                label: String? = nil, isMe: Bool? = nil, colorIndex: Int? = nil) {
        self.id = id; self.track = track; self.startSec = startSec; self.text = text; self.isLive = isLive
        self.segment = segment
        self.label = label ?? track.label
        self.isMe = isMe ?? (track == .me)
        self.colorIndex = colorIndex
    }

    /// 定稿段加上每軌最多一條灰字（空字的不顯示），依開始時間排序；同時間的維持原本順序（定稿段在前）。
    /// `hideEcho`：即時版藏起「我」那軌明顯的回音（`LiveEcho`，驗收修正 3-C）；id 照原本的位置編，不因藏起來而變。
    /// 標籤照軌標「我／對方」；要帶說話者用 `rows(note:partials:hideEcho:)`。
    public static func rows(segments: [Note.Segment], partials: [Note.Track: NotePartial],
                            hideEcho: Bool = false) -> [NoteTranscriptRow] {
        build(segments: segments, partials: partials, hideEcho: hideEcho) { s in
            (s.track.label, s.track == .me, nil)
        }
    }

    /// 同上，定稿段的標籤與顏色照這份筆記的說話者表（speakers 第 11、12 條）；沒有說話者表的照軌標。
    public static func rows(note: Note, partials: [Note.Track: NotePartial], hideEcho: Bool = false) -> [NoteTranscriptRow] {
        build(segments: note.segments, partials: partials, hideEcho: hideEcho) { s in
            (note.speakerLabel(s), note.isMe(s), note.speakerColorIndex(s))
        }
    }

    private static func build(segments: [Note.Segment], partials: [Note.Track: NotePartial], hideEcho: Bool,
                              speaker: (Note.Segment) -> (String, Bool, Int?)) -> [NoteTranscriptRow] {
        let hidden = hideEcho ? LiveEcho.hidden(segments) : []
        var rows = segments.enumerated().filter { !hidden.contains($0.offset) }.map { i, s in
            let (label, isMe, color) = speaker(s)
            return NoteTranscriptRow(id: "s\(i)", track: s.track, startSec: s.startSec, text: s.text, isLive: false,
                                     segment: i, label: label, isMe: isMe, colorIndex: color)
        }
        // 字典順序不固定，依軌排過再加，同時間的兩條灰字才有固定順序
        for track in Note.Track.allCases {
            guard let p = partials[track], !p.text.isEmpty else { continue }
            rows.append(NoteTranscriptRow(id: "p-\(track.rawValue)", track: track, startSec: p.startSec, text: p.text,
                                          isLive: true))
        }
        return rows.enumerated().sorted {
            ($0.element.startSec, $0.offset) < ($1.element.startSec, $1.offset)
        }.map(\.element)
    }
}
