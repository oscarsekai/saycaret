import Foundation

/// 一份筆記（CONTRACT 3.1）。存成 `notes/<id>/note.json`，Claude 不開 app 也讀得到。
///
/// 沒有值的欄位也寫出 null（3.1 的範例）；讀取時新欄位缺了就用預設值，舊版 `note.json` 讀得進來。
/// 日期一律 ISO8601 帶時區與毫秒（照 `HistoryEntry`），讀寫用 `NoteCoding`。
public struct Note: Codable, Equatable, Identifiable, Sendable {
    public enum Status: String, Codable, Sendable { case recording, finalizing, done }
    public enum TranscriptSource: String, Codable, Sendable { case live, final }
    public enum Track: String, Codable, Sendable, CaseIterable {
        case me, them
        /// 畫面、Markdown、提示裡的說話者名稱（GLOSSARY：我、對方）。
        public var label: String { self == .me ? "我" : "對方" }
    }
    public enum QAScope: String, Codable, Sendable { case all, last5min }

    public struct Segment: Codable, Equatable, Sendable {
        public var track: Track
        public var startSec: Double
        public var endSec: Double
        public var text: String
        /// 說話者代號（speakers 第 7 條）：「我」是 `me`，其他對到 `Note.speakers` 的 `id`；沒分說話者的是 nil。
        public var speaker: String?
        public init(track: Track, startSec: Double, endSec: Double, text: String, speaker: String? = nil) {
            self.track = track; self.startSec = startSec; self.endSec = endSec; self.text = text; self.speaker = speaker
        }
        enum CodingKeys: String, CodingKey { case track, startSec = "start_sec", endSec = "end_sec", text, speaker }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            track = try c.decode(Track.self, forKey: .track)
            startSec = try c.decode(Double.self, forKey: .startSec)
            endSec = try c.decode(Double.self, forKey: .endSec)
            text = try c.decode(String.self, forKey: .text)
            speaker = try c.decodeIfPresent(String.self, forKey: .speaker)
        }

        /// 舊版筆記沒有 `speaker`：不寫出這個 key，舊檔讀進來再寫回去長得一樣。
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(track, forKey: .track)
            try c.encode(startSec, forKey: .startSec)
            try c.encode(endSec, forKey: .endSec)
            try c.encode(text, forKey: .text)
            try c.encodeIfPresent(speaker, forKey: .speaker)
        }

        public var durationSec: Double { endSec - startSec }
    }

    /// 即時版跳過沒轉的範圍（決策 7），存成 `[start, end]`。
    public struct Gap: Codable, Equatable, Sendable {
        public var startSec: Double
        public var endSec: Double
        public init(startSec: Double, endSec: Double) { self.startSec = startSec; self.endSec = endSec }
        public init(from decoder: Decoder) throws {
            var c = try decoder.unkeyedContainer()
            startSec = try c.decode(Double.self)
            endSec = try c.decode(Double.self)
        }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.unkeyedContainer()
            try c.encode(startSec)
            try c.encode(endSec)
        }
    }

    public struct Audio: Codable, Equatable, Sendable {
        public var me: String?
        public var them: String?
        public init(me: String?, them: String?) { self.me = me; self.them = them }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(me, forKey: .me)
            try c.encode(them, forKey: .them)
        }
        enum CodingKeys: String, CodingKey { case me, them }

        public func fileName(_ track: Track) -> String? { track == .me ? me : them }
    }

    public struct Summary: Codable, Equatable, Sendable {
        public var provider: ProviderKind
        public var model: String?
        public var createdAt: Date
        public var stale: Bool
        public var text: String
        public init(provider: ProviderKind, model: String?, createdAt: Date, stale: Bool = false, text: String) {
            self.provider = provider; self.model = model; self.createdAt = createdAt; self.stale = stale
            self.text = text
        }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(provider, forKey: .provider)
            try c.encode(model, forKey: .model)
            try c.encode(createdAt, forKey: .createdAt)
            try c.encode(stale, forKey: .stale)
            try c.encode(text, forKey: .text)
        }
        enum CodingKeys: String, CodingKey { case provider, model, createdAt = "created_at", stale, text }
    }

    public struct QA: Codable, Equatable, Sendable {
        public var question: String
        public var scope: QAScope
        public var answer: String
        public var provider: ProviderKind
        public var askedAt: Date
        public init(question: String, scope: QAScope, answer: String, provider: ProviderKind, askedAt: Date) {
            self.question = question; self.scope = scope; self.answer = answer; self.provider = provider
            self.askedAt = askedAt
        }
        enum CodingKeys: String, CodingKey { case question, scope, answer, provider, askedAt = "asked_at" }
    }

    public var id: String
    public var title: String
    public var createdAt: Date
    public var endedAt: Date?
    public var durationSec: Double
    public var status: Status
    public var interrupted: Bool
    public var finalizeError: String?
    public var keepAudio: Bool
    public var audio: Audio?
    public var transcriptSource: TranscriptSource
    public var segments: [Segment]
    public var liveSegments: [Segment]
    public var liveGaps: [Gap]
    public var echoDropped: Int
    public var highlights: String
    public var summary: Summary?
    public var summaryError: String?
    public var qa: [QA]
    /// 說話者表（speakers 第 7 條）；nil＝只標「我／對方」（舊筆記、分說話者失敗）。「我」不在表裡。
    public var speakers: [NoteSpeaker]?
    /// 下一位「說話者 N」的 N，與下一個顏色序號（合併掉、改光的不再給，第 5、12 條）。
    public var nextSpeakerNumber: Int
    public var nextColorIndex: Int
    /// 第幾次整理（第一次是 1，每次重新整理成功加 1）；樣本記著它，對得上才算「那段的樣本」（第 6 條）。
    public var finalizeCount: Int
    /// 分說話者失敗的原因、重新整理失敗的原因（第 9、10 條）；沒有錯誤是 nil。
    public var speakerError: String?
    public var refreshError: String?

    public init(id: String, title: String, createdAt: Date, audio: Audio?) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        endedAt = nil
        durationSec = 0
        status = .recording
        interrupted = false
        finalizeError = nil
        keepAudio = false
        self.audio = audio
        transcriptSource = .live
        segments = []
        liveSegments = []
        liveGaps = []
        echoDropped = 0
        highlights = ""
        summary = nil
        summaryError = nil
        qa = []
        speakers = nil
        nextSpeakerNumber = 1
        nextColorIndex = 0
        finalizeCount = 0
        speakerError = nil
        refreshError = nil
    }

    /// 預設標題「筆記 11/26 15:30」（本地時間）。
    public static func defaultTitle(_ date: Date, timeZone: TimeZone = .current) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "M/d HH:mm"
        return "筆記 " + f.string(from: date)
    }

    enum CodingKeys: String, CodingKey {
        case id, title, status, interrupted, audio, segments, highlights, summary, qa
        case createdAt = "created_at", endedAt = "ended_at", durationSec = "duration_sec"
        case finalizeError = "finalize_error", keepAudio = "keep_audio", transcriptSource = "transcript_source"
        case liveSegments = "live_segments", liveGaps = "live_gaps", echoDropped = "echo_dropped"
        case summaryError = "summary_error"
        case speakers, nextSpeakerNumber = "next_speaker_number", nextColorIndex = "next_color_index"
        case finalizeCount = "finalize_count", speakerError = "speaker_error", refreshError = "refresh_error"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        endedAt = try c.decodeIfPresent(Date.self, forKey: .endedAt)
        durationSec = try c.decodeIfPresent(Double.self, forKey: .durationSec) ?? 0
        status = try c.decode(Status.self, forKey: .status)
        interrupted = try c.decodeIfPresent(Bool.self, forKey: .interrupted) ?? false
        finalizeError = try c.decodeIfPresent(String.self, forKey: .finalizeError)
        keepAudio = try c.decodeIfPresent(Bool.self, forKey: .keepAudio) ?? false
        audio = try c.decodeIfPresent(Audio.self, forKey: .audio)
        transcriptSource = try c.decodeIfPresent(TranscriptSource.self, forKey: .transcriptSource) ?? .live
        segments = try c.decodeIfPresent([Segment].self, forKey: .segments) ?? []
        liveSegments = try c.decodeIfPresent([Segment].self, forKey: .liveSegments) ?? []
        liveGaps = try c.decodeIfPresent([Gap].self, forKey: .liveGaps) ?? []
        echoDropped = try c.decodeIfPresent(Int.self, forKey: .echoDropped) ?? 0
        highlights = try c.decodeIfPresent(String.self, forKey: .highlights) ?? ""
        summary = try c.decodeIfPresent(Summary.self, forKey: .summary)
        summaryError = try c.decodeIfPresent(String.self, forKey: .summaryError)
        qa = try c.decodeIfPresent([QA].self, forKey: .qa) ?? []
        speakers = try c.decodeIfPresent([NoteSpeaker].self, forKey: .speakers)
        nextSpeakerNumber = try c.decodeIfPresent(Int.self, forKey: .nextSpeakerNumber) ?? 1
        nextColorIndex = try c.decodeIfPresent(Int.self, forKey: .nextColorIndex) ?? 0
        // 舊筆記整理過一次就算 1（之後重新整理成功才加），沒整理完的是 0
        finalizeCount = try c.decodeIfPresent(Int.self, forKey: .finalizeCount)
            ?? (transcriptSource == .final ? 1 : 0)
        speakerError = try c.decodeIfPresent(String.self, forKey: .speakerError)
        refreshError = try c.decodeIfPresent(String.self, forKey: .refreshError)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(endedAt, forKey: .endedAt)
        try c.encode((durationSec * 100).rounded() / 100, forKey: .durationSec)
        try c.encode(status, forKey: .status)
        try c.encode(interrupted, forKey: .interrupted)
        try c.encode(finalizeError, forKey: .finalizeError)
        try c.encode(keepAudio, forKey: .keepAudio)
        try c.encode(audio, forKey: .audio)
        try c.encode(transcriptSource, forKey: .transcriptSource)
        try c.encode(segments, forKey: .segments)
        try c.encode(liveSegments, forKey: .liveSegments)
        try c.encode(liveGaps, forKey: .liveGaps)
        try c.encode(echoDropped, forKey: .echoDropped)
        try c.encode(highlights, forKey: .highlights)
        try c.encode(summary, forKey: .summary)
        try c.encode(summaryError, forKey: .summaryError)
        try c.encode(qa, forKey: .qa)
        try c.encode(speakers, forKey: .speakers)
        try c.encode(nextSpeakerNumber, forKey: .nextSpeakerNumber)
        try c.encode(nextColorIndex, forKey: .nextColorIndex)
        try c.encode(finalizeCount, forKey: .finalizeCount)
        try c.encode(speakerError, forKey: .speakerError)
        try c.encode(refreshError, forKey: .refreshError)
    }
}

/// `note.json` 的編碼與解碼（日期帶時區與毫秒，讀取時毫秒可有可無）。
public enum NoteCoding {
    private static func formatter(_ tz: TimeZone, fractional: Bool) -> ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = fractional ? [.withInternetDateTime, .withFractionalSeconds] : [.withInternetDateTime]
        f.timeZone = tz
        return f
    }

    public static func encoder(timeZone: TimeZone = .current) -> JSONEncoder {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let f = formatter(timeZone, fractional: true)
        enc.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(f.string(from: date))
        }
        return enc
    }

    public static func decoder() -> JSONDecoder {
        let dec = JSONDecoder()
        let withMs = formatter(.current, fractional: true)
        let plain = formatter(.current, fractional: false)
        dec.dateDecodingStrategy = .custom { decoder in
            let s = try decoder.singleValueContainer().decode(String.self)
            guard let d = withMs.date(from: s) ?? plain.date(from: s) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "日期格式不對：\(s)"))
            }
            return d
        }
        return dec
    }
}

/// 筆記時間字串：不到 1 小時 `mm:ss`，之後 `h:mm:ss`（逐字稿、Markdown、提示共用）。
public enum NoteTime {
    /// 筆記頁清單與筆記視窗的日期：今天「今天 HH:mm」，其他「M/d HH:mm」。
    public static func listDate(_ date: Date, now: Date, calendar: Calendar) -> String {
        let clock = RelativeDay.clock(date, calendar)
        if RelativeDay(date, now: now, calendar) == .today { return "今天 \(clock)" }
        let c = calendar.dateComponents([.month, .day], from: date)
        return "\(c.month!)/\(c.day!) \(clock)"
    }

    public static func format(_ sec: Double) -> String {
        let total = max(0, Int(sec))
        let h = total / 3600, m = total % 3600 / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}
