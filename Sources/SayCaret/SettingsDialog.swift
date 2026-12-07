import AppKit
import SayCaretCore
import SwiftUI

/// 設定對話框要呼叫的動作（AppController 提供）。
struct SettingsActions {
    var editShortcut: (ShortcutRole) -> Void
    var resetShortcuts: () -> Void
    var selectMic: (MicSelection?) -> Void
    var toggleLoginItem: () -> Void
    var setAppearance: (AppearanceSetting) -> Void
    var openLogs: () -> Void
}

/// 蓋在主視窗上的設定對話框（PRD 設定對話框）：860×580，左邊分類清單，右上關閉鈕。
struct SettingsDialog: View {
    @ObservedObject var model: AppModel
    @ObservedObject var notes: NoteScreen
    @ObservedObject var noteSettings: NoteSettings
    @ObservedObject var window: MainWindowState
    let actions: SettingsActions
    let category: SettingsCategory
    /// 關閉對話框（跟 Esc、點遮罩、⌘W 同一條：會取消正在錄的快捷鍵）。
    let close: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Overline(text: "設定").padding(.horizontal, 8).padding(.top, 4).padding(.bottom, 6)
                ForEach(SettingsCategory.allCases, id: \.self) { c in
                    NavItem(icon: c.icon, title: c.title, selected: c == category) { window.settings = c }
                }
                Spacer()
            }
            .padding(.vertical, 18).padding(.horizontal, 10)
            .frame(width: 196)
            .background(Palette.win)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) { content }
                    .padding(.horizontal, 32).padding(.vertical, 28)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .overlay(alignment: .topTrailing) {
                IconButton(icon: .x, size: 16, help: "關閉", action: close).padding(14)
            }
            .background(Palette.surface)
        }
        .frame(width: 860, height: 580)
        .background(Palette.surface)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .shadow(color: .black.opacity(0.35), radius: 30, y: 24)
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.black.opacity(0.1), lineWidth: 0.5))
    }

    @ViewBuilder
    private var content: some View {
        switch category {
        case .general: general
        case .shortcuts: shortcuts
        case .microphone: microphone
        case .notes: NotesSettingsView(settings: noteSettings, notes: notes)
        case .provider: ProviderSettingsView(notes: notes, settings: noteSettings)
        case .about: about
        }
    }

    private func title(_ t: String, _ desc: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(t).font(Fonts.ui(size: 20, weight: .semibold)).foregroundStyle(Palette.fg)
            if let desc { Text(desc).font(Fonts.ui(size: 14)).foregroundStyle(Palette.fg3) }
        }
        .padding(.bottom, 18)
    }

    // MARK: 一般

    private var general: some View {
        VStack(alignment: .leading, spacing: 0) {
            title("一般", "SayCaret 住在選單列；開著視窗時也會出現在 Dock。")
            SettingsGroup {
                SettingsRow(title: "開機時自動啟動", detail: nil) {
                    ToggleSwitch(isOn: model.loginItemEnabled, action: actions.toggleLoginItem)
                } below: {
                    if let err = model.loginItemError {
                        Text(err).font(Fonts.ui(size: 12)).foregroundStyle(Palette.rec)
                    }
                }
                SettingsRow(title: "外觀", detail: "跟著系統，或固定淺色、深色") {
                    Segmented(options: AppearanceSetting.allCases.map { ($0, $0.title) }, selected: model.appearance,
                              select: actions.setAppearance)
                }
            }
        }
    }

    // MARK: 快捷鍵

    private var shortcuts: some View {
        // 筆記錄音中三組都不能編輯（T5）；整理中、產生摘要中照常
        let locked = model.noteRecording != nil
        return VStack(alignment: .leading, spacing: 0) {
            title("快捷鍵", "最多 3 個鍵，要有修飾鍵；三組不能共用任何鍵。")
            SettingsGroup {
                shortcutRow("按住講話", "按住說話，放開就把字打進游標所在的地方", .hold, model.settings.hold.keycapNames)
                shortcutRow("鎖定錄音", "不用一直按著；再按一次或按一下 \(model.holdKeyName) 結束", .lock, model.settings.lock.keycapNames)
                shortcutRow("開始／結束筆記", "按一下開始，再按一下結束；筆記快捷鍵要有一個非修飾鍵", .note, model.settings.note?.keycapNames)
            }
            if locked {
                Text(ShortcutSettings.lockedWhileRecordingMessage)
                    .font(Fonts.ui(size: 12)).foregroundStyle(Palette.warn).padding(.bottom, 10)
            }
            Button(action: actions.resetShortcuts) {
                HStack(spacing: 6) { Icon(.refresh, size: 14); Text("恢復預設") }
            }
            .buttonStyle(GhostButtonStyle())
            .padding(.leading, -8)
            .disabled(model.recording != nil || model.capturing != nil || locked)
        }
    }

    /// `keys` 是 nil＝「未設定」（只有筆記快捷鍵會，讀到衝突的舊設定時），下面寫原因。
    private func shortcutRow(_ name: String, _ detail: String, _ role: ShortcutRole, _ keys: [String]?) -> some View {
        SettingsRow(title: name, detail: detail) {
            if model.capturing == role {
                Text("請按下新的快捷鍵").font(Fonts.ui(size: 13, weight: .semibold)).foregroundStyle(Palette.accent)
            } else if let keys {
                Keycaps(keys: keys)
            } else {
                Text("未設定").font(Fonts.ui(size: 13, weight: .semibold)).foregroundStyle(Palette.fg3)
            }
            Button("編輯") { actions.editShortcut(role) }
                .buttonStyle(GhostButtonStyle())
                .disabled(model.recording != nil || model.capturing != nil || model.noteRecording != nil)
        } below: {
            if let err = model.captureError, err.role == role {
                Text(err.message).font(Fonts.ui(size: 12)).foregroundStyle(Palette.rec)
            } else if role == .note, keys == nil, let reason = model.settings.noteUnsetReason {
                Text(reason).font(Fonts.ui(size: 12)).foregroundStyle(Palette.warn)
            }
        }
    }

    // MARK: 麥克風

    private var microphone: some View {
        VStack(alignment: .leading, spacing: 0) {
            title("麥克風", "選的那支不在時，這次改用系統預設，不會錄不了。")
            SettingsGroup {
                ForEach(Array(StatusMenuContent.micOptions(devices: model.micDevices, selection: model.micSelection).enumerated()),
                        id: \.offset) { _, option in
                    Button { actions.selectMic(option.selection) } label: {
                        SettingsRow(title: option.name, detail: option.selection == nil ? model.defaultInputName.map { "目前是 \($0)" } : nil,
                                    leading: { RadioDot(on: option.selected) }) {
                            if option.isBluetooth { Tag(text: "藍牙", kind: .warn) }
                            if !option.connected { Tag(text: "未連接") }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: 關於

    private var about: some View {
        let status = model.status
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 16) {
                AppIconImage.View(size: 64)
                VStack(alignment: .leading, spacing: 2) {
                    Text("SayCaret").font(Fonts.ui(size: 20, weight: .semibold)).foregroundStyle(Palette.fg)
                    Text("版本 \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "開發版")")
                        .foregroundStyle(Palette.fg3)
                }
            }
            .padding(.bottom, 20)
            SettingsGroup {
                SettingsRow(title: "轉錄模型", detail: "Breeze-ASR-25 · MLX 8-bit · 本機") {
                    HStack(spacing: 6) {
                        StatusDot(color: Palette.dot(status.tone), size: 7)
                        Text(status.statusLine).font(Fonts.ui(size: 12, weight: .semibold)).foregroundStyle(Palette.fg2)
                    }
                }
                SettingsRow(title: "標點模型", detail: "CT-Transformer 中英標點（sherpa-onnx）") { EmptyView() }
                SettingsRow(title: "記錄檔", detail: "~/Library/Logs/SayCaret") {
                    Button(action: actions.openLogs) {
                        HStack(spacing: 6) { Icon(.folder, size: 14); Text("打開記錄檔資料夾") }
                    }
                    .buttonStyle(OutlineButtonStyle())
                } below: {
                    if let err = model.logsError {
                        Text(err).font(Fonts.ui(size: 12)).foregroundStyle(Palette.rec)
                    }
                }
            }
        }
    }
}

extension SettingsCategory {
    var icon: Icon.Name {
        switch self {
        case .general: .settings
        case .shortcuts: .keyboard
        case .microphone: .mic
        case .notes: .note
        case .provider: .cpu
        case .about: .info
        }
    }
}

extension SidebarItem {
    var icon: Icon.Name {
        switch self {
        case .dictation: .mic
        case .notes: .note
        case .vocab: .book
        }
    }
}

/// `.navi`：側欄與設定分類的項目。
struct NavItem: View {
    let icon: Icon.Name
    let title: String
    let selected: Bool
    var recordingDot = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Icon(icon, size: 18).foregroundStyle(selected ? Palette.fg : Palette.fg3)
                Text(title).font(Fonts.ui(size: 14, weight: .medium)).foregroundStyle(selected ? Palette.fg : Palette.fg2)
                Spacer(minLength: 0)
                if recordingDot { StatusDot(color: Palette.rec) }
            }
            .padding(.horizontal, 8).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 7).fill(selected ? Palette.active : hovering ? Palette.hover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// `.s-group`：淺底圓角框，裡面的列之間有分隔線。
struct SettingsGroup<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        VStack(spacing: 0) {
            _VariadicView.Tree(DividedLayout()) { content }
        }
        .padding(.horizontal, 18).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 12).fill(Palette.sunken))
        .padding(.bottom, 16)
    }
}

private struct DividedLayout: _VariadicView_MultiViewRoot {
    func body(children: _VariadicView.Children) -> some View {
        ForEach(Array(children.enumerated()), id: \.offset) { i, child in
            if i > 0 { Rectangle().fill(Palette.border).frame(height: 1) }
            child
        }
    }
}

/// `.s-row`：名稱與說明在左、控制項在右。
struct SettingsRow<Leading: View, Trailing: View, Below: View>: View {
    let title: String
    let detail: String?
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var below: Below

    init(title: String, detail: String?, @ViewBuilder leading: () -> Leading = { EmptyView() },
         @ViewBuilder trailing: () -> Trailing, @ViewBuilder below: () -> Below = { EmptyView() }) {
        self.title = title
        self.detail = detail
        self.leading = leading()
        self.trailing = trailing()
        self.below = below()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 14) {
                leading
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(Fonts.ui(size: 14, weight: .medium)).foregroundStyle(Palette.fg)
                    if let detail { Text(detail).font(Fonts.ui(size: 12)).foregroundStyle(Palette.fg3) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                trailing
            }
            below
        }
        .padding(.vertical, 13)
    }
}

/// `.seg`：分段選擇。
struct Segmented<T: Hashable>: View {
    let options: [(T, String)]
    let selected: T
    let select: (T) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.0) { value, title in
                Button { select(value) } label: {
                    Text(title)
                        .font(Fonts.ui(size: 13, weight: .medium))
                        .foregroundStyle(value == selected ? Palette.fg : Palette.fg3)
                        .padding(.horizontal, 10).padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 6).fill(value == selected ? Palette.surface : .clear)
                            .shadow(color: .black.opacity(value == selected ? 0.08 : 0), radius: 1, y: 1))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 9).fill(Palette.sec))
    }
}

/// 改正對話框（PRD 改正對話框）：跟設定對話框同一套樣式；開著時主視窗其他地方不能操作，點外面不會關，Esc＝取消。
struct CorrectionDialog: View {
    let entry: HistoryEntry
    let save: (String) -> Void
    let cancel: () -> Void
    @State private var text: String
    @FocusState private var focused: Bool

    init(entry: HistoryEntry, save: @escaping (String) -> Void, cancel: @escaping () -> Void) {
        self.entry = entry
        self.save = save
        self.cancel = cancel
        _text = State(initialValue: entry.displayText)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("改正文字").font(Fonts.ui(size: 20, weight: .semibold)).foregroundStyle(Palette.fg).padding(.bottom, 4)
            Text("原本的轉錄：\(entry.text.isEmpty ? DictationFeed.placeholder : entry.text)")
                .font(Fonts.ui(size: 13)).foregroundStyle(Palette.fg3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 14)
            TextEditor(text: $text)
                .font(Fonts.ui(size: 14))
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 7).padding(.vertical, 8)
                .frame(minHeight: 120, maxHeight: 220)
                .background(RoundedRectangle(cornerRadius: 8).fill(Palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(focused ? Palette.fg4 : Palette.borderStrong, lineWidth: focused ? 2 : 1))
                .focused($focused)
            HStack(spacing: 8) {
                Spacer()
                Button("取消", action: cancel).buttonStyle(SecondaryButtonStyle())
                Button("儲存") { save(text) }.buttonStyle(PrimaryButtonStyle())
            }
            .padding(.top, 18)
        }
        .padding(28)
        .frame(width: 520)
        .background(Palette.surface)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .shadow(color: .black.opacity(0.35), radius: 30, y: 24)
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.black.opacity(0.1), lineWidth: 0.5))
        .onAppear { focused = true }
    }
}
