import AppKit
import AVFoundation
import SayCaretCore
import SwiftUI

/// 點逐字稿時間從那裡播放那一軌（T43）。錯誤：開檔或播放失敗 → `lastError`（逐字稿上方顯示）。副作用：播放音訊。
@MainActor
final class NotePlayer: ObservableObject {
    @Published private(set) var lastError: String?
    private var player: AVAudioPlayer?

    func play(url: URL, from sec: Double) {
        do {
            let p = try AVAudioPlayer(contentsOf: url)
            p.currentTime = min(max(sec, 0), max(p.duration - 0.1, 0))
            guard p.play() else { throw CocoaError(.fileReadUnknown) }
            player?.stop()
            player = p
            lastError = nil
        } catch {
            AppLog.write("筆記錄音播不出來（\(url.lastPathComponent)）：\(error)")
            lastError = "錄音播不出來"
        }
    }

    func stop() {
        player?.stop()
        player = nil
    }
}

private struct BottomMarkerKey: PreferenceKey {
    static let defaultValue: CGFloat = .infinity
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// 逐字稿上方的說話者提示行（speakers 第 10 條，`NoteRefresh.notice`）；`isProblem`＝失敗（警告圖示），否則是舊筆記的提示。
struct SpeakerNoticeLine: Equatable {
    let text: String
    let refreshLink: Bool
    /// 連結不能按的原因：反灰、連結字後面加「（原因）」，同「…」選單（第 9 條）。
    var linkDisabledReason: String? = nil
    let isProblem: Bool
}

/// 點說話者名字的選單與動作（speakers 第 6 條）。`menu` 回 nil＝這段不能點（錄音中、整理中、只標「我／對方」）。
struct TranscriptSpeakerActions {
    var menu: (Int) -> SpeakerMenu? = { _ in nil }
    /// 選單項目的顯示名字：`.me`＝「我」、`.speaker(id)`＝那位的顯示名字、`.new`＝「新的說話者」。
    var targetName: (SpeakerTarget) -> String = { _ in "" }
    var rename: (Int) -> Void = { _ in }
    var merge: (Int, SpeakerTarget) -> Void = { _, _ in }
    var reassign: (Int, SpeakerTarget) -> Void = { _, _ in }
    /// 提示行的「重新整理」連結（先確認）。
    var refresh: () -> Void = {}
}

/// 逐字稿分頁（2.5）：每段一行「[03:12] 我：…」、灰字、自動捲到最新（往上捲就停，捲回最底才恢復，T21）、點時間播放。
/// 分好人的筆記每段標說話者、各自的顏色，點名字出選單（speakers 第 6、12 條）。
struct TranscriptView: View {
    let rows: [NoteTranscriptRow]
    let recording: Bool
    let phaseText: String?
    let percent: Int?
    let notice: String?
    var speakerNotice: SpeakerNoticeLine?
    var speakers = TranscriptSpeakerActions()
    let audioExpired: Bool
    let canPlay: (Note.Track) -> Bool
    let play: (Note.Track, Double) -> Void
    let playerError: String?
    let emptyText: String?

    @State private var stuckToBottom = true
    private let bottomID = "transcript-bottom"

    var body: some View {
        GeometryReader { outer in
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if let phaseText { organizing(phaseText) }
                        if let speakerNotice { speakerNoticeLine(speakerNotice) }
                        if let notice { banner(notice, tint: Palette.accent) }
                        if let playerError { banner(playerError, tint: Palette.rec) }
                        if audioExpired && !rows.isEmpty { banner("錄音已過期，時間不能點", tint: Palette.fg3) }
                        if recording { Text("會後會重新整理逐字稿").font(Fonts.ui(size: 12)).foregroundStyle(Palette.fg4)
                            .frame(maxWidth: .infinity).padding(.top, 4).padding(.bottom, 8) }
                        if rows.isEmpty, let emptyText {
                            Text(emptyText).font(Fonts.ui(size: 14)).foregroundStyle(Palette.fg3)
                                .frame(maxWidth: .infinity).padding(.top, 40)
                        }
                        ForEach(rows) { row in
                            TranscriptLine(row: row, menu: row.segment.flatMap(speakers.menu), speakers: speakers,
                                           playable: !row.isLive && canPlay(row.track), play: { play(row.track, row.startSec) })
                        }
                        Color.clear.frame(height: 1).id(bottomID)
                            .background(GeometryReader { g in
                                Color.clear.preference(key: BottomMarkerKey.self, value: g.frame(in: .named("transcript")).minY)
                            })
                    }
                    .padding(.horizontal, 22).padding(.vertical, 16)
                }
                .coordinateSpace(name: "transcript")
                .onPreferenceChange(BottomMarkerKey.self) { minY in
                    // 標記在可視範圍底部附近（24 點內）算捲在最底
                    stuckToBottom = minY <= outer.size.height + 24
                }
                .onChange(of: rows) { _, _ in
                    guard stuckToBottom, recording else { return }
                    proxy.scrollTo(bottomID, anchor: .bottom)
                }
            }
        }
    }

    private func organizing(_ text: String) -> some View {
        HStack(spacing: 10) {
            Icon(.refresh, size: 14)
            Text(text)
            ZStack(alignment: .leading) {
                Capsule().fill(Palette.sec)
                if let percent {
                    GeometryReader { g in Capsule().fill(Palette.accent).frame(width: g.size.width * Double(percent) / 100) }
                }
            }
            .frame(height: 4)
        }
        .font(Fonts.ui(size: 13)).foregroundStyle(Palette.fg2)
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Palette.sunken))
        .padding(.bottom, 14)
    }

    private func banner(_ text: String, tint: Color) -> some View {
        Text(text).font(Fonts.ui(size: 12)).foregroundStyle(tint)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 10)
    }

    /// 設計稿 `.sp-notice`：最多一行，放不下就截掉。
    private func speakerNoticeLine(_ n: SpeakerNoticeLine) -> some View {
        HStack(spacing: 8) {
            Icon(n.isProblem ? .alert : .info, size: 14).foregroundStyle(n.isProblem ? Palette.warn : Palette.fg3)
            Text(n.text).lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
            if n.refreshLink {
                Button(n.linkDisabledReason.map { "重新整理（\($0)）" } ?? "重新整理", action: speakers.refresh)
                    .buttonStyle(.plain).disabled(n.linkDisabledReason != nil)
                    .font(Fonts.ui(size: 12, weight: .semibold))
                    .foregroundStyle(n.linkDisabledReason == nil ? Palette.accent : Palette.fg4).fixedSize()
            }
        }
        .font(Fonts.ui(size: 12)).foregroundStyle(Palette.fg2)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10).fill(Palette.sunken))
        .padding(.bottom, 14)
    }
}

/// 逐字稿的一行（設計稿 `.tr`）：時間、標籤、氣泡。「我」用 accent，其他說話者用說話者表的顏色，沒分說話者的「對方」用 them。
private struct TranscriptLine: View {
    let row: NoteTranscriptRow
    let menu: SpeakerMenu?
    let speakers: TranscriptSpeakerActions
    let playable: Bool
    let play: () -> Void
    @State private var hovering = false

    private var colors: (fg: Color, soft: Color) {
        if row.isMe { return (Palette.accent, Palette.meSoft) }
        if let i = row.colorIndex { return Palette.speaker(i) }
        return (Palette.them, Palette.themSoft)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Button(action: play) {
                Text(NoteTime.format(row.startSec)).font(Fonts.ui(size: 12).monospacedDigit())
            }
            .buttonStyle(TimestampStyle(enabled: playable))
            .disabled(!playable)
            .frame(width: 44, alignment: .leading)
            .help(playable ? "從這裡重聽" : (row.isLive ? "" : "錄音已過期"))
            VStack(alignment: .leading, spacing: 3) {
                label
                HStack(spacing: 0) {
                    Text(row.text).foregroundStyle(row.isLive ? Palette.fg4 : Palette.fg)
                    if row.isLive { Text(" …").foregroundStyle(Palette.fg4) }
                }
                .font(Fonts.ui(size: 15))
                .lineSpacing(4)
                .textSelection(.enabled)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 12).fill(colors.soft))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.bottom, 12)
        .onHover { hovering = $0 }
    }

    @ViewBuilder
    private var label: some View {
        let text = Text(row.label).font(Fonts.ui(size: 12, weight: .semibold)).foregroundStyle(colors.fg)
        if let menu, let segment = row.segment {
            // 設計稿 `.who.pick`：滑過這一行出現小箭頭、滑過名字有底色
            Menu {
                if menu.canRename {
                    Button("改名…") { speakers.rename(segment) }
                    Menu("合併到") {
                        ForEach(menu.mergeTargets, id: \.self) { t in
                            Button(speakers.targetName(t)) { speakers.merge(segment, t) }
                        }
                    }
                }
                Menu("這一段改成") {
                    ForEach(menu.reassignTargets, id: \.self) { t in
                        Button(speakers.targetName(t)) { speakers.reassign(segment, t) }
                    }
                }
            } label: {
                SpeakerPickLabel(text: text, tint: colors.fg, rowHovering: hovering)
            }
            // `.borderlessButton` 會吃掉自訂 label 的底色與箭頭；用 button 樣式加 plain 才照原樣畫
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        } else {
            text
        }
    }
}

private struct SpeakerPickLabel: View {
    let text: Text
    let tint: Color
    let rowHovering: Bool
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 2) {
            text
            Icon(.chevronDown, size: 10).foregroundStyle(tint).opacity(rowHovering || hovering ? 1 : 0)
        }
        .padding(.horizontal, 4).frame(height: 18)
        .background(RoundedRectangle(cornerRadius: 5).fill(hovering ? Palette.hover : .clear))
        .padding(.leading, -4)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

/// `.tr .ts`：灰色小字，滑過變主色；過期時不能點。
private struct TimestampStyle: ButtonStyle {
    let enabled: Bool
    func makeBody(configuration: Configuration) -> some View {
        TimestampBody(configuration: configuration, enabled: enabled)
    }

    private struct TimestampBody: View {
        let configuration: Configuration
        let enabled: Bool
        @State private var hovering = false
        var body: some View {
            configuration.label
                .foregroundStyle(enabled && hovering ? Palette.accent : Palette.fg4)
                .onHover { hovering = $0 }
        }
    }
}

// MARK: - Markdown（摘要、問答答案：標題、清單、粗體即可，2.7）

struct MarkdownText: View {
    let text: String
    var bodySize: CGFloat = 14

    private enum Block: Identifiable {
        case heading(String), bullet(String), todo(String), paragraph(String)
        var id: String {
            switch self {
            case .heading(let s): "h\(s)"
            case .bullet(let s): "b\(s)"
            case .todo(let s): "t\(s)"
            case .paragraph(let s): "p\(s)"
            }
        }
    }

    private var blocks: [(Int, Block)] {
        var out: [Block] = []
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") {
                out.append(.heading(line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)))
            } else if line.hasPrefix("- [ ]") || line.hasPrefix("- [x]") {
                out.append(.todo(String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)))
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                out.append(.bullet(String(line.dropFirst(2))))
            } else {
                out.append(.paragraph(line))
            }
        }
        return Array(out.enumerated()).map { ($0.offset, $0.element) }
    }

    private func inline(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(blocks, id: \.0) { _, block in
                switch block {
                case .heading(let s):
                    Text(inline(s)).font(Fonts.ui(size: bodySize, weight: .semibold)).foregroundStyle(Palette.fg)
                        .padding(.top, 12)
                case .bullet(let s):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•").foregroundStyle(Palette.fg3)
                        Text(inline(s)).foregroundStyle(Palette.fg2)
                    }
                    .font(Fonts.ui(size: bodySize)).lineSpacing(3)
                case .todo(let s):
                    HStack(alignment: .top, spacing: 10) {
                        RoundedRectangle(cornerRadius: 5).strokeBorder(Palette.fg4, lineWidth: 1.5).frame(width: 16, height: 16)
                            .padding(.top, 3)
                        Text(inline(s)).foregroundStyle(Palette.fg2)
                    }
                    .font(Fonts.ui(size: bodySize)).lineSpacing(3)
                case .paragraph(let s):
                    Text(inline(s)).font(Fonts.ui(size: bodySize)).foregroundStyle(Palette.fg2).lineSpacing(3)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }
}

/// 三個跳動小點（設計稿 `.bounce`：灰字、問答等待）。
struct GrayBounce: View {
    var body: some View {
        TimelineView(.animation) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2) {
                ForEach(0..<3, id: \.self) { i in
                    let phase = (t - Double(i) * 0.15).truncatingRemainder(dividingBy: 1.2) / 1.2
                    let up = phase < 0.6 ? sin(phase / 0.6 * .pi) : 0
                    Circle().fill(Palette.fg4).frame(width: 3, height: 3).opacity(0.5 + 0.5 * up).offset(y: -3 * up)
                }
            }
        }
    }
}
