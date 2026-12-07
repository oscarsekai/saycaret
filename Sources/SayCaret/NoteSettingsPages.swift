import AppKit
import SayCaretCore
import SwiftUI

/// 設定頁共用的大標題（設計稿 `.s-title`、`.s-desc`）。
struct SettingsTitle: View {
    let title: String
    let desc: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(Fonts.ui(size: 20, weight: .semibold)).foregroundStyle(Palette.fg)
            if let desc { Text(desc).font(Fonts.ui(size: 14)).foregroundStyle(Palette.fg3) }
        }
        .padding(.bottom, 18)
    }
}

/// 輸入框：打字時只改本地的字，按 Return 或離開輸入框才交出去（路徑欄位改一個字就重新檢查太吵）。
struct CommitTextField: View {
    let placeholder: String
    let value: String
    var monospaced = false
    let commit: (String) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        FieldBox(focused: focused) {
            TextField("", text: $text, prompt: Text(placeholder).foregroundColor(Palette.fg4))
                .textFieldStyle(.plain)
                .font(monospaced ? .system(size: 12, design: .monospaced) : Fonts.ui(size: 14))
                .foregroundStyle(Palette.fg)
                .focused($focused)
                .onSubmit { commit(text) }
        }
        .onAppear { text = value }
        .onChange(of: value) { _, new in if !focused { text = new } }
        .onChange(of: focused) { _, now in if !now { commit(text) } }
    }
}

/// 設定 › 筆記（設計稿「筆記」分類、PRD What Changes）：開會提醒開關、不再提醒的 app、預設匯出資料夾、摘要提示詞、
/// 說話者（speakers 第 8 條）。設計稿的全域「永久保留錄音」開關不做（PRD：本包照 T43 做成每份筆記各自的開關）。
struct NotesSettingsView: View {
    @ObservedObject var settings: NoteSettings
    @ObservedObject var notes: NoteScreen

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsTitle(title: "筆記", desc: "錄會議、上課、口述；轉錄全部在本機。")
            SettingsGroup {
                SettingsRow(title: "偵測到開會時提醒", detail: "別的 app 持續用麥克風 10 秒，膠囊上方會問要不要開始筆記") {
                    ToggleSwitch(isOn: settings.meetingReminder.enabled) { settings.meetingReminder.enabled.toggle() }
                }
                SettingsRow(title: "預設匯出資料夾", detail: settings.exportFolder.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "沒有設定時，匯出會跳出存檔視窗") {
                    if settings.exportFolder != nil {
                        Button("清除") { settings.exportFolder = nil }.buttonStyle(GhostButtonStyle())
                    }
                    Button("選擇…", action: chooseFolder).buttonStyle(OutlineButtonStyle())
                }
            }
            Overline(text: "不再提醒的 app").padding(.bottom, 8)
            if settings.meetingReminder.ignoredApps.isEmpty {
                Text("沒有。在開會提醒上按「這個 app 不再提醒」會加進這裡。")
                    .font(Fonts.ui(size: 13)).foregroundStyle(Palette.fg3).padding(.bottom, 16)
            } else {
                SettingsGroup {
                    ForEach(settings.meetingReminder.ignoredApps, id: \.bundleID) { app in
                        SettingsRow(title: app.name, detail: app.name == app.bundleID ? nil : app.bundleID) {
                            Button("移除") {
                                settings.meetingReminder.ignoredApps.removeAll { $0.bundleID == app.bundleID }
                            }
                            .buttonStyle(GhostButtonStyle())
                        }
                    }
                }
            }
            Overline(text: "摘要提示詞").padding(.bottom, 8)
            TextEditor(text: $settings.summaryPrompt)
                .font(Fonts.ui(size: 14)).lineSpacing(3)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 7).padding(.vertical, 8)
                .frame(minHeight: 120)
                .background(RoundedRectangle(cornerRadius: 8).fill(Palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Palette.borderStrong, lineWidth: 1))
            Button { settings.resetSummaryPrompt() } label: {
                HStack(spacing: 6) { Icon(.refresh, size: 14); Text("恢復預設") }
            }
            .buttonStyle(GhostButtonStyle())
            .padding(.leading, -8).padding(.top, 6)
            SpeakersSettingsSection(notes: notes).padding(.top, 18)
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "選擇"
        if panel.runModal() == .OK, let url = panel.url { settings.exportFolder = url.path }
    }
}

/// 設定 › 筆記 › 說話者（speakers 第 7、8 條、設計稿 `speakersSection`）：壞檔提示、「我的聲紋」、記住的人清單、說明。
/// 改名、刪除都在那一列就地換成輸入框或確認，不另開對話框。
/// 錯誤：改名擋下的原因顯示在輸入框下；`speakers/` 寫不進去（`speakerSaveError`）顯示在區塊上方。副作用：改名、刪除轉給 `NoteScreen`。
struct SpeakersSettingsSection: View {
    @ObservedObject var notes: NoteScreen
    @State private var editing: Editing?
    @State private var draft = ""
    @State private var renameError: String?
    @FocusState private var fieldFocused: Bool

    enum Editing: Equatable {
        case deleteMe
        case rename(String)
        case delete(String)
    }

    /// `editing`、`draft`、`renameError` 只給截圖模式指定畫面狀態。
    init(notes: NoteScreen, editing: Editing? = nil, draft: String = "", renameError: String? = nil) {
        self.notes = notes
        _editing = State(initialValue: editing)
        _draft = State(initialValue: draft)
        _renameError = State(initialValue: renameError)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Overline(text: "說話者").padding(.bottom, 8)
            if let err = notes.speakerSaveError {
                Text(err).font(Fonts.ui(size: 12)).foregroundStyle(Palette.rec).padding(.bottom, 8)
            }
            brokenNotice
            SettingsGroup { meRow }
            Overline(text: "記住的人").padding(.top, 2).padding(.bottom, 8)
            if notes.knownPeople.people.isEmpty {
                Text("還沒有記住的人。在逐字稿替說話者改名，就會記住他的聲紋。")
                    .font(Fonts.ui(size: 13)).foregroundStyle(Palette.fg3).padding(.bottom, 16)
            } else {
                SettingsGroup {
                    ForEach(notes.knownPeople.people) { person in personRow(person) }
                }
            }
            Text("聲紋只存在這台 Mac，是代表聲音特徵的數字，不含錄音。")
                .font(Fonts.ui(size: 12)).foregroundStyle(Palette.fg3)
        }
    }

    /// 壞檔提示（第 7 條），按「知道了」才消失。
    @ViewBuilder
    private var brokenNotice: some View {
        let lines = [notes.meVoice.brokenNotice ? "我的聲紋資料讀不到，已重新開始學" : nil,
                     notes.knownPeople.brokenNotice ? "記住的人資料讀不到，已清空" : nil].compactMap { $0 }
        if !lines.isEmpty {
            HStack(alignment: .top, spacing: 10) {
                Icon(.alert, size: 15).padding(.top, 2)
                VStack(alignment: .leading, spacing: 0) { ForEach(lines, id: \.self) { Text($0) } }
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("知道了", action: notes.dismissSpeakerNotices).buttonStyle(OutlineButtonStyle())
            }
            .font(Fonts.ui(size: 13, weight: .medium)).foregroundStyle(Palette.warn)
            .padding(.horizontal, 14).padding(.vertical, 12)
            .background(RoundedRectangle(cornerRadius: 12).fill(Palette.warnSoft))
            .padding(.bottom, 12)
        }
    }

    @ViewBuilder
    private var meRow: some View {
        if editing == .deleteMe {
            SettingsRow(title: "刪除我的聲紋？", detail: "刪了之後只從之後的聽寫，以及之後改給「我」的段重新學，歷史錄音不再補算。") {
                Button("取消") { editing = nil }.buttonStyle(GhostButtonStyle())
                Button("刪除") { notes.deleteMeVoice(); editing = nil }.buttonStyle(DangerFillButtonStyle())
            }
        } else {
            SettingsRow(title: "我的聲紋", detail: notes.meVoice.statusText) {
                Button("刪除我的聲紋") { editing = .deleteMe }.buttonStyle(GhostButtonStyle(danger: true))
            }
        }
    }

    @ViewBuilder
    private func personRow(_ person: KnownPerson) -> some View {
        switch editing {
        case .rename(person.id):
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    FieldBox(focused: fieldFocused) {
                        TextField("", text: $draft, prompt: Text("名字").foregroundColor(Palette.fg4))
                            .textFieldStyle(.plain).font(Fonts.ui(size: 14)).foregroundStyle(Palette.fg)
                            .focused($fieldFocused)
                            .onSubmit { commitRename(person) }
                    }
                    Button("取消") { editing = nil }.buttonStyle(GhostButtonStyle())
                    Button("確定") { commitRename(person) }.buttonStyle(PrimaryButtonStyle(small: true))
                }
                if let renameError {
                    Text(renameError).font(Fonts.ui(size: 12)).foregroundStyle(Palette.rec)
                }
            }
            .padding(.vertical, 13)
            .onAppear { fieldFocused = true }
            .onChange(of: draft) { _, _ in renameError = nil }
        case .delete(person.id):
            SettingsRow(title: "刪除「\(person.name)」？", detail: "他的聲紋會一起刪掉；已經存下的筆記裡的名字不變。") {
                Button("取消") { editing = nil }.buttonStyle(GhostButtonStyle())
                Button("刪除") { notes.deletePerson(person.id); editing = nil }.buttonStyle(DangerFillButtonStyle())
            }
        default:
            SettingsRow(title: person.name, detail: "最後出現 \(Self.dayText(person.lastSeen))") {
                Button("改名") { draft = person.name; renameError = nil; editing = .rename(person.id) }
                    .buttonStyle(GhostButtonStyle())
                Button("刪除") { editing = .delete(person.id) }.buttonStyle(GhostButtonStyle(danger: true))
            }
        }
    }

    private func commitRename(_ person: KnownPerson) {
        if let problem = notes.renamePerson(person.id, to: draft) { renameError = problem } else { editing = nil }
    }

    /// 最後出現日期：「11/30」，不是今年的加年份。
    private static func dayText(_ date: Date) -> String {
        let cal = Calendar.current
        let c = cal.dateComponents([.year, .month, .day], from: date)
        let sameYear = c.year == cal.component(.year, from: Date())
        return sameYear ? "\(c.month!)/\(c.day!)" : "\(c.year!)/\(c.month!)/\(c.day!)"
    }
}

/// 設定 › 模型提供者（T38）：預設提供者（無／Codex／Claude Code／Antigravity）；每一家顯示狀態、路徑、模型、測試鈕。
/// 打開分類時只檢查執行檔在不在、找到就背景抓模型清單，不自動送測試；改了路徑馬上重新檢查、重抓清單。
/// 模型從清單選、不再手填（驗收修正 1-A，T38 原本寫可以手填）。
struct ProviderSettingsView: View {
    @ObservedObject var notes: NoteScreen
    @ObservedObject var settings: NoteSettings
    @State private var found: [ProviderKind: String] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsTitle(title: "模型提供者", desc: "只送逐字稿和你的重點文字，錄音永遠不離開這台電腦。第一次用某一家前會先問你。")
            SettingsGroup {
                providerHeader(nil)
                ForEach(ProviderKind.allCases, id: \.self) { kind in providerBlock(kind) }
            }
        }
        .task {
            for kind in ProviderKind.allCases { await check(kind) }
        }
    }

    private func providerHeader(_ kind: ProviderKind?) -> some View {
        Button { settings.defaultProvider = kind } label: {
            HStack(spacing: 12) {
                RadioDot(on: settings.defaultProvider == kind)
                VStack(alignment: .leading, spacing: 1) {
                    Text(kind?.displayName ?? "無").font(Fonts.ui(size: 14, weight: .medium)).foregroundStyle(Palette.fg)
                    if kind == nil { Text("不產生摘要，也不能問答").font(Fonts.ui(size: 12)).foregroundStyle(Palette.fg3) }
                }
                Spacer()
            }
            .padding(.vertical, 13).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func providerBlock(_ kind: ProviderKind) -> some View {
        let status = notes.providerStatus(kind)
        let config = settings.config(kind)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Button { settings.defaultProvider = kind } label: {
                    HStack(spacing: 12) {
                        RadioDot(on: settings.defaultProvider == kind)
                        Text(kind.displayName).font(Fonts.ui(size: 14, weight: .medium)).foregroundStyle(Palette.fg)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // 測試中每秒更新已經等了幾秒（驗收修正 1-C）
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Tag(text: status.text(now: ProcessInfo.processInfo.systemUptime), kind: tagKind(status))
                }
            }
            .padding(.top, 13)
            VStack(alignment: .leading, spacing: 8) {
                // 找不到執行檔時路徑是空的、可以手填
                CommitTextField(placeholder: "執行檔路徑", value: config.path ?? found[kind] ?? "", monospaced: true) { text in
                    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard t != (config.path ?? found[kind] ?? "") else { return }
                    settings.setPath(kind, t)
                    Task { await check(kind, configChanged: true) }
                }
                HStack(spacing: 8) {
                    modelMenu(kind, saved: config.model)
                    Button("測試") { Task { await notes.testProvider(kind) } }
                        .buttonStyle(OutlineButtonStyle())
                        .disabled(status.isTesting)
                }
                if let note = ProviderModelMenu.note(catalog: notes.modelCatalogs[kind]) {
                    Text(note).font(Fonts.ui(size: 12)).foregroundStyle(Palette.fg3)
                }
            }
            .padding(.leading, 28).padding(.top, 10).padding(.bottom, 14)
        }
    }

    /// 模型下拉選單：第一項「CLI 預設」，下面是該家的清單；讀取中顯示「讀取模型清單…」、不能選。
    /// 換模型等同改設定：清掉該家的測試結果（`configChanged`）。
    private func modelMenu(_ kind: ProviderKind, saved: String?) -> some View {
        let catalog = notes.modelCatalogs[kind]
        return Menu {
            ForEach(Array(ProviderModelMenu.options(catalog: catalog, saved: saved).enumerated()), id: \.offset) { _, option in
                Button {
                    guard option.value != saved else { return }
                    settings.setModel(kind, option.value)
                    Task { await check(kind, configChanged: true) }
                } label: {
                    if option.value == saved { Label(option.title, systemImage: "checkmark") } else { Text(option.title) }
                }
            }
        } label: {
            FieldBox {
                Icon(.cpu, size: 14).foregroundStyle(Palette.fg3)
                Text(ProviderModelMenu.title(catalog: catalog, saved: saved))
                    .font(Fonts.ui(size: 14)).foregroundStyle(catalog == .loading ? Palette.fg3 : Palette.fg)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Icon(.chevronDown, size: 14).foregroundStyle(Palette.fg3)
            }
            .contentShape(Rectangle())
        }
        // `.borderlessButton` 會吃掉自訂 label 的框線與箭頭；用 button 樣式加 plain 才照原樣畫
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .disabled(catalog == .loading)
        .help("模型清單從這家 CLI 拉，第一項是 CLI 預設")
    }

    private func tagKind(_ s: ProviderStatus) -> Tag.Kind {
        switch s {
        case .notFound: .warn
        case .foundUntested, .testing: .plain
        case .testSucceeded: .ok
        case .testFailed: .rec
        }
    }

    private func check(_ kind: ProviderKind, configChanged: Bool = false) async {
        let url = await notes.checkExecutable(kind, configChanged: configChanged)
        found[kind] = url?.path
        notes.loadModels(kind, executable: url)
    }
}

/// 刪除筆記的確認（筆記頁右鍵；跟設定、改正對話框同一套樣式）。
struct DeleteNoteDialog: View {
    let title: String
    let delete: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("要刪除這份筆記嗎？").font(Fonts.ui(size: 20, weight: .semibold)).foregroundStyle(Palette.fg).padding(.bottom, 4)
            Text("「\(title)」的逐字稿、重點、摘要和錄音都會一起刪掉，不能復原。\(NoteWindowManager.deleteSpeakersLine)")
                .font(Fonts.ui(size: 13)).foregroundStyle(Palette.fg3).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Spacer()
                Button("取消", action: cancel).buttonStyle(SecondaryButtonStyle())
                Button("刪除", action: delete).buttonStyle(DestructiveButtonStyle())
            }
            .padding(.top, 18)
        }
        .padding(28)
        .frame(width: 440)
        .background(Palette.surface)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .shadow(color: .black.opacity(0.35), radius: 30, y: 24)
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.black.opacity(0.1), lineWidth: 0.5))
    }
}

/// 設計稿 `.btn.sm.dangerfill`：紅底白字的小按鈕（設定裡就地確認刪除）。
private struct DangerFillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Fonts.ui(size: 13, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 10).frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 8).fill(Palette.rec))
            .opacity(configuration.isPressed ? 0.85 : 1)
            .contentShape(Rectangle())
    }
}

private struct DestructiveButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Fonts.ui(size: 14, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 14).frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 8).fill(Palette.rec))
            .opacity(configuration.isPressed ? 0.85 : 1)
            .contentShape(Rectangle())
    }
}
