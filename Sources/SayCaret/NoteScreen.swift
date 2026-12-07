import Combine
import Foundation
import SayCaretCore

/// 筆記畫面看的資料與能下的指令。把 `NoteController`（引擎，C1）的狀態鏡射成畫面專用的 ObservableObject，指令轉給引擎。
/// 這樣截圖模式（`Snapshot.swift`）不用建引擎，直接塞假資料就能畫出錄音中、整理中、各種摘要狀態；
/// 引擎的 `@Published` 都是 `private(set)`，外面本來就不能塞資料。
///
/// 錯誤：沒有引擎（截圖模式）時指令都是空操作（`ProviderGate.noProvider`、`false`、nil）。副作用：轉給引擎的指令照引擎的說明。
@MainActor
final class NoteScreen: ObservableObject {
    @Published private(set) var notes: [Note] = []
    @Published private(set) var liveStates: [String: NoteLiveState] = [:]
    @Published private(set) var recording: NoteRecordingInfo?
    @Published private(set) var timelineSec: Double = 0
    @Published private(set) var providerStatuses: [ProviderKind: ProviderStatus] = [:]
    @Published private(set) var modelCatalogs: [ProviderKind: ProviderModelCatalog] = [:]
    @Published private(set) var pageError: String?
    /// 「我」的聲紋與記住的人（設定「說話者」區、改名框的名字清單）。
    @Published private(set) var meVoice = MeVoice()
    @Published private(set) var knownPeople = KnownPeople()
    @Published private(set) var speakerSaveError: String?
    let levels: NoteLevels
    let settings: NoteSettings
    private let engine: NoteController?
    private var bindings: Set<AnyCancellable> = []

    /// app 本體：跟著引擎。
    init(engine: NoteController) {
        self.engine = engine
        levels = engine.levels
        settings = engine.settings
        engine.$notes.sink { [weak self] in self?.notes = $0 }.store(in: &bindings)
        engine.$liveStates.sink { [weak self] in self?.liveStates = $0 }.store(in: &bindings)
        engine.$recording.sink { [weak self] in self?.recording = $0 }.store(in: &bindings)
        engine.$timelineSec.sink { [weak self] in self?.timelineSec = $0 }.store(in: &bindings)
        engine.$providerStatuses.sink { [weak self] in self?.providerStatuses = $0 }.store(in: &bindings)
        engine.$modelCatalogs.sink { [weak self] in self?.modelCatalogs = $0 }.store(in: &bindings)
        engine.$pageError.sink { [weak self] in self?.pageError = $0 }.store(in: &bindings)
        engine.speakers.$me.sink { [weak self] in self?.meVoice = $0 }.store(in: &bindings)
        engine.speakers.$people.sink { [weak self] in self?.knownPeople = $0 }.store(in: &bindings)
        engine.speakers.$saveError.sink { [weak self] in self?.speakerSaveError = $0 }.store(in: &bindings)
    }

    /// 截圖模式：假資料，沒有引擎。
    init(notes: [Note], liveStates: [String: NoteLiveState] = [:], recording: NoteRecordingInfo? = nil, timelineSec: Double = 0,
         providerStatuses: [ProviderKind: ProviderStatus] = [:], modelCatalogs: [ProviderKind: ProviderModelCatalog] = [:],
         levels: NoteLevels? = nil, settings: NoteSettings, meVoice: MeVoice = MeVoice(), knownPeople: KnownPeople = KnownPeople()) {
        engine = nil
        self.meVoice = meVoice
        self.knownPeople = knownPeople
        self.notes = notes
        self.liveStates = liveStates
        self.recording = recording
        self.timelineSec = timelineSec
        self.providerStatuses = providerStatuses
        self.modelCatalogs = modelCatalogs
        self.levels = levels ?? NoteLevels()
        self.settings = settings
    }

    var isRecording: Bool { recording != nil }
    func live(_ noteID: String) -> NoteLiveState { liveStates[noteID] ?? NoteLiveState() }
    func note(_ id: String) -> Note? { notes.first { $0.id == id } }
    func providerStatus(_ kind: ProviderKind) -> ProviderStatus { providerStatuses[kind] ?? .notFound }

    // MARK: 指令（轉給引擎）

    func stop() async -> Bool { await engine?.stop() ?? false }
    func delete(noteID: String) async -> Bool { await engine?.delete(noteID: noteID) ?? false }
    func setTranscriptVisible(noteID: String, visible: Bool) { engine?.setTranscriptVisible(noteID: noteID, visible: visible) }
    func rename(noteID: String, title: String) { engine?.rename(noteID: noteID, title: title) }
    func setHighlights(noteID: String, text: String) { engine?.setHighlights(noteID: noteID, text: text) }
    func flushHighlights(noteID: String) { engine?.flushHighlights(noteID: noteID) }
    func setKeepAudio(noteID: String, _ keep: Bool) { engine?.setKeepAudio(noteID: noteID, keep) }
    // MARK: 說話者（speakers）

    func refresh(noteID: String) { engine?.refresh(noteID: noteID) }
    /// 截圖模式沒有引擎：當成可以按。
    func refreshDisabledReason(noteID: String) -> String? { engine?.refreshDisabledReason(noteID: noteID) }
    func isBusy(_ noteID: String) -> Bool { engine?.isBusy(noteID) ?? (note(noteID)?.status != .done) }
    func speakerMenu(noteID: String, segment: Int) -> SpeakerMenu? {
        if let engine { return engine.speakerMenu(noteID: noteID, segment: segment) }
        return note(noteID).flatMap { SpeakerMenu.make(note: $0, segment: segment, busy: false) }
    }
    func voiceprintsReadable(noteID: String) -> Bool { engine?.voiceprintsReadable(noteID: noteID) ?? true }
    func renameSpeaker(noteID: String, speaker: String, to name: String) -> SpeakerEditResult {
        engine?.renameSpeaker(noteID: noteID, speaker: speaker, to: name) ?? .rejected("沒有引擎")
    }
    func mergeSpeaker(noteID: String, from: String, into: SpeakerTarget) { engine?.mergeSpeaker(noteID: noteID, from: from, into: into) }
    func reassignSegment(noteID: String, segment: Int, to: SpeakerTarget) {
        engine?.reassignSegment(noteID: noteID, segment: segment, to: to)
    }
    func deleteMeVoice() { engine?.speakers.deleteMe() }
    /// 回傳擋下的原因（固定中文）。
    func renamePerson(_ id: String, to name: String) -> String? { engine?.speakers.renamePerson(id, to: name) }
    func deletePerson(_ id: String) { engine?.speakers.deletePerson(id) }
    func dismissSpeakerNotices() { engine?.speakers.dismissBrokenNotices() }
    func markdown(noteID: String) -> String? { engine?.markdown(noteID: noteID) }
    func export(noteID: String) -> NoteExportResult { engine?.export(noteID: noteID) ?? .failed("沒有引擎") }
    func writeExport(noteID: String, to url: URL) -> String? { engine?.writeExport(noteID: noteID, to: url) ?? "沒有引擎" }
    func audioURL(noteID: String, track: Note.Track) -> URL? { engine?.audioURL(noteID: noteID, track: track) }
    func confirmProvider(_ kind: ProviderKind) { engine?.confirmProvider(kind) }
    /// `configChanged`：改了該家的路徑或模型，清掉先前的測試結果（T38）。
    func checkExecutable(_ kind: ProviderKind, configChanged: Bool = false) async -> URL? {
        await engine?.checkExecutable(kind, configChanged: configChanged)
    }
    func testProvider(_ kind: ProviderKind) async { await engine?.testProvider(kind) }
    /// 抓該家的模型清單（同一個執行檔只抓一次）；`executable` nil＝找不到執行檔。
    func loadModels(_ kind: ProviderKind, executable: URL?) { engine?.loadModels(kind, executable: executable) }

    func generateSummary(noteID: String, provider: ProviderKind? = nil) -> ProviderGate {
        engine?.generateSummary(noteID: noteID, provider: provider) ?? .noProvider
    }

    func ask(noteID: String, question: String, scope: Note.QAScope) -> ProviderGate {
        engine?.ask(noteID: noteID, question: question, scope: scope) ?? .noProvider
    }
}
