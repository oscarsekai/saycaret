import AppKit
import Combine
import SayCaretCore
import SwiftUI

/// 主視窗目前的頁、搜尋字、開著的對話框（PRD 主視窗）。只有關掉主視窗才清掉聽寫頁的搜尋字與捲動位置。
@MainActor
final class MainWindowState: ObservableObject {
    @Published var page: SidebarItem = .dictation
    @Published var query = ""
    @Published var settings: SettingsCategory?
    @Published var correcting: HistoryEntry?
    /// 筆記頁右鍵「刪除」的確認對話框（改正對話框以外的對話框，`WindowRouter.Snapshot.otherDialogOpen`）。
    @Published var deletingNote: Note?
    /// 原本關著時打開：聽寫頁捲回最上面。
    @Published var freshToken = UUID()
}

/// 主視窗（PRD 主視窗；T1–T7、T21）：標題列透明、內容延伸到標題列；左邊側欄、右邊浮起的內容卡，設定與改正是蓋在上面的對話框。
/// 什麼時候打開、打開哪一頁由 Core 的 `WindowRouter` 決定，這裡只照 `Plan` 做。
///
/// 錯誤：無。副作用：開關視窗、播放停止、詞庫重讀；開關時呼叫 `onOpenChange`（Dock 規則）。
@MainActor
final class MainWindowController: NSObject, NSWindowDelegate {
    let state = MainWindowState()
    private let model: AppModel
    private let library: HistoryLibrary
    private let notes: NoteScreen
    private let notesActions: NotesPageActions
    let vocab: VocabPageModel
    let player: RowPlayer
    private let settingsActions: SettingsActions
    private let openSettings: () -> Void
    private let copy: (String) -> Void
    private let cancelCapture: () -> Void
    var onOpenChange: () -> Void = {}
    /// 改正或刪除確認對話框關掉了（`WindowRouter` 把設定對話框的要求排在它後面時，外殼靠這個再走一次入口）。
    var onDialogClosed: () -> Void = {}
    private var dialogObservers: Set<AnyCancellable> = []
    private(set) var window: NSWindow?
    /// 看得到或縮到 Dock 都算開著。
    private(set) var isOpen = false
    private var keyMonitor: Any?

    init(model: AppModel, library: HistoryLibrary, notes: NoteScreen, notesActions: NotesPageActions,
         vocab: VocabPageModel, settingsActions: SettingsActions,
         openSettings: @escaping () -> Void, copy: @escaping (String) -> Void, cancelCapture: @escaping () -> Void) {
        self.model = model
        self.library = library
        self.notes = notes
        self.notesActions = notesActions
        self.vocab = vocab
        player = RowPlayer(audioURL: { [library] in library.audioURL($0) })
        self.settingsActions = settingsActions
        self.openSettings = openSettings
        self.copy = copy
        self.cancelCapture = cancelCapture
        super.init()
        Publishers.CombineLatest(state.$correcting, state.$deletingNote).dropFirst()
            .sink { [weak self] correcting, deleting in
                if correcting == nil && deleting == nil { DispatchQueue.main.async { self?.onDialogClosed() } }
            }
            .store(in: &dialogObservers)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            // Esc：改正對話框＝取消；設定對話框＝關閉（PRD）。輸入框裡按 Esc 也一樣
            guard e.keyCode == 53, let self, let w = self.window, e.window === w, self.handleEscape() else { return e }
            return nil
        }
    }

    var snapshot: (open: Bool, settings: SettingsCategory?, correcting: Bool, otherDialog: Bool) {
        (isOpen, isOpen ? state.settings : nil, isOpen && state.correcting != nil, isOpen && state.deletingNote != nil)
    }

    func apply(_ plan: WindowRouter.Plan) {
        switch plan.main {
        case .none: return
        case .openFresh:
            state.page = .dictation
            state.query = ""
            state.settings = nil
            state.correcting = nil
            state.freshToken = UUID()
            show()
        case .bringToFront:
            show()
        }
        if plan.closeSettings { closeSettings() }
        if let page = plan.page { switchPage(page) }
        if let category = plan.settings { state.settings = category }
    }

    func switchPage(_ page: SidebarItem) {
        guard state.page != page else { return }
        player.send(.pageSwitched)
        window?.makeFirstResponder(nil)
        switch page {
        case .dictation, .notes: break
        case .vocab: vocab.reload()
        }
        state.page = page
    }

    func closeSettings() {
        guard state.settings != nil else { return }
        state.settings = nil
        cancelCapture()
    }

    /// ⌘W：設定對話框開著時關對話框；改正對話框開著時沒有作用（避免丟掉沒存的改正）；否則關主視窗。
    func closeCommand() {
        if state.correcting != nil { return }
        if state.settings != nil { return closeSettings() }
        window?.performClose(nil)
    }

    func handleEscape() -> Bool {
        if state.deletingNote != nil {
            state.deletingNote = nil
            return true
        }
        if state.correcting != nil {
            state.correcting = nil
            return true
        }
        if state.settings != nil {
            closeSettings()
            return true
        }
        return false
    }

    func dictationStarted() { player.send(.dictationStarted) }

    private func show() {
        let w = window ?? makeWindow()
        window = w
        w.appearance = model.appearance.nsAppearance
        if w.isMiniaturized { w.deminiaturize(nil) }
        let wasOpen = isOpen
        isOpen = true
        NSApp.activate()
        w.makeKeyAndOrderFront(nil)
        if !wasOpen { onOpenChange() }
    }

    private func makeWindow() -> NSWindow {
        let root = MainView(model: model, library: library, notes: notes, notesActions: notesActions,
                            vocab: vocab, window: state, player: player,
                            settingsActions: settingsActions, openSettings: openSettings, copy: copy,
                            correct: { [weak self] e in self?.state.correcting = e },
                            saveCorrection: { [weak self] e, text in self?.saveCorrection(e, text) },
                            switchPage: { [weak self] p in self?.switchPage(p) },
                            closeSettings: { [weak self] in self?.closeSettings() })
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 720),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.contentView = NSHostingView(rootView: root)
        w.title = "SayCaret"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        // 空的工具列讓標題列變高，紅黃綠鈕往下移到設計稿的位置
        w.toolbar = NSToolbar(identifier: "main")
        w.toolbarStyle = .unified
        w.titlebarSeparatorStyle = .none
        w.isReleasedWhenClosed = false
        // 設定對話框 860×580 要放得下
        w.contentMinSize = NSSize(width: 900, height: 640)
        w.delegate = self
        w.center()
        w.setFrameAutosaveName("SayCaretMainWindow")
        return w
    }

    private func saveCorrection(_ e: HistoryEntry, _ text: String) {
        state.correcting = nil
        library.correct(id: e.id, text: text) { [weak self] ok in
            guard let model = self?.model else { return }
            if ok { if model.historyError == .writeFailed { model.historyError = nil } } else { model.historyError = .writeFailed }
        }
    }

    // MARK: NSWindowDelegate

    /// 改正對話框開著時要先取消或儲存，關閉鈕才有作用（PRD 改正對話框）。
    func windowShouldClose(_ sender: NSWindow) -> Bool { state.correcting == nil }

    func windowWillClose(_ notification: Notification) {
        player.send(.windowClosed)
        closeSettings()
        state.correcting = nil
        state.deletingNote = nil
        state.query = ""
        isOpen = false
        onOpenChange()
    }

    func windowWillMiniaturize(_ notification: Notification) { player.send(.windowMiniaturized) }

    /// 主視窗從背景回到前景時重讀詞庫（PRD 詞庫頁：外部改了檔案）。
    func windowDidBecomeKey(_ notification: Notification) {
        if state.page == .vocab { vocab.reload() }
    }

    func windowDidResignKey(_ notification: Notification) { cancelCapture() }
}

struct MainView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var library: HistoryLibrary
    @ObservedObject var notes: NoteScreen
    let notesActions: NotesPageActions
    @ObservedObject var vocab: VocabPageModel
    @ObservedObject var window: MainWindowState
    let player: RowPlayer
    let settingsActions: SettingsActions
    let openSettings: () -> Void
    let copy: (String) -> Void
    let correct: (HistoryEntry) -> Void
    let saveCorrection: (HistoryEntry, String) -> Void
    let switchPage: (SidebarItem) -> Void
    let closeSettings: () -> Void

    var body: some View {
        ZStack {
            HStack(spacing: 0) {
                sidebar
                page
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Palette.surface)
                    .clipShape(UnevenRoundedRectangle(topLeadingRadius: 20, bottomLeadingRadius: 14,
                                                      bottomTrailingRadius: 14, topTrailingRadius: 20))
                    .overlay(UnevenRoundedRectangle(topLeadingRadius: 20, bottomLeadingRadius: 14,
                                                    bottomTrailingRadius: 14, topTrailingRadius: 20)
                        .strokeBorder(Palette.border, lineWidth: 1))
                    .padding(.vertical, 8).padding(.trailing, 8)
            }
            .background(Palette.win)
            if let category = window.settings {
                scrim(dismiss: closeSettings)
                SettingsDialog(model: model, notes: notes, noteSettings: notes.settings, window: window,
                               actions: settingsActions, category: category, close: closeSettings)
                    .transition(.scale(scale: 0.97).combined(with: .opacity))
            }
            if let note = window.deletingNote {
                scrim(dismiss: { window.deletingNote = nil })
                DeleteNoteDialog(title: note.title, delete: {
                    window.deletingNote = nil
                    Task {
                        if !(await notes.delete(noteID: note.id)) { NoteWindowManager.showDeleteFailed(window: NSApp.keyWindow) }
                    }
                }, cancel: { window.deletingNote = nil })
                    .id(note.id)
                    .transition(.scale(scale: 0.97).combined(with: .opacity))
            }
            if let entry = window.correcting {
                scrim(dismiss: nil)
                CorrectionDialog(entry: entry, save: { saveCorrection(entry, $0) }, cancel: { window.correcting = nil })
                    .id(entry.id)
                    .transition(.scale(scale: 0.97).combined(with: .opacity))
            }
        }
        .animation(.timingCurve(0.2, 1.2, 0.4, 1, duration: 0.25), value: window.settings)
        .animation(.timingCurve(0.2, 1.2, 0.4, 1, duration: 0.25), value: window.correcting?.id)
        .animation(.timingCurve(0.2, 1.2, 0.4, 1, duration: 0.25), value: window.deletingNote?.id)
        .ignoresSafeArea()
        .frame(minWidth: 900, minHeight: 640)
    }

    /// 每一頁都一直留著、只切換顯示：切頁不會丟掉聽寫頁的捲動位置（PRD：只有關掉主視窗才會）。
    private var page: some View {
        ZStack {
            ForEach(SidebarItem.allCases, id: \.self) { item in
                let shown = window.page == item
                pageView(item)
                    .opacity(shown ? 1 : 0)
                    .allowsHitTesting(shown)
                    .accessibilityHidden(!shown)
            }
        }
    }

    @ViewBuilder
    private func pageView(_ item: SidebarItem) -> some View {
        switch item {
        case .dictation:
            DictationPageView(model: model, library: library, window: window, player: player, copy: copy, correct: correct)
        case .notes:
            NotesPageView(model: model, notes: notes, actions: notesActions)
        case .vocab:
            VocabPageView(vocab: vocab, model: model)
        }
    }

    private var sidebar: some View {
        let status = model.status
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 9) {
                AppIconImage.View(size: 24)
                Text("SayCaret").font(Fonts.ui(size: 15, weight: .semibold)).foregroundStyle(Palette.fg)
            }
            .padding(.horizontal, 8).padding(.top, 4).padding(.bottom, 16)
            ForEach(SidebarItem.allCases, id: \.self) { item in
                // 側欄「筆記」旁在錄音中顯示紅點（T42）
                NavItem(icon: item.icon, title: item.title, selected: window.page == item,
                        recordingDot: item == .notes && model.noteRecording != nil) { switchPage(item) }
            }
            Spacer()
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    StatusDot(color: Palette.dot(status.tone))
                    Text(status.statusLine).font(Fonts.ui(size: 13, weight: .semibold)).foregroundStyle(Palette.fg)
                }
                Text("Breeze · 全部在本機轉錄")
                Text("按住 \(model.holdKeyName) 講話")
            }
            .font(Fonts.ui(size: 12))
            .foregroundStyle(Palette.fg3)
            .padding(.horizontal, 12).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(Palette.sec))
            .padding(.bottom, 6)
            NavItem(icon: .settings, title: "設定", selected: false, action: openSettings)
        }
        .padding(.top, 52).padding(.horizontal, 12).padding(.bottom, 12)
        .frame(width: 216)
    }

    /// 半透明遮罩：蓋住整個主視窗（含側欄）；點了只關對話框，不會點到底下的東西。
    /// 最上面 28 點是標題列：拖它移動視窗、不關對話框，也不會點穿到底下捲上來的列（紅黃綠鈕在遮罩之上，照常能按）。
    private func scrim(dismiss: (() -> Void)?) -> some View {
        VStack(spacing: 0) {
            Palette.scrim.frame(height: 28).overlay(WindowDragArea())
            Palette.scrim.contentShape(Rectangle()).onTapGesture { dismiss?() }
        }
        .transition(.opacity)
    }
}

/// 按下去拖得動視窗、但不把點擊交給底下的 view（對話框開著時的標題列）。
struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }

    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
