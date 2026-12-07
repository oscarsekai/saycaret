import Foundation

/// 一筆歷史（CONTRACT 3.1）。存成 `history/<id>/entry.json`，Claude 不開 app 也讀得到。
public struct HistoryEntry: Codable, Equatable, Identifiable, Sendable {
    public enum Status: String, Codable, Sendable { case ok, failed }
    public enum Mode: String, Codable, Sendable { case hold, locked, simulate }

    public struct Segment: Codable, Equatable, Sendable {
        public var startSec: Double
        public var endSec: Double
        public var text: String
        public init(startSec: Double, endSec: Double, text: String) {
            self.startSec = startSec; self.endSec = endSec; self.text = text
        }
        enum CodingKeys: String, CodingKey { case startSec = "start_sec", endSec = "end_sec", text }
    }

    public var id: String
    public var createdAt: Date
    public var status: Status
    public var mode: Mode
    public var durationSec: Double
    public var text: String
    public var correctedText: String?
    public var correctedAt: Date?
    public var segments: [Segment]
    public var prompt: String?
    public var vocabWordCount: Int?
    public var vocabTruncated: Bool?
    public var releaseLatencyMs: Int?
    public var workerLatencyMs: Int?
    public var frontApp: String?
    public var pasted: Bool
    public var audio: String?
    public var error: String?
    /// 寫 `created_at` 用的時區（不存檔；讀回來時用目前時區）。
    var timeZone: TimeZone = .current

    public init(createdAt: Date, status: Status, mode: Mode, durationSec: Double, text: String,
                segments: [Segment], prompt: String?, vocabWordCount: Int?, vocabTruncated: Bool?,
                releaseLatencyMs: Int?, workerLatencyMs: Int?, frontApp: String?, pasted: Bool,
                error: String?, timeZone: TimeZone = .current) {
        self.id = HistoryEntry.makeID(createdAt, timeZone: timeZone)
        self.createdAt = createdAt
        self.status = status
        self.mode = mode
        self.durationSec = durationSec
        self.text = text
        self.segments = segments
        self.prompt = prompt
        self.vocabWordCount = vocabWordCount
        self.vocabTruncated = vocabTruncated
        self.releaseLatencyMs = releaseLatencyMs
        self.workerLatencyMs = workerLatencyMs
        self.frontApp = frontApp
        self.pasted = pasted
        self.audio = HistoryStore.audioFileName
        self.error = error
        self.timeZone = timeZone
    }

    /// 清單、複製用的文字：改正過就用改正後的。
    public var displayText: String { correctedText ?? text }

    /// 逾時後晚到的結果（lean-memory 第 16 條）：「失敗」那筆改成成功、文字換成轉出的字，其他欄位（錄音、前景 app、
    /// 沒貼上）照留。不是「失敗」、使用者已改正過、轉出的字去掉空白後是空的 → nil（不動）。
    public func applyingLateFinal(_ final: Transcriber.Final) -> HistoryEntry? {
        guard status == .failed, correctedText == nil, !final.isBlank else { return nil }
        var e = self
        e.status = .ok
        e.error = nil
        e.text = final.text
        e.segments = final.segments
        e.prompt = final.prompt
        e.vocabWordCount = final.vocabWordCount
        e.vocabTruncated = final.vocabTruncated
        e.workerLatencyMs = final.releaseLatencyMs
        return e
    }

    /// 錄音開始的本地時間，`YYYYMMDD-HHMMSS-mmm`。
    public static func makeID(_ date: Date, timeZone: TimeZone = .current) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return f.string(from: date)
    }

    enum CodingKeys: String, CodingKey {
        case id, status, mode, text, segments, prompt, pasted, audio, error
        case createdAt = "created_at", durationSec = "duration_sec", correctedText = "corrected_text"
        case correctedAt = "corrected_at", vocabWordCount = "vocab_word_count", vocabTruncated = "vocab_truncated"
        case releaseLatencyMs = "release_latency_ms", workerLatencyMs = "worker_latency_ms", frontApp = "front_app"
    }

    private static func dateFormatter(_ tz: TimeZone) -> ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = tz
        return f
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let f = Self.dateFormatter(.current)
        func date(_ key: CodingKeys) throws -> Date? {
            guard let s = try c.decodeIfPresent(String.self, forKey: key) else { return nil }
            guard let d = f.date(from: s) else {
                throw DecodingError.dataCorruptedError(forKey: key, in: c, debugDescription: "日期格式不對：\(s)")
            }
            return d
        }
        id = try c.decode(String.self, forKey: .id)
        guard let created = try date(.createdAt) else {
            throw DecodingError.keyNotFound(CodingKeys.createdAt, .init(codingPath: [], debugDescription: "缺 created_at"))
        }
        createdAt = created
        status = try c.decode(Status.self, forKey: .status)
        mode = try c.decode(Mode.self, forKey: .mode)
        durationSec = try c.decode(Double.self, forKey: .durationSec)
        text = try c.decode(String.self, forKey: .text)
        correctedText = try c.decodeIfPresent(String.self, forKey: .correctedText)
        correctedAt = try date(.correctedAt)
        segments = try c.decodeIfPresent([Segment].self, forKey: .segments) ?? []
        prompt = try c.decodeIfPresent(String.self, forKey: .prompt)
        vocabWordCount = try c.decodeIfPresent(Int.self, forKey: .vocabWordCount)
        vocabTruncated = try c.decodeIfPresent(Bool.self, forKey: .vocabTruncated)
        releaseLatencyMs = try c.decodeIfPresent(Int.self, forKey: .releaseLatencyMs)
        workerLatencyMs = try c.decodeIfPresent(Int.self, forKey: .workerLatencyMs)
        frontApp = try c.decodeIfPresent(String.self, forKey: .frontApp)
        pasted = try c.decodeIfPresent(Bool.self, forKey: .pasted) ?? false
        audio = try c.decodeIfPresent(String.self, forKey: .audio)
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }

    /// 沒有值的欄位也寫出 null，讀的人看得到完整欄位（3.1 的範例）。
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        let f = Self.dateFormatter(timeZone)
        try c.encode(id, forKey: .id)
        try c.encode(f.string(from: createdAt), forKey: .createdAt)
        try c.encode(status, forKey: .status)
        try c.encode(mode, forKey: .mode)
        try c.encode((durationSec * 100).rounded() / 100, forKey: .durationSec)
        try c.encode(text, forKey: .text)
        try c.encode(correctedText, forKey: .correctedText)
        try c.encode(correctedAt.map(f.string(from:)), forKey: .correctedAt)
        try c.encode(segments, forKey: .segments)
        try c.encode(prompt, forKey: .prompt)
        try c.encode(vocabWordCount, forKey: .vocabWordCount)
        try c.encode(vocabTruncated, forKey: .vocabTruncated)
        try c.encode(releaseLatencyMs, forKey: .releaseLatencyMs)
        try c.encode(workerLatencyMs, forKey: .workerLatencyMs)
        try c.encode(frontApp, forKey: .frontApp)
        try c.encode(pasted, forKey: .pasted)
        try c.encode(audio, forKey: .audio)
        try c.encode(error, forKey: .error)
    }
}

/// 歷史資料夾：一筆一個子資料夾（決策 15）。只做檔案讀寫，時間從參數進來。
public struct HistoryStore: Sendable {
    public static let audioFileName = "audio.wav"
    static let entryFileName = "entry.json"
    public static let retention: TimeInterval = 30 * 24 * 3600

    public let root: URL

    public init(root: URL) { self.root = root }

    /// 寫入 `audio.wav`（16kHz 單聲道 16-bit）與 `entry.json`，回傳 `entry.json` 的路徑。
    /// 錯誤：建資料夾或寫檔失敗時丟出。
    @discardableResult
    public func save(_ entry: HistoryEntry, pcm16: Data) throws -> URL {
        let dir = root.appendingPathComponent(entry.id, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try WAV.encode(pcm16: pcm16).write(to: dir.appendingPathComponent(Self.audioFileName), options: .atomic)
        return try write(entry)
    }

    /// 由新到舊；讀不了的那筆略過，不影響其他筆。
    public func load() -> [HistoryEntry] {
        // 資料夾還不存在＝還沒有任何紀錄；個別讀不了的那筆略過（決策 15：一筆壞掉也不影響其他筆）
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return dirs.compactMap { read($0.appendingPathComponent(Self.entryFileName)) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    /// 改正文字：`corrected_text` 寫新文字，`text` 保留原本的轉錄。回傳改完、等同重讀 `entry.json` 的那一筆。
    /// 錯誤：那筆讀不了或寫檔失敗時丟出。副作用：改寫 `entry.json`。
    @discardableResult
    public func correct(id: String, text: String, at date: Date) throws -> HistoryEntry {
        let url = entryURL(id)
        guard var entry = read(url) else { throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path]) }
        entry.correctedText = text
        entry.correctedAt = date
        try write(entry)
        return try readBack(entry)
    }

    /// 晚到的結果補寫那一筆（`HistoryEntry.applyingLateFinal`）；那筆不用改時回 nil、不寫檔。以檔案裡的為準，
    /// 使用者剛改正過也看得到。錯誤：那筆讀不了或寫檔失敗時丟出。副作用：改寫 `entry.json`。
    public func applyLateFinal(id: String, final: Transcriber.Final) throws -> HistoryEntry? {
        let url = entryURL(id)
        guard let entry = read(url) else { throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path]) }
        guard let updated = entry.applyingLateFinal(final) else { return nil }
        try write(updated)
        return try readBack(updated)
    }

    /// 這一筆寫進 `entry.json` 再讀回來會是的樣子（日期只到毫秒、時長四捨五入到 0.01、時區用目前的）；不碰磁碟。
    /// 歷史清單（`HistoryList`）靠它讓「寫完直接更新那一筆」跟整批重讀的結果相同（lean-memory 第 8 條）。
    /// 錯誤：編碼或解碼失敗時丟出。
    func readBack(_ entry: HistoryEntry) throws -> HistoryEntry {
        try JSONDecoder().decode(HistoryEntry.self, from: Self.encoded(entry))
    }

    /// 超過 30 天、沒改正過的那筆音檔過期（CONTRACT 2.6）。
    public static func isAudioExpired(_ entry: HistoryEntry, now: Date) -> Bool {
        entry.audio != nil && entry.correctedText == nil && now.timeIntervalSince(entry.createdAt) > retention
    }

    /// 刪掉過期的音檔，文字保留，`audio` 設成 null。`entries` 給了就只看這些筆（歷史清單用，不重讀資料夾），沒給就整批讀。
    /// 每處理完一筆就呼叫 `onPurged`（傳改完的那一筆），中途出錯時前面已處理的呼叫端也拿得到。
    /// 錯誤：刪檔或寫檔失敗時丟出（前面已處理的不復原）。副作用：刪 `audio.wav`、改寫 `entry.json`。
    public func purgeExpiredAudio(now: Date, in entries: [HistoryEntry]? = nil,
                                  onPurged: (HistoryEntry) -> Void = { _ in }) throws {
        for var entry in entries ?? load() where Self.isAudioExpired(entry, now: now) {
            let dir = root.appendingPathComponent(entry.id)
            let audio = dir.appendingPathComponent(Self.audioFileName)
            if FileManager.default.fileExists(atPath: audio.path) {
                try FileManager.default.removeItem(at: audio)
            }
            entry.audio = nil
            try write(entry)
            onPurged(entry)
        }
    }

    public func audioURL(for entry: HistoryEntry) -> URL? {
        guard let url = audioPath(for: entry) else { return nil }
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 錄音檔該在的位置，不檢查檔案在不在（檢查由歷史清單在背景做、記起來）。
    func audioPath(for entry: HistoryEntry) -> URL? {
        entry.audio.map { root.appendingPathComponent(entry.id).appendingPathComponent($0) }
    }

    private func entryURL(_ id: String) -> URL {
        root.appendingPathComponent(id).appendingPathComponent(Self.entryFileName)
    }

    private func read(_ url: URL) -> HistoryEntry? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(HistoryEntry.self, from: data)
    }

    private static func encoded(_ entry: HistoryEntry) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try enc.encode(entry)
    }

    @discardableResult
    private func write(_ entry: HistoryEntry) throws -> URL {
        let url = entryURL(entry.id)
        // .atomic：先寫暫存檔再改名，寫一半當掉也不會留下壞掉的 entry.json
        try Self.encoded(entry).write(to: url, options: .atomic)
        return url
    }
}

public enum WAV {
    public static let sampleRate = 16000

    /// 16kHz 單聲道 16-bit PCM 的秒數。
    public static func duration(ofPCM16 bytes: Int) -> Double { Double(bytes) / Double(sampleRate * 2) }

    public static func encode(pcm16: Data, sampleRate: Int = sampleRate) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + pcm16.count))
        d.append(contentsOf: Array("WAVEfmt ".utf8)); u32(16); u16(1); u16(1)
        u32(UInt32(sampleRate)); u32(UInt32(sampleRate * 2)); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(UInt32(pcm16.count))
        d.append(pcm16)
        return d
    }
}
