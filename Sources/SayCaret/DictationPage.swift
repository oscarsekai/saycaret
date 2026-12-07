import AppKit
import AVFoundation
import SayCaretCore
import SwiftUI

/// 歷史清單的畫面端（lean-memory 第 8 條）：維護邏輯在 Core 的 `HistoryList`，這裡只把結果放到主執行緒的
/// `AppModel.history` 與 `withAudio` 顯示。啟動時背景整批讀一次；之後存一筆、改正、到期刪音檔寫完只更新那一筆。
/// 讀檔、檢查錄音檔都在背景佇列做（序列的，所以啟動的整批讀一定排在到期刪音檔之前）。
/// 錯誤：寫入失敗由呼叫端轉成 `historyError`（聽寫頁紅色提示）。副作用：讀寫歷史檔。
@MainActor
final class HistoryLibrary: ObservableObject {
    let list: HistoryList
    private let model: AppModel
    private let queue = DispatchQueue(label: "saycaret.history", qos: .utility)
    /// 錄音檔還在的紀錄。
    @Published private(set) var withAudio: Set<String> = []

    init(list: HistoryList, model: AppModel) {
        self.list = list
        self.model = model
    }

    /// app 啟動時呼叫一次：背景整批讀。回來前已存的新紀錄不會被蓋掉（`HistoryList.loadAll` 合併）。
    func start() {
        queue.async { [list] in
            list.loadAll()
            DispatchQueue.main.async { MainActor.assumeIsolated { self.publishLatest() } }
        }
    }

    /// 截圖模式用：同步整批讀，畫面離屏渲染前資料要在。
    func loadNow() {
        list.loadAll()
        publishLatest()
    }

    /// 存一筆新聽寫。寫檔在主執行緒（跟原本一樣），清單只多這一筆。錯誤：寫檔失敗時丟出。
    func save(_ entry: HistoryEntry, pcm16: Data) throws {
        try list.save(entry, pcm16: pcm16)
        publishLatest()
    }

    /// 改正一筆（背景做）。`done` 在主執行緒收到成功與否。
    func correct(id: String, text: String, done: @escaping (Bool) -> Void) {
        queue.async { [list] in
            let ok = (try? list.correct(id: id, text: text, at: Date())) != nil
            DispatchQueue.main.async { MainActor.assumeIsolated { self.publishLatest(); done(ok) } }
        }
    }

    /// 晚到的結果補寫那一筆（背景做，跟改正同一條佇列，lean-memory 第 16 條）。`done` 在主執行緒收到
    /// 有沒有改（改正過、文字空的不改）或寫檔失敗。
    func applyLateFinal(id: String, final: Transcriber.Final, done: @escaping (Result<Bool, Error>) -> Void) {
        queue.async { [list] in
            let result = Result { try list.applyLateFinal(id: id, final: final) != nil }
            DispatchQueue.main.async { MainActor.assumeIsolated { self.publishLatest(); done(result) } }
        }
    }

    /// 30 天到期刪音檔（背景做）。`done` 在主執行緒收到成功與否；中途失敗時已處理的幾筆照樣更新。
    func purgeExpired(now: Date, done: @escaping (Bool) -> Void) {
        queue.async { [list] in
            let ok = (try? list.purgeExpiredAudio(now: now)) != nil
            DispatchQueue.main.async { MainActor.assumeIsolated { self.publishLatest(); done(ok) } }
        }
    }

    func audioURL(_ id: String) -> URL? { list.audioURL(for: id) }

    /// 一律取清單當下的最新狀態，背景的結果晚到也不會蓋掉主執行緒剛存的那筆。
    private func publishLatest() {
        let snap = list.snapshot
        if snap.entries != model.history { model.history = snap.entries }
        if snap.withAudio != withAudio { withAudio = snap.withAudio }
    }
}

/// bundle id → app 名稱（列上的前景 app、選單「最近一次」）。查不到回 nil，畫面改顯示 bundle id。
@MainActor
enum AppNames {
    private static var cache: [String: String?] = [:]

    static func name(_ bundleID: String) -> String? {
        if let hit = cache[bundleID] { return hit }
        let name = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID).map {
            FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "")
        }
        cache[bundleID] = name
        return name
    }
}

/// 聽寫列的播放（PRD 聽寫頁 › 播放；規則在 Core 的 `PlaybackState`）。
/// 錯誤：開檔失敗 → 那列顯示「錄音檔讀不到」。副作用：播放音訊。
@MainActor
final class RowPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var state = PlaybackState()
    private var player: AVAudioPlayer?
    private let audioURL: (String) -> URL?

    init(audioURL: @escaping (String) -> URL?) { self.audioURL = audioURL }

    var progress: Double {
        guard let player, player.duration > 0 else { return 0 }
        return player.currentTime / player.duration
    }

    var elapsedText: String {
        let t = Int(player?.currentTime ?? 0)
        return "\(t / 60):" + String(format: "%02d", t % 60)
    }

    func send(_ event: PlaybackState.Event) {
        switch state.handle(event) {
        case .play(let id):
            player?.stop()
            player = nil
            do {
                guard let url = audioURL(id) else { throw CocoaError(.fileNoSuchFile) }
                let p = try AVAudioPlayer(contentsOf: url)
                p.delegate = self
                guard p.play() else { throw CocoaError(.fileReadUnknown) }
                player = p
            } catch {
                AppLog.write("錄音檔讀不到（\(id)）：\(error)")
                state.handle(.failed(id))
            }
        case .stop:
            player?.stop()
            player = nil
        case nil:
            break
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ p: AVAudioPlayer, successfully flag: Bool) {
        // AVAudioPlayer 不保證在主執行緒回呼，回到主執行緒再碰狀態
        let finished = ObjectIdentifier(p)
        Task { @MainActor in
            guard self.player.map(ObjectIdentifier.init) == finished, let id = self.state.playingID else { return }
            self.player = nil
            self.send(.finished(id))
        }
    }
}

struct DictationPageView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var library: HistoryLibrary
    @ObservedObject var window: MainWindowState
    @ObservedObject var player: RowPlayer
    let copy: (String) -> Void
    let correct: (HistoryEntry) -> Void

    @FocusState private var searchFocused: Bool
    @State private var hovered: String?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        // 主視窗一直開著跨過午夜：最多 30 秒後改算新的一天（PRD：1 分鐘內）
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let feed = DictationFeed(entries: model.history, now: context.date, calendar: .current, query: window.query,
                                     withAudio: library.withAudio, appName: AppNames.name)
            content(feed)
                .onChange(of: feed.groups.flatMap { $0.rows.map(\.id) }) { _, ids in player.send(.visibleRows(Set(ids))) }
        }
    }

    private func content(_ feed: DictationFeed) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 0).id("top")
                    if let err = model.historyError { ErrorBanner(text: err.message).padding(.bottom, 16) }
                    header
                    stats(feed.stats)
                    if let empty = feed.empty {
                        emptyView(empty)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                            ForEach(feed.groups) { group in
                                Section {
                                    VStack(spacing: 0) {
                                        ForEach(Array(group.rows.enumerated()), id: \.element.id) { i, row in
                                            if i > 0 { Rectangle().fill(Palette.border).frame(height: 1) }
                                            rowView(row)
                                        }
                                    }
                                    .background(Palette.surface)
                                    .clipShape(RoundedRectangle(cornerRadius: 16))
                                    .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Palette.border, lineWidth: 1))
                                    .padding(.bottom, 20)
                                } header: {
                                    Overline(text: group.title)
                                        .padding(.vertical, 6)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(Palette.surface)
                                }
                            }
                        }
                    }
                }
                .padding(EdgeInsets(top: 36, leading: 44, bottom: 32, trailing: 44))
            }
            .onChange(of: window.freshToken) { _, _ in proxy.scrollTo("top", anchor: .top) }
        }
    }

    private var header: some View {
        HStack(alignment: .bottom, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("聽寫").font(Fonts.title(30)).tracking(-0.3).foregroundStyle(Palette.fg)
                HStack(spacing: 4) {
                    Text("按住").foregroundStyle(Palette.fg3)
                    Keycaps(keys: model.settings.hold.keycapNames)
                    Text("講話，放開就打進游標所在的地方。").foregroundStyle(Palette.fg3)
                }
                .font(Fonts.ui(size: 14))
            }
            Spacer()
            FieldBox(focused: searchFocused) {
                Icon(.search, size: 15).foregroundStyle(Palette.fg3)
                TextField("", text: $window.query, prompt: Text("搜尋聽寫內容").foregroundColor(Palette.fg4))
                    .textFieldStyle(.plain)
                    .font(Fonts.ui(size: 14))
                    .foregroundStyle(Palette.fg)
                    .focused($searchFocused)
            }
            .frame(width: 240)
        }
        .padding(.bottom, 20)
    }

    private func stats(_ s: DictationFeed.Stats) -> some View {
        HStack(spacing: 0) {
            stat(s.count, "今天聽寫")
            Rectangle().fill(Palette.border).frame(width: 1)
            stat(s.characters, "今天說了")
            Rectangle().fill(Palette.border).frame(width: 1)
            stat(s.typicalWait, "放開後通常等待")
        }
        .fixedSize(horizontal: false, vertical: true)
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Palette.border, lineWidth: 1))
        .padding(.bottom, 26)
    }

    private func stat(_ s: DictationFeed.Stat, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(s.value).font(Fonts.ui(size: 22, weight: .semibold)).tracking(-0.22).foregroundStyle(Palette.fg)
                if let unit = s.unit { Text(unit).font(Fonts.ui(size: 13, weight: .medium)).foregroundStyle(Palette.fg3) }
            }
            .frame(height: 28)
            Text(label).font(Fonts.ui(size: 12)).foregroundStyle(Palette.fg3)
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func emptyView(_ empty: DictationFeed.Empty) -> some View {
        VStack(spacing: 6) {
            switch empty {
            case .noHistory:
                Text("還沒有聽寫紀錄").font(Fonts.ui(size: 15, weight: .semibold)).foregroundStyle(Palette.fg)
                Text("按住 \(model.holdKeyName) 講話試試看").foregroundStyle(Palette.fg3)
            case .noMatch(let q):
                Text("找不到「\(q)」").font(Fonts.ui(size: 15, weight: .semibold)).foregroundStyle(Palette.fg)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
    }

    /// 顯示文字，標籤（已改正／失敗）接在最後一個字後面、跟著換行（設計稿 `.meta-tags`）。
    /// SwiftUI 的 Text 不能內嵌一般 View，所以把標籤畫成圖片再接成 Text。
    private func bodyText(_ row: DictationFeed.Row) -> Text {
        let text = Text(row.text).foregroundStyle(row.isPlaceholder ? Palette.fg3 : Palette.fg)
        let tag: Tag? = switch row.badge {
        case .corrected: Tag(text: "已改正", kind: .accent)
        case .failed: Tag(text: "失敗", kind: .rec)
        case nil: nil
        }
        guard let tag, let image = InlineTagImage.image(tag, scheme: colorScheme, scale: displayScale) else { return text }
        return text + Text(" ") + Text(Image(nsImage: image)).baselineOffset(-6)
    }

    private func rowView(_ row: DictationFeed.Row) -> some View {
        let playing = player.state.playingID == row.id
        let showActions = hovered == row.id || playing
        return HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                Text(row.time).font(Fonts.ui(size: 13, weight: .semibold)).foregroundStyle(Palette.fg2)
                Text(row.meta)
                if let app = row.app { Text(app).lineLimit(1) }
            }
            .font(Fonts.ui(size: 12))
            .foregroundStyle(Palette.fg3)
            .lineSpacing(3)
            .frame(width: 86, alignment: .leading)
            .padding(.leading, 18)
            VStack(alignment: .leading, spacing: 4) {
                bodyText(row)
                    .font(Fonts.ui(size: 14))
                    .lineSpacing(5)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let original = row.original {
                    Text(original).font(Fonts.ui(size: 12)).strikethrough().foregroundStyle(Palette.fg4)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if player.state.unreadableID == row.id {
                    Text("錄音檔讀不到").font(Fonts.ui(size: 12)).foregroundStyle(Palette.rec).padding(.top, 4)
                } else if playing {
                    PlayBar(player: player).padding(.top, 4)
                }
            }
            .padding(.trailing, 120)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 14)
        .background(hovered == row.id ? Palette.sunken : Color.clear)
        .overlay(alignment: .topTrailing) {
            if !row.buttons.isEmpty {
                HStack(spacing: 2) {
                    ForEach(row.buttons, id: \.self) { b in
                        switch b {
                        case .play:
                            IconButton(icon: playing ? .stop : .play, size: 14, help: playing ? "停止" : "播放錄音") {
                                player.send(.tapPlay(row.id))
                            }
                        case .copy:
                            IconButton(icon: .copy, help: "複製文字") { copy(row.text) }
                        case .correct:
                            IconButton(icon: .pencil, help: "改正文字") {
                                if let e = model.history.first(where: { $0.id == row.id }) { correct(e) }
                            }
                        }
                    }
                }
                .padding(2)
                .background(RoundedRectangle(cornerRadius: 9).fill(Palette.surface)
                    .shadow(color: .black.opacity(0.06), radius: 1, y: 1))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.black.opacity(0.06), lineWidth: 0.5))
                .padding(.top, 10).padding(.trailing, 12)
                .opacity(showActions ? 1 : 0)
                .offset(y: showActions ? 0 : 2)
                .animation(.easeOut(duration: 0.15), value: showActions)
            }
        }
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { hovered = row.id } else if hovered == row.id { hovered = nil }
        }
        .animation(.easeOut(duration: 0.15), value: hovered == row.id)
    }
}

/// 把 `Tag` 畫成圖片，依外觀與螢幕倍率快取（顏色要在畫的當下決定，所以深淺色各一張）。
@MainActor
private enum InlineTagImage {
    private static var cache: [String: NSImage] = [:]

    static func image(_ tag: Tag, scheme: ColorScheme, scale: CGFloat) -> NSImage? {
        let key = "\(tag.text)|\(scheme == .dark)|\(scale)"
        if let hit = cache[key] { return hit }
        let renderer = ImageRenderer(content: tag.environment(\.colorScheme, scheme))
        renderer.scale = scale
        guard let image = renderer.nsImage else { return nil }
        cache[key] = image
        return image
    }
}

private struct PlayBar: View {
    @ObservedObject var player: RowPlayer
    var body: some View {
        TimelineView(.animation) { _ in
            HStack(spacing: 8) {
                Icon(.speaker, size: 13)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Palette.sec)
                        Capsule().fill(Palette.accent).frame(width: geo.size.width * player.progress)
                    }
                }
                .frame(height: 3)
                Text(player.elapsedText).monospacedDigit()
            }
            .font(Fonts.ui(size: 12))
            .foregroundStyle(Palette.fg3)
        }
    }
}

/// 內容卡最上方的紅色提示（歷史錯誤、詞庫錯誤）；不能手動關。
struct ErrorBanner: View {
    let text: String
    var warning = false
    var body: some View {
        let color = warning ? Palette.warn : Palette.rec
        HStack(spacing: 10) {
            Icon(.alert, size: 16)
            Text(text).font(Fonts.ui(size: 13, weight: .medium))
            Spacer(minLength: 0)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12).fill(color.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(color.opacity(0.22), lineWidth: 1))
    }
}
