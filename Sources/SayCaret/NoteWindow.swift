import AppKit
import Combine
import SayCaretCore
import SwiftUI
import UniformTypeIdentifiers

/// 筆記視窗要回到 app 層的動作（AppController／`NoteWindowManager` 提供）。
@MainActor
final class NoteWindowActions {
    /// 從筆記視窗打開設定的「模型提供者」分類（T30、T41）：主視窗拉到前面，視窗本身留在原處。
    var openProviderSettings: () -> Void = {}
    /// 第一次用某一家前的確認（T31）；按「送出」才呼叫 `proceed`。
    var confirmProvider: (ProviderKind, @escaping () -> Void) -> Void = { _, _ in }
    var requestDelete: (String) -> Void = { _ in }
    /// 「重新整理逐字稿」先確認（speakers 第 9 條）。
    var confirmRefresh: (String) -> Void = { _ in }
    var window: (String) -> NSWindow? = { _ in nil }
}

enum NoteWindowTab: CaseIterable {
    case highlights, transcript, summary
    var title: String {
        switch self {
        case .highlights: "我的重點"
        case .transcript: "逐字稿"
        case .summary: "摘要"
        }
    }
}

/// 筆記視窗的內容（設計稿 `.NW`、CONTRACT 2.5）：標題、計時與狀態、音量條、三個分頁、底部的問答與結束鍵。
/// 錯誤：存檔失敗、錄音檔寫入失敗、修改沒存到、匯出失敗、提供者失敗都顯示在畫面上（標題下的紅字、摘要分頁、問答區、小提示條），
/// 一律固定中文（提供者失敗照 2.7 顯示原因）；原文由引擎寫 AppLog。
struct NoteWindowView: View {
    let noteID: String
    @ObservedObject var notes: NoteScreen
    @ObservedObject var settings: NoteSettings
    let actions: NoteWindowActions
    @StateObject private var player = NotePlayer()
    @State private var tab: NoteWindowTab  // 打開時預設停在「逐字稿」（PRD）
    @State private var question = ""
    @State private var qaCollapsed = false
    @State private var toast: Toast?
    /// 開著的改名框（speakers 第 6 條）。
    @State private var renaming: SpeakerRenameRequest?
    @Namespace private var underline
    private let renamePreview: RenamePreview?

    /// 截圖模式指定改名框的畫面狀態（打的字、錯誤字、合併確認）。
    struct RenamePreview {
        var text: String?
        var error: String?
        var confirming: SpeakerRenameDialog.Confirm?
    }

    init(noteID: String, notes: NoteScreen, settings: NoteSettings, actions: NoteWindowActions,
         initialTab: NoteWindowTab = .transcript, initialRename: SpeakerRenameRequest? = nil,
         renamePreview: RenamePreview? = nil) {
        self.noteID = noteID
        self.notes = notes
        self.settings = settings
        self.actions = actions
        self.renamePreview = renamePreview
        _tab = State(initialValue: initialTab)
        _renaming = State(initialValue: initialRename)
    }

    private struct Toast: Equatable {
        let text: String
        let isError: Bool
        let id = UUID()
    }

    var body: some View {
        Group {
            if let note = notes.note(noteID) {
                content(note)
            } else {
                Color.clear
            }
        }
        .frame(minWidth: 480, minHeight: 560)
        .background(Palette.surface)
        .ignoresSafeArea()
    }

    private func content(_ note: Note) -> some View {
        let live = notes.live(noteID)
        return VStack(spacing: 0) {
            header(note, live)
            tabs
            ZStack {
                highlightsTab(note).opacity(tab == .highlights ? 1 : 0).allowsHitTesting(tab == .highlights)
                transcriptTab(note, live).opacity(tab == .transcript ? 1 : 0).allowsHitTesting(tab == .transcript)
                summaryTab(note, live).opacity(tab == .summary ? 1 : 0).allowsHitTesting(tab == .summary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            footer(note, live)
        }
        .overlay { renameOverlay(note) }
        .overlay(alignment: .top) {
            if let toast {
                Text(toast.text).font(Fonts.ui(size: 13, weight: .medium))
                    .foregroundStyle(toast.isError ? Palette.rec : Palette.fg)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Capsule().fill(Palette.surface).shadow(color: .black.opacity(0.2), radius: 8, y: 3))
                    .overlay(Capsule().strokeBorder(Palette.borderStrong, lineWidth: 1))
                    .padding(.top, 44)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: toast)
    }

    private func show(_ text: String, error: Bool = false) {
        let t = Toast(text: text, isError: error)
        toast = t
        Task {
            try? await Task.sleep(for: .seconds(error ? 5 : 2))
            if toast == t { toast = nil }
        }
    }

    // MARK: 標題、狀態

    private func header(_ note: Note, _ live: NoteLiveState) -> some View {
        let recordingNow = notes.recording?.id == noteID
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                NoteTitleField(title: note.title) { notes.rename(noteID: noteID, title: $0) }
                moreMenu(note)
            }
            HStack(spacing: 10) {
                if recordingNow {
                    Circle().fill(Palette.rec).frame(width: 7, height: 7)
                    Text(CapsuleRules.timerText(seconds: notes.timelineSec))
                        .font(Fonts.ui(size: 13, weight: .semibold).monospacedDigit()).foregroundStyle(Palette.fg)
                    Text(NoteStatusText.window(note, phase: live.phase))
                    LevelMeter(label: "我", track: .me, levels: notes.levels)
                    LevelMeter(label: "對方", track: .them, levels: notes.levels)
                    Spacer(minLength: 8)
                    Button("聽不到對方？") { NSWorkspace.shared.open(SystemSettingsLinks.audioCapture) }
                        .buttonStyle(.plain).font(Fonts.ui(size: 12)).foregroundStyle(Palette.fg3).underline()
                } else {
                    Text("\(NoteTime.listDate(note.createdAt, now: Date(), calendar: .current)) · \(NoteTime.format(note.durationSec))")
                    statusTag(note, live)
                    Spacer(minLength: 8)
                    if note.status == .done {
                        IconButton(icon: .copy, help: "複製為 Markdown", action: copyMarkdown)
                        IconButton(icon: .export, help: "匯出 .md", action: exportMarkdown)
                    }
                }
            }
            .font(Fonts.ui(size: 13)).foregroundStyle(Palette.fg3)
            .padding(.top, 6)
            ForEach(Self.errorLines(live), id: \.self) { line in
                Text(line).font(Fonts.ui(size: 12)).foregroundStyle(Palette.rec).padding(.top, 6)
            }
        }
        .padding(.horizontal, 22).padding(.top, 46)
    }

    @ViewBuilder
    private func statusTag(_ note: Note, _ live: NoteLiveState) -> some View {
        if let refreshing = Self.refreshingText(live) {
            Tag(text: refreshing, kind: .plain)
        } else {
            finalizeTag(note, live)
        }
    }

    /// 重新整理逐字稿排隊或進行中（speakers 第 9 條）：狀態字跟清單頁同一個來源；跟整理中同樣式。
    private static func refreshingText(_ live: NoteLiveState) -> String? {
        live.refreshing ? NoteStatusText.refreshing(live.phase) : nil
    }

    @ViewBuilder
    private func finalizeTag(_ note: Note, _ live: NoteLiveState) -> some View {
        let text = note.status == .finalizing ? NoteStatusText.window(note, phase: live.phase) : NoteStatusText.list(note)
        let kind: Tag.Kind = switch note.status {
        case .recording, .finalizing: .plain
        case .done: note.finalizeError != nil ? .rec : note.interrupted ? .warn : .ok
        }
        Tag(text: text, kind: kind)
    }

    /// 標題下的紅字（固定中文，前綴只在這裡加）。
    private static func errorLines(_ live: NoteLiveState) -> [String] {
        var lines: [String] = []
        if live.saveFailed { lines.append("筆記存檔失敗，會自動再試（錄音照常寫入）") }
        let tracks = Note.Track.allCases.filter(live.audioWriteFailed.contains)
        if !tracks.isEmpty { lines.append("\(tracks.map(\.label).joined(separator: "和"))的錄音檔寫入失敗，之後的聲音沒有存進錄音檔") }
        if let e = live.actionError { lines.append(e) }
        return lines
    }

    private func moreMenu(_ note: Note) -> some View {
        Menu {
            Button("複製為 Markdown", action: copyMarkdown)
            Button("匯出 .md", action: exportMarkdown)
            Divider()
            Toggle("永久保留錄音", isOn: Binding(get: { note.keepAudio }, set: { notes.setKeepAudio(noteID: noteID, $0) }))
            // speakers 第 9 條：不能按時反灰並寫原因；整理失敗的也從這裡重試
            let reason = notes.refreshDisabledReason(noteID: noteID)
            Button(reason.map { "重新整理逐字稿（\($0)）" } ?? "重新整理逐字稿") { actions.confirmRefresh(noteID) }
                .disabled(reason != nil)
            Divider()
            Button("刪除筆記", role: .destructive) { actions.requestDelete(noteID) }
                .disabled(!NoteStatusText.canDelete(note))
        } label: {
            Icon(.more, size: 15).foregroundStyle(Palette.fg3).frame(width: 28, height: 28)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        .frame(width: 28, height: 28)
        .help("更多")
    }

    private func copyMarkdown() {
        guard let md = notes.markdown(noteID: noteID) else { return show("複製失敗：讀不到這份筆記", error: true) }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(md, forType: .string)
        show("已複製為 Markdown")
    }

    private func exportMarkdown() {
        switch notes.export(noteID: noteID) {
        case .exported(let url):
            show("已匯出：\(url.lastPathComponent)")
        case .needsSavePanel(let name, let reason):
            if let reason { show(reason, error: true) }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = name
            panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
            let finish: (NSApplication.ModalResponse) -> Void = { response in
                guard response == .OK, let url = panel.url else { return }
                if let err = notes.writeExport(noteID: noteID, to: url) { show("匯出失敗：\(err)", error: true) }
                else { show("已匯出：\(url.lastPathComponent)") }
            }
            if let window = actions.window(noteID) { panel.beginSheetModal(for: window, completionHandler: finish) }
            else { finish(panel.runModal()) }
        case .failed(let message):
            show("匯出失敗：\(message)", error: true)
        }
    }

    // MARK: 分頁

    private var tabs: some View {
        HStack(spacing: 2) {
            ForEach(NoteWindowTab.allCases, id: \.self) { t in
                Button { withAnimation(.timingCurve(0.2, 1.2, 0.35, 1, duration: 0.25)) { tab = t } } label: {
                    Text(t.title).font(Fonts.ui(size: 14, weight: .semibold))
                        .foregroundStyle(tab == t ? Palette.fg : Palette.fg3)
                        .padding(.horizontal, 12).padding(.vertical, 10)
                        .overlay(alignment: .bottom) {
                            if tab == t { Capsule().fill(Palette.fg).frame(height: 2).matchedGeometryEffect(id: "underline", in: underline) }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(.horizontal, 22).padding(.top, 14)
        .overlay(alignment: .bottom) { Rectangle().fill(Palette.border).frame(height: 1) }
    }

    private func highlightsTab(_ note: Note) -> some View {
        HighlightsEditor(noteID: noteID, initial: note.highlights, notes: notes)
    }

    private func transcriptTab(_ note: Note, _ live: NoteLiveState) -> some View {
        let recordingNow = notes.recording?.id == noteID
        let percent: Int? = {
            if note.status == .finalizing, case .running(let p) = live.phase { return p }
            if live.refreshing { return NoteStatusText.refreshPercent(live.phase) }
            return nil
        }()
        return TranscriptView(
            rows: NoteTranscriptRow.rows(note: note, partials: live.partials, hideEcho: note.transcriptSource == .live),
            recording: recordingNow,
            phaseText: note.status == .finalizing ? NoteStatusText.window(note, phase: live.phase) : Self.refreshingText(live),
            percent: percent,
            notice: live.transcriptNotice,
            speakerNotice: speakerNotice(note),
            speakers: speakerActions(note),
            audioExpired: note.audio == nil && note.status == .done,
            canPlay: { notes.audioURL(noteID: noteID, track: $0) != nil },
            play: { track, sec in
                if let url = notes.audioURL(noteID: noteID, track: track) { player.play(url: url, from: sec) }
            },
            playerError: player.lastError,
            emptyText: note.status == .done ? "沒有逐字稿" : nil)
    }

    // MARK: 說話者（speakers 第 6、10 條）

    /// 錄音還在＝`note.audio` 還在（滿 30 天刪錄音時清掉，跟「錄音已過期」同一個判斷）。
    private func speakerNotice(_ note: Note) -> SpeakerNoticeLine? {
        guard let n = NoteRefresh.notice(note, audioExists: note.audio != nil,
                                         refreshDisabledReason: notes.refreshDisabledReason(noteID: noteID)) else { return nil }
        return SpeakerNoticeLine(text: n.text, refreshLink: n.refreshLink, linkDisabledReason: n.linkDisabledReason,
                                 isProblem: note.refreshError != nil || note.speakerError != nil)
    }

    private func speakerActions(_ note: Note) -> TranscriptSpeakerActions {
        TranscriptSpeakerActions(
            menu: { notes.speakerMenu(noteID: noteID, segment: $0) },
            targetName: { target in
                switch target {
                case .me: Note.Track.me.label
                case .speaker(let id): note.speaker(id)?.displayName ?? id
                case .new: "新的說話者"
                }
            },
            rename: { openRename(note, segment: $0) },
            merge: { segment, target in
                guard note.segments.indices.contains(segment), let code = note.segments[segment].speaker else { return }
                notes.mergeSpeaker(noteID: noteID, from: code, into: target)
            },
            reassign: { notes.reassignSegment(noteID: noteID, segment: $0, to: $1) },
            refresh: { actions.confirmRefresh(noteID) })
    }

    /// 第一次提示只在真的顯示時記下（第 8 條「顯示過一次就不再出現」）；聲紋讀不到時不顯示，也就不算顯示過。
    private func openRename(_ note: Note, segment: Int) {
        guard note.segments.indices.contains(segment), let code = note.segments[segment].speaker,
              let speaker = note.speaker(code) else { return }
        let readable = notes.voiceprintsReadable(noteID: noteID)
        let firstTime = readable && !settings.speakerRenameHintShown
        if firstTime { settings.speakerRenameHintShown = true }
        renaming = SpeakerRenameRequest(speakerID: code, displayName: speaker.displayName, initialText: speaker.name ?? "",
                                        voiceprintsReadable: readable, firstTime: firstTime)
    }

    /// 改名框蓋住整個筆記視窗；最上面 28 點是標題列，拖得動視窗、不關框。
    @ViewBuilder
    private func renameOverlay(_ note: Note) -> some View {
        if let request = renaming {
            ZStack {
                VStack(spacing: 0) {
                    Palette.scrim.frame(height: 28).overlay(WindowDragArea())
                    Palette.scrim.contentShape(Rectangle()).onTapGesture { renaming = nil }
                }
                SpeakerRenameDialog(
                    request: request, knownNames: notes.knownPeople.people.map(\.name),
                    submit: { notes.renameSpeaker(noteID: noteID, speaker: request.speakerID, to: $0) },
                    merge: { notes.mergeSpeaker(noteID: noteID, from: request.speakerID, into: $0) },
                    close: { renaming = nil },
                    text: renamePreview?.text, error: renamePreview?.error, confirming: renamePreview?.confirming)
                    .id(request.id)
            }
            .ignoresSafeArea()
        }
    }

    // MARK: 摘要分頁（2.7、T30–T35、T51）

    private func summaryTab(_ note: Note, _ live: NoteLiveState) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) { summaryContent(note, live) }
                .padding(.horizontal, 22).padding(.vertical, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: tab) {
            guard tab == .summary else { return }
            for kind in ProviderKind.allCases { _ = await notes.checkExecutable(kind) }
        }
    }

    @ViewBuilder
    private func summaryContent(_ note: Note, _ live: NoteLiveState) -> some View {
        switch note.status {
        case .recording:
            placeholder("結束後自動產生摘要", sub: providerLine, chooseButton: settings.defaultProvider == nil)
        case .finalizing:
            placeholder("整理完逐字稿就會產生摘要", sub: NoteStatusText.window(note, phase: live.phase), chooseButton: false)
        case .done:
            doneSummary(note, live)
        }
    }

    private var providerLine: String {
        settings.defaultProvider.map { "用 \($0.displayName) · 只送逐字稿和你的重點文字" } ?? "還沒選模型提供者"
    }

    private func placeholder(_ title: String, sub: String, chooseButton: Bool) -> some View {
        VStack(spacing: 4) {
            Icon(.sparkle, size: 28).foregroundStyle(Palette.fg3).padding(.bottom, 8)
            Text(title).font(Fonts.ui(size: 14, weight: .semibold)).foregroundStyle(Palette.fg)
            Text(sub).font(Fonts.ui(size: 14)).foregroundStyle(Palette.fg3)
            if chooseButton {
                Button("選擇模型提供者", action: actions.openProviderSettings).buttonStyle(SecondaryButtonStyle(small: true)).padding(.top, 10)
            }
        }
        .frame(maxWidth: .infinity).padding(.vertical, 60)
    }

    @ViewBuilder
    private func doneSummary(_ note: Note, _ live: NoteLiveState) -> some View {
        if let summary = note.summary {
            HStack(spacing: 8) {
                Icon(.sparkle, size: 13)
                Text("由 \(summary.provider.displayName) 產生 · \(Self.timeText(summary.createdAt))")
                Spacer(minLength: 8)
                if live.summarizing {
                    ProgressView().controlSize(.small)
                    Text("產生中…")
                } else {
                    Button { generate(settings.defaultProvider ?? summary.provider) } label: {
                        HStack(spacing: 4) { Icon(.refresh, size: 13); Text("重新產生") }
                    }
                    .buttonStyle(GhostButtonStyle())
                    providerMenu(current: summary.provider)
                }
            }
            .font(Fonts.ui(size: 12)).foregroundStyle(Palette.fg3)
            .padding(.bottom, 6)
            if summary.stale {
                Text("逐字稿已更新，可重新產生").font(Fonts.ui(size: 12, weight: .medium)).foregroundStyle(Palette.warn)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Palette.warnSoft))
                    .padding(.bottom, 6)
            }
            if let err = note.summaryError { failure(err, retry: { generate(nil) }) }
            MarkdownText(text: summary.text)
        } else if live.summarizing {
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("產生摘要中…") }
                .font(Fonts.ui(size: 14)).foregroundStyle(Palette.fg3).frame(maxWidth: .infinity).padding(.vertical, 60)
        } else if let err = note.summaryError {
            failure(err, retry: { generate(nil) }).padding(.top, 24)
        } else if settings.defaultProvider == nil {
            placeholder("還沒選模型提供者", sub: "選好之後，這份筆記可以產生摘要、也能問問題", chooseButton: true)
        } else {
            VStack(spacing: 10) {
                Text(note.finalizeError != nil ? "整理逐字稿失敗，可以用即時版逐字稿產生摘要" : "還沒有摘要")
                    .font(Fonts.ui(size: 14)).foregroundStyle(Palette.fg3)
                Button("產生摘要") { generate(nil) }.buttonStyle(PrimaryButtonStyle(small: true))
                providerMenu(current: nil)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 60)
        }
    }

    private func failure(_ message: String, retry: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Text("摘要失敗：\(message)")
                .font(Fonts.ui(size: 13)).foregroundStyle(Palette.rec)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("重試", action: retry).buttonStyle(SecondaryButtonStyle(small: true))
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Palette.recTint(0.08)))
        .padding(.bottom, 10)
    }

    /// 這個選單只影響這一次，不改設定裡的預設提供者；找不到執行檔的那家反灰（T33）。
    private func providerMenu(current: ProviderKind?) -> some View {
        Menu {
            ForEach(ProviderKind.allCases, id: \.self) { kind in
                let missing = notes.providerStatus(kind) == .notFound
                Button(kind.displayName + (missing ? "（找不到執行檔）" : "")) { generate(kind) }.disabled(missing)
            }
        } label: {
            HStack(spacing: 4) {
                Text(current?.displayName ?? "選提供者")
                Icon(.chevronDown, size: 12)
            }
            .font(Fonts.ui(size: 13, weight: .medium)).foregroundStyle(Palette.fg)
            .padding(.horizontal, 10).frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 8).fill(Palette.surface))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Palette.borderStrong, lineWidth: 1))
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
    }

    private func generate(_ kind: ProviderKind?) {
        handle(notes.generateSummary(noteID: noteID, provider: kind)) { notes.generateSummary(noteID: noteID, provider: kind) }
    }

    /// 提供者呼叫前的關卡（T30、T31、T41）：要確認就跳確認、沒選提供者就開設定、不能送就顯示原因。
    private func handle(_ gate: ProviderGate, retry: @escaping () -> ProviderGate) {
        switch gate {
        case .started: break
        case .needsConfirmation(let kind):
            actions.confirmProvider(kind) {
                notes.confirmProvider(kind)
                _ = retry()
            }
        case .noProvider: actions.openProviderSettings()
        case .unavailable(let reason): show(reason, error: true)
        }
    }

    // MARK: 底部：問答、結束、同意小字

    private func footer(_ note: Note, _ live: NoteLiveState) -> some View {
        let recordingNow = notes.recording?.id == noteID
        return VStack(alignment: .leading, spacing: 0) {
            qaBlock(note, live)
            Button { ask(question: NotePrompt.missedButtonQuestion, scope: .last5min) } label: {
                HStack(spacing: 5) { Icon(.sparkle, size: 12).foregroundStyle(Palette.accent); Text("我漏聽了什麼？") }
                    .font(Fonts.ui(size: 12, weight: .medium)).foregroundStyle(Palette.fg)
                    .padding(.horizontal, 12).frame(height: 28)
                    .background(Capsule().fill(Palette.sunken))
                    .overlay(Capsule().strokeBorder(Palette.border, lineWidth: 1))
            }
            .buttonStyle(.plain).padding(.bottom, 8)
            HStack(spacing: 8) {
                askField
                if recordingNow { StopButton { Task { _ = await notes.stop() } } }
            }
            Text("轉錄別人的聲音前請先取得同意").font(Fonts.ui(size: 11)).foregroundStyle(Palette.fg4)
                .frame(maxWidth: .infinity).padding(.top, 8)
        }
        .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 12)
        .background(Palette.surface)
        .overlay(alignment: .top) { Rectangle().fill(Palette.border).frame(height: 1) }
    }

    @ViewBuilder
    private var askField: some View {
        if settings.defaultProvider == nil {
            // T41：沒設定提供者時輸入框換成提示，點了打開設定
            Button(action: actions.openProviderSettings) {
                HStack {
                    Text("選擇模型提供者後就能問問題").font(Fonts.ui(size: 14)).foregroundStyle(Palette.fg3)
                    Spacer()
                }
                .padding(.leading, 14).padding(.trailing, 6).frame(height: 44)
                .background(Capsule().fill(Palette.surface))
                .overlay(Capsule().strokeBorder(Palette.borderStrong, lineWidth: 1))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        } else {
            HStack(spacing: 8) {
                TextField("問這份筆記…", text: $question)
                    .textFieldStyle(.plain).font(Fonts.ui(size: 14))
                    .onSubmit { ask(question: question, scope: .all) }
                Button { ask(question: question, scope: .all) } label: {
                    Icon(.up, size: 14).foregroundStyle(.white).frame(width: 30, height: 30)
                        .background(Circle().fill(question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                                  ? Palette.fg4 : Palette.primary))
                }
                .buttonStyle(.plain)
                .disabled(question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.leading, 14).padding(.trailing, 6).frame(height: 44)
            .background(Capsule().fill(Palette.surface))
            .overlay(Capsule().strokeBorder(Palette.borderStrong, lineWidth: 1))
        }
    }

    private func ask(question q: String, scope: Note.QAScope) {
        let text = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let gate = notes.ask(noteID: noteID, question: text, scope: scope)
        handle(gate) { notes.ask(noteID: noteID, question: text, scope: scope) }
        if case .started = gate, scope == .all { question = "" }
        qaCollapsed = false
    }

    /// 問答結果在輸入框上方，由舊到新，可收合（2.5）。
    @ViewBuilder
    private func qaBlock(_ note: Note, _ live: NoteLiveState) -> some View {
        if !note.qa.isEmpty || live.asking || live.askError != nil {
            VStack(alignment: .leading, spacing: 8) {
                Button { qaCollapsed.toggle() } label: {
                    HStack(spacing: 4) {
                        Icon(qaCollapsed ? .chevronRight : .chevronDown, size: 11)
                        Text("問答（\(note.qa.count)）")
                        Spacer()
                    }
                    .font(Fonts.ui(size: 12, weight: .semibold)).foregroundStyle(Palette.fg3).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if !qaCollapsed {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(Array(note.qa.enumerated()), id: \.offset) { _, qa in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Icon(.sparkle, size: 13).foregroundStyle(Palette.accent)
                                        Text(qa.question).font(Fonts.ui(size: 13, weight: .semibold)).foregroundStyle(Palette.fg)
                                        Spacer(minLength: 4)
                                        if qa.scope == .last5min {
                                            Text("最近 5 分鐘").font(Fonts.ui(size: 12)).foregroundStyle(Palette.fg3)
                                        }
                                    }
                                    MarkdownText(text: qa.answer, bodySize: 13)
                                }
                            }
                            if live.asking {
                                HStack(spacing: 6) { Text("回答中").foregroundStyle(Palette.fg3); GrayBounce() }
                                    .font(Fonts.ui(size: 13))
                            } else if let err = live.askError {
                                Text("回答失敗：\(err)").font(Fonts.ui(size: 13)).foregroundStyle(Palette.rec)
                            }
                        }
                    }
                    .frame(maxHeight: 220)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .background(RoundedRectangle(cornerRadius: 14).fill(Palette.sunken))
            .padding(.bottom, 10)
        }
    }

    private static func timeText(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }
}

/// 標題：點了可以改，按 Return 或離開輸入框時存；空白不存（改回原標題）。
private struct NoteTitleField: View {
    let title: String
    let commit: (String) -> Void
    @State private var text = ""
    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View {
        TextField("標題", text: $text)
            .textFieldStyle(.plain)
            .font(Fonts.title(22))
            .foregroundStyle(Palette.fg)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 6).fill(hovering || focused ? Palette.hover : .clear))
            .padding(.leading, -6)
            .onHover { hovering = $0 }
            .focused($focused)
            .onAppear { text = title }
            .onChange(of: title) { _, new in if !focused { text = new } }
            .onChange(of: focused) { _, now in if !now { save() } }
            .onSubmit { save(); focused = false }
    }

    private func save() {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { text = title } else if t != title { commit(t) }
    }
}

/// 「我的重點」：純文字、可換行；每次打字都交給引擎（2 秒防抖在引擎裡），視窗關掉前 `flushHighlights`（T29）。
private struct HighlightsEditor: View {
    let noteID: String
    let initial: String
    let notes: NoteScreen
    @State private var text = ""
    @State private var loaded = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $text)
                .font(Fonts.ui(size: 15)).lineSpacing(5)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 17).padding(.vertical, 10)
            if text.isEmpty {
                Text("在這裡記下你自己的想法，會自動存檔").font(Fonts.ui(size: 15)).foregroundStyle(Palette.fg4)
                    .padding(.horizontal, 22).padding(.vertical, 18).allowsHitTesting(false)
            }
        }
        .onAppear { if !loaded { text = initial; loaded = true } }
        .onChange(of: text) { _, new in if loaded { notes.setHighlights(noteID: noteID, text: new) } }
        .onDisappear { notes.flushHighlights(noteID: noteID) }
    }
}

/// 設計稿 `.lvl`：標籤加 5 根音量條（我＝accent、對方＝them）。
private struct LevelMeter: View {
    let label: String
    let track: Note.Track
    @ObservedObject var levels: NoteLevels
    private static let gains: [CGFloat] = [0.6, 0.9, 1, 0.8, 0.55]

    var body: some View {
        let level = CGFloat(min(max(track == .me ? levels.me : levels.them, 0), 1))
        HStack(spacing: 6) {
            HStack(alignment: .bottom, spacing: 1.5) {
                ForEach(0..<5, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 1).fill(track == .me ? Palette.accent : Palette.them)
                        .frame(width: 3, height: 3 + 9 * min(1, level * Self.gains[i]))
                }
            }
            .frame(height: 12, alignment: .bottom)
            .animation(.linear(duration: 0.1), value: level)
            Text(label)
        }
    }
}

/// 設計稿 `.stopbtn`：外框膠囊，滑過變紅底白字。
private struct StopButton: View {
    let action: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 3).fill(hovering ? Color.white : Palette.rec).frame(width: 12, height: 12)
                Text("結束").font(Fonts.ui(size: 14, weight: .semibold))
            }
            .foregroundStyle(hovering ? Color.white : Palette.fg)
            .padding(.leading, 14).padding(.trailing, 16).frame(height: 44)
            .background(Capsule().fill(hovering ? Palette.rec : Palette.surface))
            .overlay(Capsule().strokeBorder(hovering ? .clear : Palette.borderStrong, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

// MARK: - 視窗管理

private final class NotePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// 筆記視窗的開關（CONTRACT 決策 15）：每份筆記最多一個；用快捷鍵、選單、開會提醒、膠囊「筆記」鍵開始時用 `orderFrontRegardless`
/// 顯示、不啟動 app（不搶焦點）；從 SayCaret 自己的畫面點開時拉到前面並拿到焦點。錄音中關掉視窗不影響錄音。
/// 依 `occlusionState` 通知 `setTranscriptVisible`（灰字開關，決策 7）。
///
/// 錯誤：無（刪除失敗跳 NSAlert）。副作用：開關視窗；開關時呼叫 `onOpenChange`（Dock 規則）。
@MainActor
final class NoteWindowManager: NSObject, NSWindowDelegate {
    private struct Entry {
        let window: NSWindow
        var everSeen = false
    }

    private let notes: NoteScreen
    private let model: AppModel
    let actions = NoteWindowActions()
    private var entries: [String: Entry] = [:]
    private var cancellables: Set<AnyCancellable> = []
    var onOpenChange: () -> Void = {}
    var isAnyOpen: Bool { !entries.isEmpty }

    /// `openProviderSettings` 由 AppController 接（走 `WindowRouter.Entry.settingsFromNote(.provider)`）。
    init(notes: NoteScreen, model: AppModel, openProviderSettings: @escaping () -> Void) {
        self.notes = notes
        self.model = model
        super.init()
        actions.openProviderSettings = openProviderSettings
        actions.window = { [weak self] id in self?.entries[id]?.window }
        actions.requestDelete = { [weak self] id in self?.confirmDelete(id) }
        actions.confirmRefresh = { [weak self] id in self?.confirmRefresh(id) }
        actions.confirmProvider = { [weak self] kind, proceed in self?.confirm(kind, proceed: proceed) }
        // 筆記被刪掉（清單右鍵、視窗「…」）時一起關掉那份的視窗；第一次看到它之前不關（剛建好時清單可能還沒更新）
        notes.$notes.receive(on: RunLoop.main).sink { [weak self] list in
            MainActor.assumeIsolated { self?.reconcile(Set(list.map(\.id))) }
        }.store(in: &cancellables)
    }

    private func reconcile(_ ids: Set<String>) {
        for (id, entry) in entries {
            if ids.contains(id) { entries[id]?.everSeen = true }
            else if entry.everSeen { entry.window.close() }
        }
    }

    func isOpen(_ noteID: String) -> Bool { entries[noteID] != nil }

    func open(noteID: String, presentation: WindowRouter.NoteWindowPresentation) {
        let window = entries[noteID]?.window ?? makeWindow(noteID)
        window.appearance = model.appearance.nsAppearance
        switch presentation {
        case .showWithoutActivating:
            // 不啟動 app、不搶正在用的 app 的鍵盤焦點；使用者點了才變成目前視窗
            window.orderFrontRegardless()
        case .bringToFrontAndFocus:
            if window.isMiniaturized { window.deminiaturize(nil) }
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
        }
        reportVisibility(noteID)
    }

    func applyAppearance() {
        for e in entries.values { e.window.appearance = model.appearance.nsAppearance }
    }

    /// 結束 app 前：把每份筆記的重點立刻存起來。
    func flushAll() {
        for id in entries.keys { notes.flushHighlights(noteID: id) }
    }

    private func makeWindow(_ noteID: String) -> NSWindow {
        let root = NoteWindowView(noteID: noteID, notes: notes, settings: notes.settings, actions: actions)
        let w = NotePanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 740),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        w.contentView = NSHostingView(rootView: root)
        w.title = "筆記"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isReleasedWhenClosed = false
        w.hidesOnDeactivate = false
        w.isFloatingPanel = false
        // 能疊在全螢幕的會議 app 上、跟著目前的桌面（T2；實測見 DECISIONS-c2）
        w.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        w.contentMinSize = NSSize(width: 480, height: 560)
        w.delegate = self
        w.center()
        // 同時開好幾份時錯開，不要疊在一起
        if !entries.isEmpty {
            let origin = w.frame.origin
            w.setFrameOrigin(NSPoint(x: origin.x + CGFloat(entries.count) * 28, y: origin.y - CGFloat(entries.count) * 28))
        }
        entries[noteID] = Entry(window: w, everSeen: notes.note(noteID) != nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(occlusionChanged(_:)), name: NSWindow.didChangeOcclusionStateNotification, object: w)
        onOpenChange()
        return w
    }

    private func noteID(of window: NSWindow) -> String? { entries.first { $0.value.window === window }?.key }

    @objc private func occlusionChanged(_ note: Notification) {
        guard let w = note.object as? NSWindow, let id = noteID(of: w) else { return }
        reportVisibility(id)
    }

    private func reportVisibility(_ id: String) {
        guard let w = entries[id]?.window else { return }
        notes.setTranscriptVisible(noteID: id, visible: w.isVisible && !w.isMiniaturized && w.occlusionState.contains(.visible))
    }

    // MARK: NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        guard let w = notification.object as? NSWindow, let id = noteID(of: w) else { return }
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: w)
        notes.flushHighlights(noteID: id)
        notes.setTranscriptVisible(noteID: id, visible: false)
        entries[id] = nil
        onOpenChange()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        if let w = notification.object as? NSWindow, let id = noteID(of: w) { reportVisibility(id) }
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        if let w = notification.object as? NSWindow, let id = noteID(of: w) { reportVisibility(id) }
    }

    // MARK: 刪除與確認

    private func confirmDelete(_ id: String) {
        let alert = NSAlert()
        alert.messageText = "要刪除這份筆記嗎？"
        alert.informativeText = "逐字稿、重點、摘要和錄音都會一起刪掉，不能復原。\(Self.deleteSpeakersLine)"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "刪除").hasDestructiveAction = true
        alert.addButton(withTitle: "取消")
        let run: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            Task { @MainActor in
                guard let self else { return }
                if await self.notes.delete(noteID: id) {
                    self.entries[id]?.window.close()
                } else {
                    Self.showDeleteFailed(window: self.entries[id]?.window)
                }
            }
        }
        if let window = entries[id]?.window { alert.beginSheetModal(for: window, completionHandler: run) }
        else { run(alert.runModal()) }
    }

    /// 刪除筆記確認框多的一句（speakers 第 7 條）；主視窗筆記頁的確認框共用。
    static let deleteSpeakersLine = "\n已記住的人的聲紋不會一起刪，要刪請到設定。"

    /// 「重新整理逐字稿」的確認（speakers 第 9 條）。
    private func confirmRefresh(_ id: String) {
        let alert = NSAlert()
        alert.messageText = "要重新整理逐字稿嗎？"
        alert.informativeText = NoteRefresh.confirmText
        alert.addButton(withTitle: "重新整理")
        alert.addButton(withTitle: "取消")
        let run: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.notes.refresh(noteID: id)
        }
        if let window = entries[id]?.window { alert.beginSheetModal(for: window, completionHandler: run) }
        else { run(alert.runModal()) }
    }

    /// 刪除失敗的卡（筆記視窗、主視窗筆記頁共用）。原因已由引擎寫 log。
    static func showDeleteFailed(window: NSWindow?) {
        let alert = NSAlert()
        alert.messageText = "沒有刪掉"
        alert.informativeText = "這份筆記還在錄音或整理中，或讀不到資料夾。"
        alert.addButton(withTitle: "好")
        if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    /// T31：第一次對某一家送出前的確認。
    private func confirm(_ kind: ProviderKind, proceed: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = "要把這份筆記的逐字稿和你的重點文字送給 \(kind.displayName) 嗎？錄音不會送出。"
        alert.addButton(withTitle: "送出")
        alert.addButton(withTitle: "取消")
        let window = entries.values.first { $0.window.isKeyWindow }?.window ?? entries.values.first?.window
        let run: (NSApplication.ModalResponse) -> Void = { if $0 == .alertFirstButtonReturn { proceed() } }
        if let window { alert.beginSheetModal(for: window, completionHandler: run) } else { run(alert.runModal()) }
    }
}
