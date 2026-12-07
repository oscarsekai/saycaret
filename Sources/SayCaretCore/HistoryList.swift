import Foundation

/// 歷史清單（lean-memory 第 8 條）：排好序的歷史加上「錄音在不在」，只有啟動時整批讀一次，
/// 之後 app 自己的寫入（存一筆、改正、30 天到期刪音檔）寫完就直接更新那一筆，不重讀其他筆。
///
/// app 以外的程式改歷史資料夾，下次啟動才看得到。可在任何執行緒呼叫（內部上鎖）；讀檔、檢查錄音檔
/// 都在呼叫的執行緒做，所以 app 端要把 `loadAll`、`correct`、`purgeExpiredAudio` 丟到背景。
/// 錯誤：寫入類的方法在寫檔失敗時丟出，清單維持原樣（到期刪音檔中途出錯時，已處理的那幾筆已更新）。
/// 讀不了的那筆在整批讀時略過（跟 `HistoryStore.load()` 一樣）。
public final class HistoryList: @unchecked Sendable {
    public struct Snapshot: Equatable, Sendable {
        /// 由新到舊。
        public let entries: [HistoryEntry]
        /// 錄音檔還在的紀錄 id。
        public let withAudio: Set<String>
    }

    let store: HistoryStore
    private let lock = NSLock()
    private var entries: [HistoryEntry] = []
    private var withAudio: Set<String> = []
    private var loaded = false
    private var waiters: [@Sendable (Snapshot) -> Void] = []

    public init(store: HistoryStore) { self.store = store }

    public var snapshot: Snapshot { lock.withLock { makeSnapshot() } }

    public var isLoaded: Bool { lock.withLock { loaded } }

    /// 整批讀歷史資料夾並檢查每筆的錄音檔，合併進清單：同一筆以清單裡的為準（整批讀的期間 app 可能已存了新的或改正了）。
    /// 副作用：讀檔；讀完後叫醒 `whenLoaded` 在等的人。
    @discardableResult
    public func loadAll() -> Snapshot {
        let disk = store.load().map { ($0, store.audioURL(for: $0) != nil) }
        let (snap, ready) = lock.withLock { () -> (Snapshot, [@Sendable (Snapshot) -> Void]) in
            let known = Set(entries.map(\.id))
            for (entry, hasAudio) in disk where !known.contains(entry.id) { put(entry, hasAudio: hasAudio) }
            loaded = true
            defer { waiters = [] }
            return (makeSnapshot(), waiters)
        }
        for body in ready { body(snap) }
        return snap
    }

    /// 清單讀完才呼叫 `body`（已經讀完就馬上呼叫），在讀完的那個執行緒上。說話者補算聲紋用，免得自己再整批讀。
    public func whenLoaded(_ body: @escaping @Sendable (Snapshot) -> Void) {
        let ready = lock.withLock { () -> Snapshot? in
            if loaded { return makeSnapshot() }
            waiters.append(body)
            return nil
        }
        if let ready { body(ready) }
    }

    /// 存一筆新聽寫（音檔與 `entry.json`），清單多那一筆；內容照寫進檔再讀回來的樣子。
    /// 錯誤：建資料夾或寫檔失敗時丟出。副作用：寫檔。
    @discardableResult
    public func save(_ entry: HistoryEntry, pcm16: Data) throws -> Snapshot {
        try store.save(entry, pcm16: pcm16)
        let stored = try store.readBack(entry)
        return lock.withLock {
            put(stored, hasAudio: stored.audio != nil)
            return makeSnapshot()
        }
    }

    /// 改正一筆，只更新清單裡那一筆（錄音在不在維持原樣）。
    /// 錯誤：那筆讀不了或寫檔失敗時丟出。副作用：改寫 `entry.json`。
    @discardableResult
    public func correct(id: String, text: String, at date: Date) throws -> Snapshot {
        replace(try store.correct(id: id, text: text, at: date))
        return snapshot
    }

    /// 逾時後晚到的結果補寫那一筆（lean-memory 第 16 條），只更新清單裡那一筆；不用改（改正過、文字空的）回 nil。
    /// 錯誤：那筆讀不了或寫檔失敗時丟出。副作用：改寫 `entry.json`。
    @discardableResult
    public func applyLateFinal(id: String, final: Transcriber.Final) throws -> HistoryEntry? {
        guard let updated = try store.applyLateFinal(id: id, final: final) else { return nil }
        replace(updated)
        return updated
    }

    /// 30 天到期刪音檔：只看清單裡到期的那幾筆，逐筆刪完就更新那一筆。清單還沒讀完時先整批讀。
    /// 錯誤：刪檔或寫檔失敗時丟出；已處理的那幾筆清單已更新，之後讀 `snapshot` 就是現況。副作用：刪 `audio.wav`、改寫 `entry.json`。
    @discardableResult
    public func purgeExpiredAudio(now: Date) throws -> Snapshot {
        if !isLoaded { loadAll() }
        try store.purgeExpiredAudio(now: now, in: snapshot.entries) { purged in
            lock.withLock { put(purged, hasAudio: false) }
        }
        return snapshot
    }

    /// 錄音檔的位置；清單記著沒有就回 nil，不碰磁碟。
    public func audioURL(for id: String) -> URL? {
        let entry = lock.withLock { withAudio.contains(id) ? entries.first { $0.id == id } : nil }
        return entry.flatMap { store.audioPath(for: $0) }
    }

    /// 改寫過的那一筆放回清單，錄音在不在沿用清單記的；清單裡還沒有這一筆（整批讀還沒回來）時才去檢查錄音檔。
    private func replace(_ updated: HistoryEntry) {
        let known: Bool? = lock.withLock { entries.contains { $0.id == updated.id } ? withAudio.contains(updated.id) : nil }
        let hasAudio = known ?? (store.audioURL(for: updated) != nil)
        lock.withLock { put(updated, hasAudio: hasAudio) }
    }

    // 以下兩個呼叫時都已持有鎖。
    private func makeSnapshot() -> Snapshot { Snapshot(entries: entries, withAudio: withAudio) }

    /// 換掉或插入一筆，維持由新到舊。
    private func put(_ entry: HistoryEntry, hasAudio: Bool) {
        if let i = entries.firstIndex(where: { $0.id == entry.id }) {
            entries[i] = entry
        } else {
            entries.insert(entry, at: entries.firstIndex { $0.createdAt < entry.createdAt } ?? entries.count)
        }
        if hasAudio { withAudio.insert(entry.id) } else { withAudio.remove(entry.id) }
    }
}
