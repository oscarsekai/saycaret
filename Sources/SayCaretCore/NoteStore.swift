import Foundation

/// 啟動接手時，一份筆記要做的事（CONTRACT 決策 10）。
public enum NoteRecoveryAction: Equatable, Sendable {
    /// `recording`：修好兩個音檔的檔頭、標 `interrupted`、設成 `finalizing`，送 `note_finalize`。
    case repairAndFinalize
    /// `finalizing`：重新送 `note_finalize`。
    case refinalize
    /// 鎖還在（別的 process 正在寫）：跳過，防止兩個 process 同時寫。
    case skipLocked
}

public struct NoteRecoveryItem: Equatable, Sendable {
    public let id: String
    public let action: NoteRecoveryAction
}

/// 啟動接手的純判斷：哪些要修檔頭並整理、哪些要重新整理、哪些鎖還在要跳過。`done` 的不用接手。
public func planNoteRecovery(_ notes: [(note: Note, locked: Bool)]) -> [NoteRecoveryItem] {
    notes.compactMap { n in
        guard n.note.status != .done else { return nil }
        if n.locked { return NoteRecoveryItem(id: n.note.id, action: .skipLocked) }
        return NoteRecoveryItem(id: n.note.id, action: n.note.status == .recording ? .repairAndFinalize : .refinalize)
    }.sorted { $0.id < $1.id }
}

/// 筆記資料夾（決策 9）：`<root>/<id>/` 裡有 `note.json`、`me.wav`、`them.wav`、`.lock`。
///
/// 寫入全部集中在這個 actor：`note.json` 由它獨家寫（先寫暫存檔再改名），錄音中與整理中用 `flock` 鎖住 `.lock`。
/// 寫入時機（決策 9）：內容變動時最多每 `minInterval`（2 秒）寫一次，沒變動也每 `heartbeat`（10 秒）寫一次；
/// 時間從參數進來，由 app 的計時器定期呼叫 `tick(now:)`。
/// 錯誤怎麼表現：`create`、`flush`、`release`、`delete`、`purgeExpiredAudio` 失敗時丟出；`update`／`tick` 寫檔失敗不丟出，
/// 記在那一份的 `writeError(_:)`（原文，給 log；筆記視窗顯示固定中文，音檔照寫，3 表）並在下次 tick 重試。
/// 副作用：建立、改寫、刪除 `root` 底下的檔案。讀取（`load`、`read`、`audioURL`）不經過 actor，任何執行緒都能呼叫。
public actor NoteStore {
    public static let fileName = "note.json"
    public static let lockName = ".lock"
    public static let retention: TimeInterval = 30 * 24 * 3600

    public nonisolated let root: URL
    private let timeZone: TimeZone
    private let minInterval: TimeInterval
    private let heartbeat: TimeInterval

    private struct HeldNote {
        var note: Note
        var lockFD: Int32
        var dirty = false
        var lastWrite: Date
    }
    private var held: [String: HeldNote] = [:]
    private var writeErrors: [String: String] = [:]

    /// 這一份最近一次定期寫 `note.json` 失敗的原因（原文）；寫成功或放掉後是 nil。
    public func writeError(_ id: String) -> String? { writeErrors[id] }

    public init(root: URL, timeZone: TimeZone = .current, minInterval: TimeInterval = 2, heartbeat: TimeInterval = 10) {
        self.root = root
        self.timeZone = timeZone
        self.minInterval = minInterval
        self.heartbeat = heartbeat
    }

    // MARK: - 建立與寫入

    /// 建資料夾、`.lock`（鎖住）、`note.json`（`status: recording`），並由這個 actor 持有這份筆記。
    /// 兩軌哪幾軌建得起來由呼叫端用 `audio` 傳（兩軌都沒有就不要呼叫）。錯誤：建資料夾、鎖、寫檔失敗。
    @discardableResult
    public func create(at date: Date, audio: Note.Audio, now: Date) throws -> Note {
        let id = HistoryEntry.makeID(date, timeZone: timeZone)
        let note = Note(id: id, title: Note.defaultTitle(date, timeZone: timeZone), createdAt: date, audio: audio)
        let dir = folder(id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let fd = Self.lock(dir) else {
            throw CocoaError(.fileLocking, userInfo: [NSFilePathErrorKey: dir.path])
        }
        do {
            try write(note)
        } catch {
            Self.unlock(fd)
            try? FileManager.default.removeItem(at: dir)
            throw error
        }
        held[id] = HeldNote(note: note, lockFD: fd, lastWrite: now)
        return note
    }

    /// 兩軌都建不起來時：放掉鎖、刪掉剛建的資料夾（2.3 表）。
    public func abandon(_ id: String) throws {
        if let o = held.removeValue(forKey: id) { Self.unlock(o.lockFD) }
        writeErrors[id] = nil
        try FileManager.default.removeItem(at: folder(id))
    }

    /// 接手一份已存在的筆記（啟動接手、重新整理逐字稿）：取得鎖、由這個 actor 持有。鎖在別人手上回 nil。
    public func adopt(_ id: String, now: Date) -> Note? {
        if let o = held[id] { return o.note }
        guard let note = read(id), let fd = Self.lock(folder(id)) else { return nil }
        held[id] = HeldNote(note: note, lockFD: fd, lastWrite: now)
        return note
    }

    /// 目前持有的那份（含還沒寫進檔的變動）。
    public func current(_ id: String) -> Note? { held[id]?.note }

    /// 改一份持有中的筆記；到了寫檔時機就立刻寫。沒持有那份就忽略。
    public func update(_ id: String, now: Date, _ mutate: (inout Note) -> Void) {
        guard var o = held[id] else { return }
        let before = o.note
        mutate(&o.note)
        if o.note != before { o.dirty = true }
        held[id] = o
        writeIfDue(id, now: now)
    }

    /// 定期呼叫（app 的計時器，約每秒一次）：該寫的寫。
    public func tick(now: Date) {
        for id in held.keys { writeIfDue(id, now: now) }
    }

    /// 馬上寫（結束、當掉前收尾）。錯誤：寫檔失敗時丟出，同時記進 `writeError(_:)`、標成還沒寫，下次 tick 重試。
    public func flush(_ id: String, now: Date) throws {
        guard var o = held[id] else { return }
        do {
            try write(o.note)
        } catch {
            writeErrors[id] = String(describing: error)
            held[id]?.dirty = true
            throw error
        }
        o.dirty = false
        o.lastWrite = now
        held[id] = o
        writeErrors[id] = nil
    }

    /// 寫完並放掉鎖（錄音結束且整理完成、或 app 結束）。放掉後這份只能讀。
    /// 錯誤：寫檔失敗時丟出、不放鎖（還由這個 actor 持有，內容不丟），呼叫端之後再呼叫一次。
    public func release(_ id: String, now: Date) throws {
        guard held[id] != nil else { return }
        try flush(id, now: now)
        if let o = held.removeValue(forKey: id) { Self.unlock(o.lockFD) }
        writeErrors[id] = nil
    }

    private func writeIfDue(_ id: String, now: Date) {
        guard var o = held[id] else { return }
        let since = now.timeIntervalSince(o.lastWrite)
        guard (o.dirty && since >= minInterval) || since >= heartbeat else { return }
        do {
            try write(o.note)
            o.dirty = false
            o.lastWrite = now
            writeErrors[id] = nil
        } catch {
            writeErrors[id] = String(describing: error)  // 不更新 lastWrite，下次 tick 重試
        }
        held[id] = o
    }

    private func write(_ note: Note) throws {
        let data = try NoteCoding.encoder(timeZone: timeZone).encode(note)
        // .atomic：先寫暫存檔再改名，寫一半當掉也不會留下壞掉的 note.json
        try data.write(to: folder(note.id).appendingPathComponent(Self.fileName), options: .atomic)
    }

    // MARK: - 刪除與保留

    /// 刪整個資料夾。錄音中、整理中的不能刪（2.8），回傳 false；鎖在別人手上也不刪。錯誤：刪檔失敗。
    @discardableResult
    public func delete(_ id: String) throws -> Bool {
        guard let note = held[id]?.note ?? read(id), NoteStatusText.canDelete(note), held[id] == nil else { return false }
        guard let fd = Self.lock(folder(id)) else { return false }
        defer { Self.unlock(fd) }
        try FileManager.default.removeItem(at: folder(id))
        return true
    }

    /// 保留期（2.8、T43）：`now − created_at > 30 天` 且 `keep_audio` 是 false → 刪 `me.wav`、`them.wav`，`audio` 設 null。
    /// 只處理 `done` 的筆記（錄音中、整理中還要用音檔，規格未定，見 DECISIONS-b1）；鎖在別人手上的跳過；
    /// `skipping`（重新整理排隊或進行中的，speakers 第 7 條）也跳過。
    /// 錯誤：刪檔或寫檔失敗時丟出（前面已處理的不復原）。回傳被清掉音檔的筆記 id。
    @discardableResult
    public func purgeExpiredAudio(now: Date, skipping: Set<String> = []) throws -> [String] {
        var purged: [String] = []
        for var note in load() where Self.isAudioExpired(note, now: now) && !skipping.contains(note.id) {
            guard held[note.id] == nil, let fd = Self.lock(folder(note.id)) else { continue }
            defer { Self.unlock(fd) }
            for name in [note.audio?.me, note.audio?.them].compactMap({ $0 }) {
                let url = folder(note.id).appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            }
            note.audio = nil
            try write(note)
            purged.append(note.id)
        }
        return purged
    }

    public static func isAudioExpired(_ note: Note, now: Date) -> Bool {
        note.status == .done && note.audio != nil && !note.keepAudio
            && now.timeIntervalSince(note.createdAt) > retention
    }

    // MARK: - 啟動接手（決策 10）

    /// 掃描全部筆記，給出每份要做什麼（鎖還在的標 `skipLocked`）。
    public func recoveryPlan() -> [NoteRecoveryItem] {
        planNoteRecovery(load().map { note in
            (note, held[note.id] == nil && Self.isLocked(folder(note.id)))
        })
    }

    /// 執行 `repairAndFinalize`／`refinalize` 的檔案面：取得鎖，錄音中的修兩個音檔檔頭、標 `interrupted`、
    /// 設成 `finalizing`，寫檔。回傳接手後的筆記；鎖拿不到回 nil。錯誤：修檔頭或寫檔失敗。
    public func takeOver(_ item: NoteRecoveryItem, now: Date) throws -> Note? {
        guard item.action != .skipLocked, var note = adopt(item.id, now: now) else { return nil }
        if item.action == .repairAndFinalize {
            for name in [note.audio?.me, note.audio?.them].compactMap({ $0 }) {
                let url = folder(note.id).appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: url.path) { try WAVWriter.repairHeader(at: url) }
            }
            note.interrupted = true
            note.status = .finalizing
            held[note.id]?.note = note
            try flush(note.id, now: now)
        }
        return note
    }

    // MARK: - 讀取（不經過 actor）

    public nonisolated func folder(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }

    /// 由新到舊；讀不了的那份略過，不影響其他份（照 `HistoryStore`）。
    public nonisolated func load() -> [Note] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return dirs.compactMap { read($0.lastPathComponent) }.sorted { $0.createdAt > $1.createdAt }
    }

    public nonisolated func read(_ id: String) -> Note? {
        guard let data = try? Data(contentsOf: folder(id).appendingPathComponent(Self.fileName)) else { return nil }
        return try? NoteCoding.decoder().decode(Note.self, from: data)
    }

    /// 音檔還在才回傳（過期刪掉後是 nil，PRD T43「錄音已過期」）。
    public nonisolated func audioURL(_ track: Note.Track, of note: Note) -> URL? {
        guard let name = note.audio?.fileName(track) else { return nil }
        let url = folder(note.id).appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: - flock

    private static func lock(_ dir: URL) -> Int32? {
        let fd = Darwin.open(dir.appendingPathComponent(lockName).path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); return nil }
        return fd
    }

    private static func unlock(_ fd: Int32) {
        flock(fd, LOCK_UN)
        close(fd)
    }

    /// 鎖在別人（另一個 process 或另一個 open file）手上嗎。
    nonisolated static func isLocked(_ dir: URL) -> Bool {
        guard let fd = lock(dir) else { return true }
        unlock(fd)
        return false
    }
}

/// 掃描 `notes/` 找出有變動的筆記（決策 9「監看」：只重讀有變動的那份）。app 用計時器（約每秒）呼叫 `scan`，
/// 不靠檔案系統事件，因為 `note.json` 是在子資料夾裡改名寫入，監看根資料夾收不到。
public struct NoteChangeScanner: Sendable {
    public struct Changes: Equatable, Sendable {
        public var changed: [String] = []
        public var removed: [String] = []
        public var isEmpty: Bool { changed.isEmpty && removed.isEmpty }
    }

    private var seen: [String: Date] = [:]

    public init() {}

    /// 回傳自上次掃描後新增、改變（`note.json` 修改時間）與消失的筆記 id。第一次呼叫時全部算新增。
    public mutating func scan(root: URL) -> Changes {
        var now: [String: Date] = [:]
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for dir in dirs {
            let file = dir.appendingPathComponent(NoteStore.fileName)
            guard let m = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            else { continue }
            now[dir.lastPathComponent] = m
        }
        var changes = Changes()
        changes.changed = now.filter { seen[$0.key] != $0.value }.keys.sorted()
        changes.removed = seen.keys.filter { now[$0] == nil }.sorted()
        seen = now
        return changes
    }
}
