import Foundation

/// 一筆聲紋樣本（speakers 第 1、5、6 條）：聲紋數字、有聲音的秒數、錄音時間、來自哪裡。不含錄音。
public struct VoiceSample: Codable, Equatable, Sendable {
    public enum Source: Codable, Equatable, Sendable {
        /// 一次聽寫（歷史的 id）。
        case dictation(String)
        /// 筆記的一段：哪份筆記、第幾次整理、時間範圍（第 6 條「那段的樣本」）。
        case note(noteID: String, finalizeCount: Int, startSec: Double, endSec: Double)

        enum CodingKeys: String, CodingKey {
            case kind, id, noteID = "note_id", finalizeCount = "finalize_count", startSec = "start_sec", endSec = "end_sec"
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            if try c.decode(String.self, forKey: .kind) == "dictation" {
                self = .dictation(try c.decode(String.self, forKey: .id))
            } else {
                self = .note(noteID: try c.decode(String.self, forKey: .noteID),
                             finalizeCount: try c.decode(Int.self, forKey: .finalizeCount),
                             startSec: try c.decode(Double.self, forKey: .startSec),
                             endSec: try c.decode(Double.self, forKey: .endSec))
            }
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .dictation(let id):
                try c.encode("dictation", forKey: .kind)
                try c.encode(id, forKey: .id)
            case .note(let noteID, let count, let start, let end):
                try c.encode("note", forKey: .kind)
                try c.encode(noteID, forKey: .noteID)
                try c.encode(count, forKey: .finalizeCount)
                try c.encode(start, forKey: .startSec)
                try c.encode(end, forKey: .endSec)
            }
        }
    }

    public var voiceprint: [Float]
    public var voicedSec: Double
    public var recordedAt: Date
    public var source: Source

    public init(voiceprint: [Float], voicedSec: Double, recordedAt: Date, source: Source) {
        self.voiceprint = voiceprint; self.voicedSec = voicedSec; self.recordedAt = recordedAt; self.source = source
    }

    enum CodingKeys: String, CodingKey { case voiceprint, voicedSec = "voiced_sec", recordedAt = "recorded_at", source }

    /// 加一筆，超過上限就淘汰錄音時間最早的（第 1、5 條：「我」200 筆、記住的人 50 筆）。同一來源已在就不重複加。
    public static func adding(_ sample: VoiceSample, to samples: [VoiceSample], limit: Int) -> [VoiceSample] {
        guard !samples.contains(where: { $0.source == sample.source }) else { return samples }
        var out = samples + [sample]
        while out.count > limit {
            let oldest = out.indices.min { out[$0].recordedAt < out[$1].recordedAt }!
            out.remove(at: oldest)
        }
        return out
    }
}

/// 「我」的學習狀態（第 1 條）：前三種由轉錄程序算，存在 `MeVoice.profile`。
public struct MeProfile: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable { case learning, ambiguous, learned }
    public var voiceprint: [Float]?
    public var state: State
    public var largestSec: Double
    public var totalSec: Double
    public var largestCount: Int

    public init(voiceprint: [Float]?, state: State, largestSec: Double, totalSec: Double, largestCount: Int) {
        self.voiceprint = voiceprint; self.state = state; self.largestSec = largestSec; self.totalSec = totalSec
        self.largestCount = largestCount
    }

    enum CodingKeys: String, CodingKey {
        case voiceprint, state, largestSec = "largest_sec", totalSec = "total_sec", largestCount = "largest_count"
    }
}

/// `speakers/me.json`：「我」的樣本集、算好的聲紋與學習狀態、取樣失敗次數、歷史錄音補算的進度。
public struct MeVoice: Codable, Equatable, Sendable {
    public static let sampleLimit = 200
    public static let failureLimit = 3

    public var samples: [VoiceSample] = []
    /// 轉錄程序最近一次算出的結果；樣本集變了之後、新結果回來前是舊的。nil＝還沒算過。
    public var profile: MeProfile?
    /// 連續幾次取樣或重算「我」的聲紋算不出來（第 1 條第四種狀態、DECISIONS 41）與最近一次的原因。
    public var failures = 0
    public var lastFailure: String?
    /// 歷史錄音補算（第 1 條）：做完或被「刪除我的聲紋」停掉就是 true；`backfillAfter` 是做到的那筆聽寫 id。
    public var backfillDone = false
    public var backfillAfter: String?
    /// 這個檔是壞檔重來的：設定「說話者」區顯示提示，直到按「知道了」（第 7 條）。
    public var brokenNotice = false

    public init() {}

    enum CodingKeys: String, CodingKey {
        case samples, profile, failures, lastFailure = "last_failure", backfillDone = "backfill_done"
        case backfillAfter = "backfill_after", brokenNotice = "broken_notice"
    }

    /// 整理逐字稿用的「我」的聲紋：只有「已學好」、而且不是「學不起來」時才有（第 1 條最後一點、第 3 條）。
    public var learnedVoiceprint: [Float]? {
        guard failures < Self.failureLimit, let p = profile, p.state == .learned else { return nil }
        return p.voiceprint
    }

    /// 設定裡「我的聲紋」那一行（第 1 條四種狀態）。
    public var statusText: String {
        if failures >= Self.failureLimit { return "沒辦法學你的聲音：\(lastFailure ?? "算不出聲紋")" }
        guard let p = profile, !samples.isEmpty else { return "還在學：再聽寫約 60 秒" }
        switch p.state {
        case .learning:
            let remain = max(0, 60 - p.largestSec)
            return "還在學：再聽寫約 \(Int((remain / 10).rounded(.up)) * 10) 秒"
        case .ambiguous: return "還分不出你的聲音：這台 Mac 有不只一個人在聽寫"
        case .learned: return "已學好（用了 \(p.largestCount) 段錄音）"
        }
    }

    /// 一次取樣的結果（第 1 條第四種狀態的計數）：成功歸零；算不出加 1；不足 1 秒有聲音不算也不中斷。
    public mutating func recordAttempt(failure: String?) {
        if let failure {
            failures += 1
            lastFailure = failure
        } else {
            failures = 0
            lastFailure = nil
        }
    }

    /// 重算「我」的聲紋成功：換上新結果，失敗次數歸零（DECISIONS 41：跟取樣失敗合併計數）。
    public mutating func profileComputed(_ p: MeProfile) {
        profile = p
        recordAttempt(failure: nil)
    }

    /// 重算「我」的聲紋失敗：上一次算好的結果留著，失敗次數加 1（跟取樣失敗合併，連 3 次設定顯示原因）。
    public mutating func profileFailed(_ reason: String) { recordAttempt(failure: reason) }

    /// 「刪除我的聲紋」（第 8 條）：樣本集清空、狀態回到還在學，歷史錄音不再補算。
    public mutating func reset() {
        samples = []
        profile = nil
        failures = 0
        lastFailure = nil
        backfillDone = true
    }
}

/// 一位記住的人（第 5 條）。
public struct KnownPerson: Codable, Equatable, Sendable, Identifiable {
    public static let sampleLimit = 50

    public var id: String
    public var name: String
    public var samples: [VoiceSample]
    /// 最後出現：認出或取名那份筆記的錄音日期，只會往後改。
    public var lastSeen: Date

    public init(id: String, name: String, samples: [VoiceSample], lastSeen: Date) {
        self.id = id; self.name = name; self.samples = samples; self.lastSeen = lastSeen
    }

    enum CodingKeys: String, CodingKey { case id, name, samples, lastSeen = "last_seen" }

    public mutating func seen(at date: Date) { if date > lastSeen { lastSeen = date } }
}

/// `speakers/people.json`。
public struct KnownPeople: Codable, Equatable, Sendable {
    public var people: [KnownPerson] = []
    public var brokenNotice = false

    public init(people: [KnownPerson] = []) { self.people = people }

    enum CodingKeys: String, CodingKey { case people, brokenNotice = "broken_notice" }

    /// 設定裡改名（第 8 條）：空的、保留的名字照第 6 條擋下；跟另一位記住的人同名（照名字比對）擋下。回傳擋下的原因。
    public mutating func rename(_ id: String, to name: String) -> String? {
        if let problem = SpeakerName.problem(name) { return problem }
        if people.contains(where: { $0.id != id && SpeakerName.same($0.name, name) }) { return "已經有叫這個名字的人" }
        guard let i = people.firstIndex(where: { $0.id == id }) else { return nil }
        people[i].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return nil
    }

    public mutating func remove(_ id: String) { people.removeAll { $0.id == id } }
}

/// `~/Library/Application Support/SayCaret/speakers/` 的兩個檔（第 7 條）。只由 app 寫；原子寫入。
///
/// 錯誤怎麼表現：讀不到或解不開（壞檔）的那個改名留著（加 `.broken-<時間>`）、只重新開始那一個，新的那個帶 `brokenNotice`；
/// 檔案不存在＝還沒有資料，不算壞。寫入失敗丟出。副作用：讀寫、改名 `root` 底下的檔。時間從參數進來。
public struct SpeakerStore: Sendable {
    public static let meFile = "me.json"
    public static let peopleFile = "people.json"

    public let root: URL

    public init(root: URL) { self.root = root }

    public func loadMe(now: Date) -> MeVoice { load(Self.meFile, now: now) { var m = MeVoice(); m.brokenNotice = true; return m } ?? MeVoice() }

    public func loadPeople(now: Date) -> KnownPeople {
        load(Self.peopleFile, now: now) { var p = KnownPeople(); p.brokenNotice = true; return p } ?? KnownPeople()
    }

    public func save(_ me: MeVoice) throws { try write(me, Self.meFile) }
    public func save(_ people: KnownPeople) throws { try write(people, Self.peopleFile) }

    /// 讀不到就把壞檔改名、回傳 `fresh()`（並寫出新檔）；檔案不存在回 nil。
    private func load<T: Decodable & Encodable>(_ name: String, now: Date, fresh: () -> T) -> T? {
        let url = root.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        // 檔案在但讀不到（權限、IO）也算壞檔：當成「沒有資料」的話，下次存檔會把原本的樣本蓋掉
        if let data = try? Data(contentsOf: url), let value = try? NoteCoding.decoder().decode(T.self, from: data) {
            return value
        }
        let stamp = HistoryEntry.makeID(now)
        try? FileManager.default.moveItem(at: url, to: root.appendingPathComponent("\(name).broken-\(stamp)"))
        let value = fresh()
        try? write(value, name)
        return value
    }

    private func write<T: Encodable>(_ value: T, _ name: String) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let enc = NoteCoding.encoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]  // 聲紋數字很多，不排版
        try enc.encode(value).write(to: root.appendingPathComponent(name), options: .atomic)
    }
}
