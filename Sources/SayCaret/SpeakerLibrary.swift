import Combine
import Foundation
import SayCaretCore

/// 「我」的聲紋與記住的人（speakers 第 1、5、7、8 條）：`speakers/` 兩個檔的唯一寫入者，也負責聽寫取樣與歷史補算。
///
/// 聲紋計算全部交給轉錄程序（`Transcriber.sampleVoice`／`computeMeProfile`），結果從 `handle(_:)` 回來。
/// 錯誤怎麼表現：取樣或重算「我」的聲紋算不出 → `me.failures` 計數，連 3 次設定顯示原因；寫檔失敗 → `saveError`（設定「說話者」區顯示），
/// 原文寫 AppLog；壞檔 → `SpeakerStore` 改名留著、設定顯示提示。副作用：讀寫 `speakers/`、送訊息給轉錄程序。
/// 所有方法在主執行緒呼叫。
@MainActor
final class SpeakerLibrary: ObservableObject {
    @Published private(set) var me: MeVoice
    @Published private(set) var people: KnownPeople
    /// `speakers/` 寫不進去（固定中文）；下次寫成功清掉。
    @Published private(set) var saveError: String?

    private let store: SpeakerStore
    private let transcriber: Transcriber
    private var pending: [String: Pending] = [:]
    private var backfillQueue: [HistoryEntry] = []
    private var profileRequest = 0
    private let history: HistoryList

    private enum Pending {
        case dictation(HistoryEntry)
        case backfill(HistoryEntry)
    }

    init(root: URL, transcriber: Transcriber, history: HistoryList, now: Date = Date()) {
        store = SpeakerStore(root: root)
        self.transcriber = transcriber
        self.history = history
        me = store.loadMe(now: now)
        people = store.loadPeople(now: now)
    }

    /// 模擬模式：`speakers/` 放在 `<筆記資料夾>.speakers`，不碰使用者的聲紋；轉錄程序的聲紋回覆也接上。
    static func simulation(notesDir: URL, transcriber: Transcriber) -> SpeakerLibrary {
        let lib = SpeakerLibrary(root: notesDir.appendingPathExtension("speakers"), transcriber: transcriber,
                                 history: HistoryList(store: HistoryStore(root: notesDir.appendingPathExtension("history"))))
        transcriber.onSpeaker = { [weak lib] e in DispatchQueue.main.async { MainActor.assumeIsolated { lib?.handle(e) } } }
        return lib
    }

    // MARK: 整理逐字稿要的資料（第 7 條）

    /// 送出這一刻的「我」與記住的人。
    func finalizeInput() -> FinalizeSpeakers { FinalizeSpeakers(me: me, people: people.people) }

    /// 這份筆記認出的人：「最後出現」改成錄音日期（只會往後改）；整理期間被刪掉的人不更新（第 7 條）。
    func markSeen(_ ids: [String], at date: Date) {
        guard !ids.isEmpty else { return }
        var p = people
        for id in ids { if let i = p.people.firstIndex(where: { $0.id == id }) { p.people[i].seen(at: date) } }
        savePeople(p)
    }

    /// 改名、合併、改段之後（`SpeakerEditor` 的結果）：記住的人與「我」的樣本集一起存；「我」的樣本變了就重算。
    func apply(people newPeople: [KnownPerson], meSamples: [VoiceSample]) {
        if newPeople != people.people {
            var p = people
            p.people = newPeople
            savePeople(p)
        }
        if meSamples != me.samples {
            var m = me
            m.samples = meSamples
            saveMe(m)
            recomputeProfile()
        }
    }

    // MARK: 聽寫取樣與補算（第 1 條）

    /// 一次聽寫存進歷史之後：送去算聲紋。只取有錄音的成功聽寫；有聲音不足 1 秒由轉錄程序跳過。
    func dictationSaved(_ entry: HistoryEntry) {
        guard entry.status == .ok, let url = history.audioURL(for: entry.id) else { return }
        let id = "vs-\(entry.id)"
        pending[id] = .dictation(entry)
        transcriber.sampleVoice(id: id, path: url)
    }

    /// 啟動時接著補算歷史錄音：30 天內還有錄音的聽寫、由舊到新、從上次做到的下一筆開始，一次送一筆。
    /// 補算做完、或「刪除我的聲紋」之後不再補。`before`：只補這個時間以前的（之後的由 `dictationSaved` 取樣）。
    /// 用歷史清單的資料（lean-memory 第 8 條），清單還沒讀完就等它讀完再開始。
    func startBackfill(before: Date) {
        guard !me.backfillDone else { return }
        history.whenLoaded { [weak self] snapshot in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.beginBackfill(snapshot, before: before) } }
        }
    }

    private func beginBackfill(_ snapshot: HistoryList.Snapshot, before: Date) {
        guard !me.backfillDone else { return }
        let cutoff = before.addingTimeInterval(-HistoryStore.retention)
        backfillQueue = snapshot.entries
            .filter { $0.status == .ok && $0.createdAt < before && $0.createdAt > cutoff && snapshot.withAudio.contains($0.id) }
            .filter { me.backfillAfter == nil || $0.id > me.backfillAfter! }
            .sorted { $0.id < $1.id }
        sendNextBackfill()
    }

    private func sendNextBackfill() {
        guard !me.backfillDone, !pending.values.contains(where: { if case .backfill = $0 { true } else { false } }) else { return }
        guard !backfillQueue.isEmpty else {
            var m = me
            m.backfillDone = true
            saveMe(m)
            return
        }
        let entry = backfillQueue.removeFirst()
        guard let url = history.audioURL(for: entry.id) else { return sendNextBackfill() }
        let id = "bf-\(entry.id)"
        pending[id] = .backfill(entry)
        transcriber.sampleVoice(id: id, path: url)
    }

    /// `Transcriber.onSpeaker` 轉進來。
    func handle(_ event: Transcriber.SpeakerEvent) {
        switch event {
        case .voiceSample(let id, let voiceprint, let voicedSec, let skipped, let error):
            guard let p = pending.removeValue(forKey: id) else { return }
            let entry: HistoryEntry
            let backfill: Bool
            switch p {
            case .dictation(let e): entry = e; backfill = false
            case .backfill(let e): entry = e; backfill = true
            }
            // 補算進行中按了「刪除我的聲紋」：之後回來的補算結果丟掉
            if backfill && me.backfillDone { return }
            var m = me
            if !skipped { m.recordAttempt(failure: error) }
            if let error {
                AppLog.write("聽寫 \(entry.id) 取不到聲紋：\(error)")
                if backfill {
                    // 聲紋模型不在時補算不往前走，下次啟動再試
                    saveMe(m)
                    backfillQueue = []
                    return
                }
            } else if let voiceprint, !skipped {
                m.samples = VoiceSample.adding(
                    VoiceSample(voiceprint: voiceprint, voicedSec: voicedSec, recordedAt: entry.createdAt,
                                source: .dictation(entry.id)),
                    to: m.samples, limit: MeVoice.sampleLimit)
            }
            if backfill { m.backfillAfter = entry.id }
            let changed = m.samples != me.samples
            saveMe(m)
            if changed { recomputeProfile() }
            if backfill { sendNextBackfill() }
        case .meProfile(let id, let profile):
            guard id == "me-\(profileRequest)" else { return }  // 只用最後一次要求的結果
            var m = me
            m.profileComputed(profile)
            saveMe(m)
        case .meProfileFailed(let id, let reason, let detail):
            AppLog.write("「我」的聲紋重算失敗（\(id)）：\(detail)")
            guard id == "me-\(profileRequest)" else { return }
            // 學習狀態留在上一次算好的；跟取樣失敗合併計數，連 3 次設定顯示原因（DECISIONS 41）
            var m = me
            m.profileFailed(reason)
            saveMe(m)
        }
    }

    private func recomputeProfile() {
        profileRequest += 1
        transcriber.computeMeProfile(id: "me-\(profileRequest)", samples: me.samples)
    }

    // MARK: 設定（第 8 條）

    /// 「刪除我的聲紋」：樣本集清空、狀態回到還在學，歷史錄音不再補算（補算中按也立刻停）。
    func deleteMe() {
        var m = me
        m.reset()
        backfillQueue = []
        profileRequest += 1  // 還在路上的重算結果作廢
        saveMe(m)
    }

    /// 設定裡改名；回傳擋下的原因（固定中文）。
    func renamePerson(_ id: String, to name: String) -> String? {
        var p = people
        if let problem = p.rename(id, to: name) { return problem }
        savePeople(p)
        return nil
    }

    func deletePerson(_ id: String) {
        var p = people
        p.remove(id)
        savePeople(p)
    }

    /// 壞檔提示按「知道了」。
    func dismissBrokenNotices() {
        if me.brokenNotice { var m = me; m.brokenNotice = false; saveMe(m) }
        if people.brokenNotice { var p = people; p.brokenNotice = false; savePeople(p) }
    }

    // MARK: 寫檔

    private func saveMe(_ m: MeVoice) {
        me = m
        do {
            try store.save(m)
            saveError = nil
        } catch {
            AppLog.write("speakers/me.json 寫入失敗：\(error)")
            saveError = "聲紋資料存不進去，下次變動時會再試"
        }
    }

    private func savePeople(_ p: KnownPeople) {
        people = p
        do {
            try store.save(p)
            saveError = nil
        } catch {
            AppLog.write("speakers/people.json 寫入失敗：\(error)")
            saveError = "聲紋資料存不進去，下次變動時會再試"
        }
    }
}
