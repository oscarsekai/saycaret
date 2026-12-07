import AppKit
import Combine
import SayCaretCore
import SwiftUI

/// 麥克風音量（0…1），膠囊的波紋用。跟 `AppModel` 分開，30Hz 的更新才不會讓選單列圖示跟著重算。
@MainActor
final class AudioLevel: ObservableObject {
    static let barCount = 5
    /// 最近幾次的音量，最新的在最後。
    @Published private(set) var history = [Float](repeating: 0, count: barCount)

    /// RMS → 0…1：-55dB 以下當安靜，-10dB 以上當滿格。
    func push(rms: Float) {
        let db = 20 * log10(max(rms, 1e-6))
        let level = min(max((db + 55) / 45, 0), 1)
        history.removeFirst()
        history.append(level)
    }

    func reset() { history = [Float](repeating: 0, count: Self.barCount) }
}

/// 膠囊滑過的狀態：展開、標籤（規則在 Core 的 `CapsuleRules`）。
@MainActor
final class CapsuleHover: ObservableObject {
    @Published var expanded = false
    @Published var tip = false
    /// 滑鼠停在展開後的哪個鍵上（設計稿 `.capbtn:hover`）；不在任何鍵上是 nil。
    @Published var button: CapsuleRules.ExpandedButton?
}

/// 螢幕下方正中間的膠囊（PRD 膠囊；T32–T37）。待命是半透明細條；滑鼠移進感應範圍（看得到的形狀往外 8 點）就放大展開成「聽寫」按鈕，
/// 點一下＝按一次鎖定錄音快捷鍵；鎖定錄音中點膠囊＝結束。不會變成前景、不搶鍵盤焦點，感應範圍以外的透明區域點得到下面的東西。
///
/// 視窗固定大小、水平中心固定在螢幕中線，膠囊在視窗底部置中變形。
/// 錯誤：無。副作用：顯示面板、監聽滑鼠移動；點擊在主執行緒呼叫 `onClick`。
@MainActor
final class HUDController {
    private static let canvas = NSSize(width: 340, height: 96)
    /// 膠囊底部離面板底部的距離（面板底部貼齊可見範圍底部，膠囊在它上面 10 點）。
    static let capsuleInset: CGFloat = 10
    static let collectionBehavior: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary,
                                                                   .ignoresCycle]
    private let panel: NSPanel
    private let model: AppModel
    private let hover = CapsuleHover()
    /// 提示卡顯示期間膠囊不換螢幕（dictation-polish 決策 9）。
    var pinned = false
    /// 提示卡顯示中不出現標籤。
    var hintShowing = false { didSet { updateHover() } }
    /// 點擊：待命展開時帶點到的鍵（點在兩鍵之外的邊緣依左右半邊歸給最近的鍵），其他樣子是 nil。
    var onClick: (CapsuleRules.ExpandedButton?) -> Void = { _ in }
    /// 感應範圍改變（CG 全域座標）；給滑鼠 tap 用，點膠囊不算其他鍵。
    var onSensingAreaChange: (CGRect?) -> Void = { _ in }
    /// 膠囊看得到的形狀（SwiftUI 座標，左上原點）。
    private var visibleRect: CGRect = .zero
    /// 展開後兩個鍵的範圍（SwiftUI 座標，左上原點）。
    private var buttonRects: [CapsuleRules.ExpandedButton: CGRect] = [:]
    private var expandedAt: TimeInterval?
    private var tipTask: DispatchWorkItem?
    private var monitors: [Any] = []
    private var cancellables: Set<AnyCancellable> = []

    init(model: AppModel, level: AudioLevel) {
        self.model = model
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: Self.canvas),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.collectionBehavior = Self.collectionBehavior
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.acceptsMouseMovedEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        let host = HUDHostingView(rootView: HUDView(model: model, level: level, hover: hover,
                                                    onFrame: { [weak self] rect in
                                                        self?.visibleRect = rect
                                                        self?.updateHover()
                                                    },
                                                    onButtonFrame: { [weak self] button, rect in self?.buttonRects[button] = rect }))
        host.onMouseDown = { [weak self] point in self?.clicked(at: point) }
        panel.contentView = host
        place()
        panel.orderFrontRegardless()

        // 狀態一變就移到滑鼠所在的螢幕、重新判斷要不要展開（轉錄完回到待命時滑鼠還在膠囊上就直接展開）
        model.objectWillChange.receive(on: RunLoop.main)
            .sink { [weak self] in
                self?.place()
                self?.updateHover()
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.place() } }
            .store(in: &cancellables)
        // 全域監聽收不到滑鼠在自己視窗上的移動，兩個都要
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged]
        if let g = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.updateHover() }
        }) { monitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] e in
            MainActor.assumeIsolated { self?.updateHover() }
            return e
        }) { monitors.append(l) }
    }

    /// 膠囊底部中央（螢幕座標）；提示卡放在它正上方。會先把膠囊移到滑鼠所在的螢幕。
    func placeAndGetCapsuleBottom() -> NSPoint {
        place()
        return NSPoint(x: panel.frame.midX, y: panel.frame.minY + Self.capsuleInset)
    }

    /// 感應範圍（螢幕座標，左下原點）。
    private var sensingRect: NSRect {
        let r = CapsuleRules.sensingRect(visible: visibleRect)
        return NSRect(x: panel.frame.minX + r.minX, y: panel.frame.maxY - r.maxY, width: r.width, height: r.height)
    }

    private func updateHover() {
        // 滑鼠移到別的螢幕就跟過去，待命時也是（saycaret-mvp DECISIONS 15、lean-memory DECISIONS 82）；提示卡顯示中 pinned 不動
        place()
        let state = model.capsuleState
        let area = sensingRect
        let inside = visibleRect != .zero && NSMouseInRect(NSEvent.mouseLocation, area, false)
        // 只有感應範圍接收滑鼠；以外的透明區域照樣點得到下面的東西
        if panel.ignoresMouseEvents == inside { panel.ignoresMouseEvents = !inside }
        let expanded = CapsuleRules.isExpanded(state, mouseInside: inside)
        if expanded != hover.expanded {
            hover.expanded = expanded
            expandedAt = expanded ? ProcessInfo.processInfo.systemUptime : nil
            tipTask?.cancel()
            if expanded {
                let task = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.updateTip() } }
                tipTask = task
                DispatchQueue.main.asyncAfter(deadline: .now() + CapsuleRules.tipDelay, execute: task)
            }
        }
        let button = expanded ? button(at: canvasPoint(NSEvent.mouseLocation)) : nil
        if button != hover.button { hover.button = button }
        updateTip()
        onSensingAreaChange(cgGlobal(area))
    }

    /// 螢幕座標 → 面板內容座標（左上原點，跟 SwiftUI 的 canvas 一致）。
    private func canvasPoint(_ screen: NSPoint) -> CGPoint {
        CGPoint(x: screen.x - panel.frame.minX, y: panel.frame.maxY - screen.y)
    }

    /// 點在哪個鍵：直接落在某個鍵上就是它；在邊緣（感應範圍內、鍵以外）依左右半邊歸給最近的鍵。
    private func button(at p: CGPoint) -> CapsuleRules.ExpandedButton? {
        if let hit = buttonRects.first(where: { $0.value.contains(p) })?.key { return hit }
        guard let d = buttonRects[.dictation], let n = buttonRects[.note] else { return nil }
        return abs(p.x - d.midX) <= abs(p.x - n.midX) ? .dictation : .note
    }

    private func updateTip() {
        let tip = CapsuleRules.showsTip(expandedFor: expandedAt.map { ProcessInfo.processInfo.systemUptime - $0 },
                                        hintShowing: hintShowing)
        if tip != hover.tip { hover.tip = tip }
    }

    private func clicked(at point: CGPoint) {
        onClick(hover.expanded ? button(at: point) : nil)
        updateHover()
    }

    /// AppKit 螢幕座標（左下原點）→ CG 全域座標（主螢幕左上原點），滑鼠 tap 的事件位置用這個。
    private func cgGlobal(_ r: NSRect) -> CGRect {
        let h = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height)
    }

    private func place() {
        if pinned { return }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let screen else { return }
        let origin = NSPoint(x: screen.frame.midX - Self.canvas.width / 2, y: screen.visibleFrame.minY)
        if panel.frame.origin != origin { panel.setFrameOrigin(origin) }
    }
}

/// SayCaret 不是前景 app：`acceptsFirstMouse` 讓第一下就有反應；點擊不往下傳，也不讓面板變成 key。
private final class HUDHostingView: NSHostingView<HUDView> {
    var onMouseDown: (CGPoint) -> Void = { _ in }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        // NSHostingView 是 flipped，座標跟 SwiftUI 的 canvas 一致（左上原點）
        onMouseDown(convert(event.locationInWindow, from: nil))
    }
    override func mouseUp(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
}

struct HUDView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var level: AudioLevel
    @ObservedObject var hover: CapsuleHover
    /// 外框用 onGeometryChange 回報，不用 PreferenceKey：外面的 TimelineView 暫停時 preference 不會送出（DECISIONS 80）
    let onFrame: (CGRect) -> Void
    var onButtonFrame: (CapsuleRules.ExpandedButton, CGRect) -> Void = { _, _ in }
    /// 內容（波紋、跳點、兩個鍵、短訊息）自己的大小；膠囊的寬高由它算出來再做動畫。
    @State private var contentSize: CGSize = .zero

    /// 設計稿 `.cap` 的轉場：cubic-bezier(.2,1.25,.35,1) 0.38 秒。
    private static let spring = Animation.timingCurve(0.2, 1.25, 0.35, 1, duration: 0.38)
    /// 收回待命細條（轉錄完、短訊息結束、滑出）：不回彈的 ease-in-out，內容先淡出再縮成細條。
    private static let settle = Animation.easeInOut(duration: 0.32)

    var body: some View {
        // 倒數、筆記計時每秒變一次；每 0.25 秒重算一次，數字換的時間才準。其他狀態暫停，不然待命時也一直重算（T25）
        TimelineView(.animation(minimumInterval: 0.25, paused: !model.capsuleState.needsClock)) { _ in
            let state = model.capsuleState
            ZStack(alignment: .bottom) {
                tip.offset(y: -38).opacity(hover.tip ? 1 : 0).offset(y: hover.tip ? 0 : 4)
                    .animation(.easeOut(duration: 0.15), value: hover.tip)
                capsule(state)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .padding(.bottom, HUDController.capsuleInset)
        }
        .coordinateSpace(name: "canvas")
    }

    /// 滑鼠停在「筆記」鍵上說「開始筆記 ⌥M」（未設定時不帶鍵名，T1、T5），其他是「聽寫」的說明。
    private var tipText: String {
        hover.button == .note ? CapsuleRules.noteTip(noteKey: model.settings.noteKeyName) : "點一下開始聽寫，再點一下結束"
    }

    private var tip: some View {
        Text(tipText)
            .font(Fonts.ui(size: 12, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 5)
            .background(Capsule().fill(CapsulePalette.body).shadow(color: .black.opacity(0.5), radius: 8, y: 6))
            .fixedSize()
            .allowsHitTesting(false)
    }

    private func capsule(_ state: CapsuleState) -> some View {
        let thin = state == .idle && !hover.expanded
        let countdown = countdownText(state)
        let padding: CGFloat = thin ? 0 : state == .idle ? 3 : 12
        // 尺寸要明確給數字再自己插值：用 min／max 限制內容撐出來的大小時，SwiftUI 不替那種尺寸變化做動畫，
        // 膠囊會在第一格就跳到最後的大小（實測：細條 40×8 下一格就是 50×30）
        let size = thin ? CGSize(width: 40, height: 8)
            : CGSize(width: max(50, contentSize.width + padding * 2), height: 30)
        return ZStack {
            content(state, countdown: countdown)
                .fixedSize()
                .onGeometryChange(for: CGSize.self, of: { $0.size }) { contentSize = $0 }
        }
            .modifier(AnimatedFrame(size: size))
            .background(Capsule().fill(thin ? Color.black.opacity(0.5) : CapsulePalette.body))
            .overlay(Capsule().strokeBorder(thin ? Color.white.opacity(0.5) : isNoteRecording(state) ? CapsulePalette.noteRecBorder : CapsulePalette.capsuleBorder, lineWidth: 1))
            .overlay { if state == .transcribing { SpinningBorder().transition(.opacity) } }
            .clipShape(Capsule())
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("canvas")) }) { onFrame($0) }
            .shadow(color: .black.opacity(0.4), radius: 10, y: 6)
            .animation(thin ? Self.settle : Self.spring, value: AnimationKey(state: state, expanded: hover.expanded))
            // 內容大小晚一格才量到（例如倒數出現、短訊息換字），寬度照樣平滑變過去
            .animation(Self.spring, value: size)
    }

    private func capButton(_ button: CapsuleRules.ExpandedButton, icon: Icon.Name, title: String, iconColor: Color?) -> some View {
        let hovered = hover.button == button
        return HStack(spacing: 5) {
            Icon(icon, size: 13).foregroundStyle(iconColor ?? (hovered ? Color.white : CapsulePalette.fg2))
            Text(title).font(Fonts.ui(size: 12, weight: .semibold))
        }
        .foregroundStyle(hovered ? Color.white : CapsulePalette.fg2)
        .padding(.leading, 8).padding(.trailing, 10)
        .frame(height: 24)
        .background(Capsule().fill(hovered ? CapsulePalette.button : .clear))
        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("canvas")) }) { onButtonFrame(button, $0) }
    }

    private struct AnimationKey: Equatable {
        let state: CapsuleState
        let expanded: Bool
    }

    private func isNoteRecording(_ state: CapsuleState) -> Bool {
        switch state {
        case .noteRecording, .noteDictating: true
        default: false
        }
    }

    private func messageText(_ text: String) -> some View {
        Text(text).font(Fonts.ui(size: 12, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
    }

    /// 最後 60 秒顯示倒數，跟狀態機用同一個起點（按下的那一刻）。
    private func countdownText(_ state: CapsuleState) -> String? {
        guard case .recording(_, _, let since) = state else { return nil }
        return DictationPolicy.countdownText(elapsedSec: ProcessInfo.processInfo.systemUptime - since)
    }

    @ViewBuilder
    private func content(_ state: CapsuleState, countdown: String?) -> some View {
        switch state {
        case .idle where !hover.expanded:
            // 細條沒有內容；EmptyView 加上 frame 也不會產生畫面，用透明方塊撐出 40×8
            Color.clear.frame(width: 40, height: 8)
        case .idle:
            // 設計稿 `.capbtn`：滑到的鍵是深灰底白字；兩鍵中間一條分隔線
            HStack(spacing: 4) {
                capButton(.dictation, icon: .mic, title: "聽寫", iconColor: nil)
                Rectangle().fill(CapsulePalette.separator).frame(width: 1, height: 14)
                capButton(.note, icon: .note, title: "筆記", iconColor: CapsulePalette.noteIcon)
            }
            .transition(.scale(scale: 0.4).combined(with: .opacity))
        case .recording(let locked, let loading, _):
            HStack(spacing: 6) {
                Waveform(levels: level.history)
                if let countdown {
                    Text(countdown).font(Fonts.ui(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(CapsulePalette.orange).fixedSize()
                } else if loading {
                    Text("載入中").font(Fonts.ui(size: 11, weight: .medium)).foregroundStyle(CapsulePalette.muted).fixedSize()
                }
                if locked {
                    ZStack {
                        Circle().fill(CapsulePalette.stopButton).frame(width: 18, height: 18)
                        RoundedRectangle(cornerRadius: 1.5).fill(Color.white).frame(width: 7, height: 7)
                    }
                    .padding(.trailing, -6)
                }
            }
        case .noteRecording:
            // 設計稿「筆記錄音中」：紅點（脈動）加 m:ss 計時；整個膠囊點了拉出筆記視窗
            HStack(spacing: 6) {
                RecordingDot()
                Text(CapsuleRules.timerText(seconds: model.noteTimelineSec))
                    .font(Fonts.ui(size: 12, weight: .semibold).monospacedDigit()).foregroundStyle(.white).fixedSize()
            }
        case .noteDictating(let locked, let loading):
            // 設計稿「筆記中聽寫」：紅點加聽寫波紋，計時暫時不顯示；鎖定時另有停止鍵
            HStack(spacing: 6) {
                RecordingDot()
                Waveform(levels: level.history)
                if loading {
                    Text("載入中").font(Fonts.ui(size: 11, weight: .medium)).foregroundStyle(CapsulePalette.muted).fixedSize()
                }
                if locked {
                    ZStack {
                        Circle().fill(CapsulePalette.stopButton).frame(width: 18, height: 18)
                        RoundedRectangle(cornerRadius: 1.5).fill(Color.white).frame(width: 7, height: 7)
                    }
                    .padding(.trailing, -6)
                }
            }
        case .transcribing:
            BouncingDots().transition(.opacity.combined(with: .scale(scale: 0.6)))
        case .message(let text):
            messageText(text).fixedSize().transition(.opacity)
        case .errorMessage(let text):
            // lean-memory 第 16 條：錯誤留著，點膠囊或按聽寫快捷鍵才收；設計稿「錯誤（留著）」右邊的 × 表示點得掉
            HStack(spacing: 6) {
                messageText(text)
                Text("×").font(Fonts.ui(size: 12, weight: .medium)).foregroundStyle(CapsulePalette.muted)
            }
            .fixedSize().transition(.opacity)
        }
    }
}

/// 膠囊的寬高：自己實作插值，確定每一格都畫出中間的大小。
private struct AnimatedFrame: ViewModifier, Animatable {
    var size: CGSize
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(size.width, size.height) }
        set { size = CGSize(width: newValue.first, height: newValue.second) }
    }
    func body(content: Content) -> some View { content.frame(width: size.width, height: size.height) }
}

/// 筆記錄音中的紅點（設計稿 `.rdot`：1.4 秒一輪，不透明度 1→.45、縮到 .8）。
private struct RecordingDot: View {
    var body: some View {
        TimelineView(.animation) { context in
            let t = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4
            let wave = 0.5 - 0.5 * cos(t * 2 * .pi)  // 0→1→0
            Circle().fill(CapsulePalette.recDot).frame(width: 8, height: 8)
                .opacity(1 - 0.55 * wave).scaleEffect(1 - 0.2 * wave)
        }
    }
}

/// 5 根白色波紋：中間比兩邊高一點（設計稿的 gains .8 1 1.2 1 .8）。
private struct Waveform: View {
    let levels: [Float]
    private static let gains: [Float] = [0.8, 1, 1.2, 1, 0.8]
    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(levels.indices, id: \.self) { i in
                Capsule().fill(Color.white)
                    .frame(width: 2.5, height: 4 + CGFloat(min(1, levels[i] * Self.gains[i % 5])) * 14)
            }
        }
        .frame(height: 18)
        .animation(.linear(duration: 0.08), value: levels)
    }
}

/// 轉錄中：三個跳動小點（1.2 秒一輪，各差 0.15 秒）。
private struct BouncingDots: View {
    var body: some View {
        TimelineView(.animation) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 3) {
                ForEach(0..<3, id: \.self) { i in
                    let phase = (t - Double(i) * 0.15).truncatingRemainder(dividingBy: 1.2) / 1.2
                    // 0–60% 之間在 30% 跳到最高；之後停在原位
                    let up = phase < 0.6 ? sin(phase / 0.6 * .pi) : 0
                    Circle().fill(Color.white).frame(width: 4, height: 4)
                        .opacity(0.5 + 0.5 * up)
                        .offset(y: -3 * up)
                }
            }
        }
    }
}

/// 轉錄中：一圈慢慢轉的橘色漸層邊框（2.4 秒一圈）。
private struct SpinningBorder: View {
    var body: some View {
        TimelineView(.animation) { context in
            let angle = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.4) / 2.4 * 360
            Capsule().strokeBorder(
                AngularGradient(colors: CapsulePalette.transcribingRing,
                                center: .center, angle: .degrees(angle)),
                lineWidth: 1.5)
        }
    }
}
