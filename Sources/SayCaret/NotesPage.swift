import AppKit
import SayCaretCore
import SwiftUI

/// 筆記頁要回到 app 層的動作。
struct NotesPageActions {
    /// 頁首「開始筆記／結束筆記」。
    var toggleNote: () -> Void
    /// 點橫幅、清單的一份：筆記視窗拉到前面並拿到焦點（T6、T42）。
    var openNote: (String, WindowRouter.NoteWindowEntry) -> Void
    /// 右鍵「刪除」：主視窗跳確認對話框。
    var requestDelete: (Note) -> Void
}

/// 主視窗「筆記」頁（設計稿版面 A、CONTRACT 2.8、PRD T42）：頁首開始鍵、錄音中橫幅、全部筆記清單、空狀態。
/// 錯誤：整理失敗等狀態顯示在每一列的標籤上；某一份的操作沒做成（接手失敗等）顯示在那一列；
/// 不屬於某一份的錯誤（套用保留期失敗）顯示在頁首下的提示條。副作用：只透過 `actions` 回報。
struct NotesPageView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var notes: NoteScreen
    let actions: NotesPageActions

    var body: some View {
        let content = NoteListContent(notes: notes.notes)
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                if let err = notes.pageError { ErrorBanner(text: err).padding(.bottom, 16) }
                if let recording = content.recording { banner(recording) }
                if content.recording == nil, let empty = content.emptyText {
                    // 完全沒有筆記、也沒在錄：整頁空狀態，PRD 只寫「還沒有筆記」（樣式照聽寫頁的標題行）
                    Text(empty).font(Fonts.ui(size: 15, weight: .semibold)).foregroundStyle(Palette.fg)
                        .frame(maxWidth: .infinity).padding(.vertical, 60)
                } else {
                    Overline(text: "全部筆記").padding(.bottom, 6)
                    if content.rest.isEmpty, let empty = content.emptyText {
                        Text(empty).font(Fonts.ui(size: 14)).foregroundStyle(Palette.fg3)
                            .frame(maxWidth: .infinity).padding(.vertical, 40)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(content.rest.enumerated()), id: \.element.id) { i, note in
                                if i > 0 { Rectangle().fill(Palette.border).frame(height: 1) }
                                NoteRow(note: note, live: notes.live(note.id)) { actions.openNote(note.id, .notesPageList) }
                                    .contextMenu {
                                        Button("刪除", role: .destructive) { actions.requestDelete(note) }
                                            .disabled(!NoteStatusText.canDelete(note))
                                    }
                            }
                        }
                        .background(Palette.surface)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Palette.border, lineWidth: 1))
                    }
                }
            }
            .padding(EdgeInsets(top: 36, leading: 44, bottom: 32, trailing: 44))
        }
    }

    private var header: some View {
        let button = NoteKeyLabel.pageHeaderButton(recording: notes.isRecording, key: model.settings.noteKeyName)
        return HStack(alignment: .bottom, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("筆記").font(Fonts.title(30)).tracking(-0.3).foregroundStyle(Palette.fg)
                Text("錄會議和口述，邊講邊出字，錄完自動摘要。").font(Fonts.ui(size: 14)).foregroundStyle(Palette.fg3)
            }
            Spacer()
            Button(action: actions.toggleNote) {
                HStack(spacing: 6) {
                    Icon(notes.isRecording ? .stop : .note, size: 15)
                    Text(button.title)
                    // 筆記快捷鍵未設定時不畫鍵帽（PRD 四處之一）
                    if let key = button.key {
                        Text(key).font(Fonts.ui(size: 11, weight: .semibold))
                            .padding(.horizontal, 5).frame(minWidth: 18, minHeight: 18)
                            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Palette.onPrimary.opacity(0.3), lineWidth: 1))
                    }
                }
            }
            .buttonStyle(PrimaryButtonStyle())
        }
        .padding(.bottom, 20)
    }

    /// 錄音中的橫幅（設計稿 `.live-banner`）：標題、軌道文字、計時、「打開」；點橫幅本體跟點「打開」一樣。
    private func banner(_ note: Note) -> some View {
        let tracks = notes.recording?.tracks ?? .both
        let trackText = switch tracks {
        case .both: "錄音中 · 我和對方兩軌"
        case .meOnly: "錄音中 · 只錄麥克風"
        case .themOnly: "錄音中 · 只錄電腦聲音"
        }
        return HStack(spacing: 14) {
            MiniWave()
            VStack(alignment: .leading, spacing: 0) {
                Text(notes.recording?.title ?? note.title).font(Fonts.ui(size: 14, weight: .semibold)).foregroundStyle(Palette.fg)
                Text(trackText).font(Fonts.ui(size: 12)).foregroundStyle(Palette.fg3)
            }
            Spacer()
            Text(CapsuleRules.timerText(seconds: notes.timelineSec))
                .font(Fonts.ui(size: 14, weight: .semibold).monospacedDigit()).foregroundStyle(Palette.fg)
            Button("打開") { actions.openNote(note.id, .notesPageBanner) }.buttonStyle(OutlineButtonStyle())
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
        .background(RoundedRectangle(cornerRadius: 16).fill(Palette.rec.opacity(0.07)).background(RoundedRectangle(cornerRadius: 16).fill(Palette.surface)))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Palette.rec.opacity(0.22), lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 16))
        .onTapGesture { actions.openNote(note.id, .notesPageBanner) }
        .padding(.bottom, 20)
    }
}

/// 清單的一列（設計稿 `.nrow`）：圖示方塊、標題、日期時間與長度、摘要標記、狀態標籤。
private struct NoteRow: View {
    let note: Note
    let live: NoteLiveState
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 14) {
            Icon(.note, size: 18).foregroundStyle(Palette.fg2)
                .frame(width: 36, height: 36)
                .background(RoundedRectangle(cornerRadius: 10).fill(Palette.sec))
            VStack(alignment: .leading, spacing: 0) {
                Text(note.title).font(Fonts.ui(size: 14, weight: .semibold)).foregroundStyle(Palette.fg).lineLimit(1)
                Text("\(NoteTime.listDate(note.createdAt, now: Date(), calendar: .current)) · \(NoteTime.format(note.durationSec))")
                    .font(Fonts.ui(size: 12)).foregroundStyle(Palette.fg3)
                if let err = live.actionError {
                    Text(err).font(Fonts.ui(size: 12)).foregroundStyle(Palette.rec).lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let badge = NoteStatusText.summaryBadge(note, generating: live.summarizing) {
                Tag(text: badge, kind: .accent)
            }
            if let p = NoteStatusText.listProgress(note, phase: live.phase, refreshing: live.refreshing) {
                ZStack(alignment: .leading) {
                    Capsule().fill(Palette.sec)
                    GeometryReader { g in Capsule().fill(Palette.fg3).frame(width: g.size.width * Double(p) / 100) }
                }
                .frame(width: 64, height: 4)
            }
            Tag(text: NoteStatusText.list(note, phase: live.phase, refreshing: live.refreshing), kind: statusKind)
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
        .background(hovering ? Palette.sunken : .clear)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(perform: open)
    }

    private var statusKind: Tag.Kind {
        if live.refreshing { return .plain }
        return switch note.status {
        case .recording, .finalizing: .plain
        case .done: note.finalizeError != nil ? .rec : note.interrupted ? .warn : .ok
        }
    }
}

/// 設計稿 `.mini-wave`：5 根紅色小條上下跳（1 秒一輪，各差 0.15 秒）。
struct MiniWave: View {
    var body: some View {
        TimelineView(.animation) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2) {
                ForEach(0..<5, id: \.self) { i in
                    let phase = (t - Double(i) * 0.15).truncatingRemainder(dividingBy: 1) / 1
                    RoundedRectangle(cornerRadius: 2).fill(Palette.rec)
                        .frame(width: 2.5, height: 5 + 11 * (0.5 - 0.5 * cos(phase * 2 * .pi)))
                }
            }
            .frame(height: 18)
        }
    }
}
