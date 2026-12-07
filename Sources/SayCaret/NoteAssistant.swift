import Foundation
import SayCaretCore

/// 摘要與問答（2.7）、重新整理逐字稿與改說話者（speakers 第 6、9 條）、提供者狀態（T38）。`NoteController` 的延伸：組提示、呼叫提供者子程序、寫回 `note.json`。
///
/// 錯誤怎麼表現：摘要失敗寫進 `note.json` 的 `summary_error`（`ProviderError.reason`，畫面接在「摘要失敗：」後面）；
/// 問答失敗放 `NoteLiveState.askError`（同樣是原因，畫面接在「回答失敗：」後面，`qa` 沒有錯誤欄位）；
/// 被取消（刪筆記、結束 app）不算錯誤，什麼都不寫。
/// 副作用：啟動提供者子程序（同一份筆記一次一個，後來的排隊，決策 12）。送出前一定先確認過（T31），確認狀態在 `NoteSettings`。
extension NoteController {
    private enum ProviderPick {
        case use(ProviderKind)
        case stop(ProviderGate)
    }

    /// 摘要與問答共用的關卡：沒有指定也沒有預設 → 不送；這家還沒確認過 → 不送、讓畫面跳確認（T31、T41）。
    private func pickProvider(_ requested: ProviderKind?) -> ProviderPick {
        guard let kind = requested ?? settings.defaultProvider else { return .stop(.noProvider) }
        guard settings.isConfirmed(kind) else { return .stop(.needsConfirmation(kind)) }
        return .use(kind)
    }

    /// 背景跑一次提供者，結果回主執行緒交給 `done`；被取消（刪筆記、結束 app）或引擎已經不在就不呼叫。
    private func runProvider(_ kind: ProviderKind, prompt: String, segments: [Note.Segment], noteID: String,
                             done: @escaping @MainActor (NoteController, Result<String, ProviderError>) -> Void)
        -> Task<Void, Never> {
        let config = settings.config(kind)
        let chars = NotePrompt.transcriptCharCount(segments)
        let runner = provider
        return Task { @MainActor [weak self] in
            let result = await runner.run(config, prompt: prompt, transcriptChars: chars, noteID: noteID)
            guard let self, !Task.isCancelled else { return }
            done(self, result)
        }
    }

    // MARK: 摘要

    /// 產生（或重新產生）摘要。`provider` nil＝用預設提供者。
    @discardableResult
    func generateSummary(noteID: String, provider kind: ProviderKind? = nil) -> ProviderGate {
        guard let note = note(noteID) else { return .unavailable("找不到這份筆記") }
        guard note.status == .done else { return .unavailable("錄音或整理還沒結束") }
        guard !note.segments.isEmpty else { return .unavailable("逐字稿是空的") }
        switch pickProvider(kind) {
        case .stop(let gate): return gate
        case .use(let kind):
            startSummary(note, kind)
            return .started
        }
    }

    /// 整理完成後的自動產生：預設提供者不是「無」、而且那一家確認過（T30、T51）；其他情況摘要分頁顯示按鈕。
    func autoSummarize(noteID: String) {
        guard case .use(let kind) = pickProvider(nil), let note = note(noteID),
              note.summary == nil, !note.segments.isEmpty, summaryTasks[noteID] == nil else { return }
        startSummary(note, kind)
    }

    private func startSummary(_ note: Note, _ kind: ProviderKind) {
        let id = note.id
        guard summaryTasks[id] == nil else { return }  // 已經在產生
        let model = settings.config(kind).model
        let prompt = NotePrompt.summary(prompt: settings.summaryPrompt, highlights: note.highlights, segments: note.segments,
                                        speakers: SpeakerLabeling(note))
        updateLive(id) { $0.summarizing = true }
        summaryTasks[id] = runProvider(kind, prompt: prompt, segments: note.segments, noteID: id) { engine, result in
            engine.summaryTasks[id] = nil
            engine.updateLive(id) { $0.summarizing = false }
            switch result {
            case .success(let text):
                engine.commit(id) {
                    $0.summary = Note.Summary(provider: kind, model: model, createdAt: Date(), stale: false, text: text)
                    $0.summaryError = nil
                }
            case .failure(let e):
                engine.commit(id) { $0.summaryError = e.reason }
            }
        }
    }

    // MARK: 問答

    /// 問答。`scope == .last5min` 時問題用 `NotePrompt.missedButtonQuestion`（「我漏聽了什麼？」鍵）。
    @discardableResult
    func ask(noteID: String, question: String, scope: Note.QAScope) -> ProviderGate {
        guard let note = note(noteID) else { return .unavailable("找不到這份筆記") }
        let q = scope == .last5min ? NotePrompt.missedButtonQuestion : question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return .unavailable("問題是空的") }
        let kind: ProviderKind
        switch pickProvider(nil) {
        case .stop(let gate): return gate
        case .use(let k): kind = k
        }
        let id = noteID
        // 錄音中只用已定稿的段（不含灰字）；時間點是目前錄音秒數，錄完是筆記長度
        let nowSec = recording?.id == id ? timelineSec : note.durationSec
        let prompt = NotePrompt.question(q, scope: scope, nowSec: nowSec, highlights: note.highlights,
                                         segments: note.segments, previous: note.qa, speakers: SpeakerLabeling(note))
        updateLive(id) { $0.asking = true; $0.askError = nil }
        let token = UUID()
        askTasks[id, default: [:]][token] = runProvider(kind, prompt: prompt, segments: note.segments, noteID: id) { engine, result in
            engine.askTasks[id]?[token] = nil
            if engine.askTasks[id]?.isEmpty ?? true { engine.updateLive(id) { $0.asking = false } }
            switch result {
            case .success(let text):
                engine.commit(id) {
                    $0.qa.append(Note.QA(question: q, scope: scope, answer: text, provider: kind, askedAt: Date()))
                }
            case .failure(let e):
                engine.updateLive(id) { $0.askError = e.reason }
            }
        }
        return .started
    }

    /// 使用者在 T31 的確認框按「送出」。
    func confirmProvider(_ kind: ProviderKind) { settings.confirm(kind) }

    /// 取消這份筆記進行中的摘要或問答（刪除前呼叫；`delete` 也會自己呼叫）。取消會終止子程序群組。
    func cancelProvider(noteID: String) {
        summaryTasks.removeValue(forKey: noteID)?.cancel()
        for (_, t) in askTasks.removeValue(forKey: noteID) ?? [:] { t.cancel() }
        updateLive(noteID) { $0.summarizing = false; $0.asking = false }
    }

    // MARK: 重新整理逐字稿（speakers 第 9 條）

    /// 這份筆記整理中（含重新整理排隊與進行中）或錄音中：不開說話者選單、不能重新整理。
    func isBusy(_ id: String) -> Bool {
        recording?.id == id || note(id).map { $0.status != .done } ?? true || live(id).refreshing
    }

    /// 「重新整理逐字稿」不能按的原因；可以按回 nil。
    func refreshDisabledReason(noteID id: String) -> String? {
        let audio = note(id).map { n in Note.Track.allCases.contains { store.audioURL($0, of: n) != nil } } ?? false
        return NoteRefresh.disabledReason(audioExists: audio, busy: isBusy(id), anyRecording: isRecording,
                                          recordingThis: recording?.id == id)
    }

    /// 重新整理逐字稿：跟一般整理走同一個排隊；原本的逐字稿照常顯示，完整成功（含分說話者）才換掉。
    /// 不改 `note.json` 的狀態、不拿鎖：中途結束 app 下次打開照舊是原本的逐字稿（不自動重跑），排隊中也能刪除。
    func refresh(noteID id: String) {
        guard refreshDisabledReason(noteID: id) == nil, let note = note(id) else { return }
        let tracks: [(track: Note.Track, url: URL)] = Note.Track.allCases.compactMap { t in
            store.audioURL(t, of: note).map { (t, $0) }
        }
        phases.queued(id)
        updateLive(id) { $0.refreshing = true; $0.phase = .queued; $0.actionError = nil }
        transcriber.finalizeNote(id, tracks: tracks, speakers: speakers.finalizeInput())
    }

    func finishRefresh(noteID id: String, segments: [Note.Segment], echoDropped: Int, speakers result: SpeakerFinalizeResult?) {
        enqueue { [self] in
            guard live(id).refreshing else { return }  // 已刪除：結果丟掉
            updateLive(id) { $0.refreshing = false; $0.phase = .queued }
            guard let cur = store.read(id) else {
                // 錯誤不吞：note.json 讀不到時不能卡在「重新整理中」，結果丟掉並在筆記上顯示
                AppLog.write("筆記 \(id) 重新整理完成，但 note.json 讀不到，結果沒寫回")
                updateLive(id) { $0.actionError = "這份筆記讀不到或正在別處寫入，剛才的修改沒有存到" }
                return
            }
            let out = NoteFinalizeApply.refreshed(cur, segments: segments, echoDropped: echoDropped, speakers: result,
                                                  people: speakers.people.people)
            var backup: NoteVoiceprints.Backup?
            if let v = out.voiceprints {
                do {
                    backup = try v.replace(folder: store.folder(id))
                } catch {
                    AppLog.write("筆記 \(id) 重新整理後的每段聲紋檔寫不進去：\(error)")
                    await mutateNow(id) { $0 = NoteFinalizeApply.refreshFailed($0, reason: "聲紋檔寫不進去") }
                    return
                }
            }
            let next = out.note
            guard await mutateNow(id, { $0 = next }) else {
                // 第 9 條「失敗時兩個檔都保持原本的」：note.json 沒換成功，聲紋檔也放回原本的（mutateNow 已顯示 actionError）
                do { try backup?.restore() } catch { AppLog.write("筆記 \(id) 的每段聲紋檔放不回原本的：\(error)") }
                return
            }
            speakers.markSeen(out.recognized, at: cur.createdAt)
        }
    }

    func finishRefreshFailed(noteID id: String, reason: String) {
        enqueue { [self] in
            guard live(id).refreshing else { return }
            updateLive(id) { $0.refreshing = false; $0.phase = .queued }
            await mutateNow(id) { $0 = NoteFinalizeApply.refreshFailed($0, reason: reason) }
        }
    }

    // MARK: 改說話者（speakers 第 6 條）

    func speakerMenu(noteID: String, segment: Int) -> SpeakerMenu? {
        guard let n = note(noteID) else { return nil }
        return SpeakerMenu.make(note: n, segment: segment, busy: isBusy(noteID))
    }

    /// 這份筆記的每段聲紋讀得到嗎（讀不到時改名框下方寫「改名不會記住這個人」，第 7 條）。
    func voiceprintsReadable(noteID: String) -> Bool {
        guard let n = note(noteID) else { return false }
        return NoteVoiceprints.load(folder: store.folder(noteID), for: n) != nil
    }

    func renameSpeaker(noteID: String, speaker: String, to name: String) -> SpeakerEditResult {
        edit(noteID) { w, prints in
            SpeakerEditor.rename(w, speaker: speaker, to: name, prints: prints, newPersonID: { "p-\(UUID().uuidString.lowercased())" })
        }
    }

    func mergeSpeaker(noteID: String, from: String, into target: SpeakerTarget) {
        showRejection(noteID, edit(noteID) { w, prints in SpeakerEditor.merge(w, from: from, into: target, prints: prints) })
    }

    func reassignSegment(noteID: String, segment: Int, to target: SpeakerTarget) {
        showRejection(noteID, edit(noteID) { w, prints in SpeakerEditor.reassign(w, segment: segment, to: target, prints: prints) })
    }

    /// 合併、改段沒有自己的框可以寫原因：被擋下（例如選單開著時這份筆記開始重新整理）就顯示在筆記上，不默默沒改。
    private func showRejection(_ id: String, _ result: SpeakerEditResult) {
        if case .rejected(let reason) = result { updateLive(id) { $0.actionError = reason } }
    }

    /// 套用一次修改：畫面立刻更新，`note.json` 照佇列寫，記住的人與「我」的樣本集交給 `SpeakerLibrary` 存。
    private func edit(_ id: String, _ f: (SpeakerWorld, NoteVoiceprints?) -> SpeakerEditResult) -> SpeakerEditResult {
        guard let n = note(id), n.hasSpeakerTable, !isBusy(id) else { return .rejected("這份筆記現在不能改說話者") }
        let prints = NoteVoiceprints.load(folder: store.folder(id), for: n)
        let result = f(SpeakerWorld(note: n, people: speakers.people.people, meSamples: speakers.me.samples), prints)
        guard case .applied(let w) = result else { return result }
        replace(w.note)
        let edited = w.note
        commit(id) { n in
            n.segments = edited.segments
            n.speakers = edited.speakers
            n.nextSpeakerNumber = edited.nextSpeakerNumber
            n.nextColorIndex = edited.nextColorIndex
            n.summary = edited.summary
        }
        speakers.apply(people: w.people, meSamples: w.meSamples)
        return result
    }

    // MARK: 提供者狀態與測試（T38）

    func providerStatus(_ kind: ProviderKind) -> ProviderStatus { providerBoard.status(kind) }

    /// 檢查執行檔在不在（背景執行，最慢 5 秒）；結果寫進 `providerStatuses`。找不到時回傳 nil。
    /// 找不到 → 「找不到執行檔」（蓋過先前的測試結果）；找得到 → 保留先前的測試結果與進行中的測試，沒有就「找到，尚未測試」。
    /// `configChanged`：改了該家的路徑或模型 → 清掉測試結果，進行中那次的結果作廢。
    @discardableResult
    func checkExecutable(_ kind: ProviderKind, configChanged: Bool = false) async -> URL? {
        let config = settings.config(kind)
        let runner = provider
        let url = await Task.detached { runner.executable(for: config) }.value
        providerBoard.checked(kind, found: url != nil, configChanged: configChanged)
        publishProviderStatuses()
        return url
    }

    /// 按「測試」：`testing(since:)` → `testSucceeded`／`testFailed`。不送筆記內容、不需要 T31 確認。
    /// 測試途中改了設定，這次的結果不寫回（`ProviderStatusBoard`）。
    func testProvider(_ kind: ProviderKind) async {
        guard let token = providerBoard.beginTest(kind, at: now) else { return }
        publishProviderStatuses()
        let result = await provider.test(settings.config(kind))
        providerBoard.finishTest(kind, token: token, result)
        publishProviderStatuses()
    }

    private func publishProviderStatuses() {
        providerStatuses = Dictionary(uniqueKeysWithValues: ProviderKind.allCases.map { ($0, providerBoard.status($0)) })
    }

    // MARK: 模型清單（驗收修正 1-A）

    /// 設定 › 模型提供者檢查完執行檔後呼叫：同一個執行檔這次 app 執行期間只抓一次（失敗的下次再試），
    /// 抓的時候清單是 `.loading`。`executable` 是 nil（找不到）→ 清單顯示「找不到執行檔」。
    /// 背景跑 `ProviderRunner.listModels`，不送任何筆記內容。
    func loadModels(_ kind: ProviderKind, executable: URL?) {
        guard let executable else {
            modelCache.executableMissing(kind)
            publishModelCatalogs()
            return
        }
        let path = executable.path
        guard modelCache.begin(kind, executable: path) else { return }
        publishModelCatalogs()
        let runner = provider
        Task { [weak self] in
            // 用剛找到的執行檔路徑抓，不再重找一次
            let result = await runner.listModels(ProviderConfig(kind: kind, path: path))
            guard let self else { return }
            if case .failure(let e) = result { AppLog.write("\(kind.displayName) 模型清單抓不到：\(e.reason)") }
            modelCache.finish(kind, executable: path, result)
            publishModelCatalogs()
        }
    }

    private func publishModelCatalogs() {
        modelCatalogs = Dictionary(uniqueKeysWithValues: ProviderKind.allCases.compactMap { k in modelCache.catalog(k).map { (k, $0) } })
    }
}
