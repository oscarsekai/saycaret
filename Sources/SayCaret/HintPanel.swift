import AppKit
import SayCaretCore
import SwiftUI

/// 提示卡的浮動面板（PRD 提示卡；dictation-polish 決策 9、2.3）：在膠囊正上方、跟膠囊同一個螢幕，不搶焦點，不蓋住膠囊。
/// 面板只跟卡片一樣大，卡片以外的地方不擋點擊；按鈕第一下就點得到；滑鼠移上去時回報，讓排程暫停計時、倒數條停住。
///
/// 錯誤：無。副作用：顯示／隱藏面板；按鈕、×、滑鼠進出在主執行緒回呼。
@MainActor
final class HintPanelController {
    /// 卡片底部在膠囊底部上方多少點（設計稿：膠囊底 14、卡片底 56）。
    private static let gapAboveCapsule: CGFloat = 42

    private let panel: NSPanel
    private let hosting: HintHostingView
    private let countdown = HintCountdown()
    private let onButton: (Hint, Hint.Button) -> Void
    private let onClose: () -> Void
    private let onHover: (Bool) -> Void
    private var shown: Hint?
    private var showCount = 0

    init(onButton: @escaping (Hint, Hint.Button) -> Void, onClose: @escaping () -> Void,
         onHover: @escaping (Bool) -> Void) {
        self.onButton = onButton
        self.onClose = onClose
        self.onHover = onHover
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = .statusBar
        panel.collectionBehavior = HUDController.collectionBehavior
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        hosting = HintHostingView(rootView: AnyView(EmptyView()))
        hosting.onHover = onHover
        panel.contentView = hosting
    }

    /// - Parameters:
    ///   - capsuleBottom: 膠囊底部中央（螢幕座標）；卡片放在它正上方、水平置中。
    ///   - deadline: 這張卡消失的時間（systemUptime）；滑鼠在卡上時是 nil，倒數條停住。
    func show(_ hint: Hint, capsuleBottom: NSPoint, deadline: TimeInterval?) {
        if shown != hint {
            shown = hint
            showCount += 1
        }
        countdown.update(duration: hint.duration, deadline: deadline)
        let tap: (Hint.Button) -> Void = { [onButton] b in onButton(hint, b) }
        hosting.rootView = AnyView(
            Group {
                switch hint.layout {
                case .card: HintCard(hint: hint, countdown: countdown, tap: tap, close: onClose)
                case .bar: MeetingBarCard(hint: hint, tap: tap)
                }
            }
            .id(showCount))
        let size = hosting.fittingSize
        let origin = NSPoint(x: capsuleBottom.x - size.width / 2, y: capsuleBottom.y + Self.gapAboveCapsule)
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        panel.orderFrontRegardless()
        // 滑鼠停在舊卡上時換了新卡、新卡變小：滑鼠已經在外面卻收不到移出，卡片會一直不消失
        if hosting.hovering && !NSMouseInRect(NSEvent.mouseLocation, panel.frame, false) { hosting.setHovering(false) }
    }

    func hide() {
        shown = nil
        guard panel.isVisible else { return }
        panel.orderOut(nil)
        if hosting.hovering { hosting.setHovering(false) }
    }
}

/// 倒數條：跟停留秒數同步；滑鼠在卡上時停住，移開後從滿格重新走。
@MainActor
final class HintCountdown: ObservableObject {
    @Published private(set) var duration: TimeInterval = 1
    @Published private(set) var deadline: TimeInterval?
    private var frozen: Double = 1

    func update(duration: TimeInterval, deadline: TimeInterval?) {
        if deadline == nil, self.deadline != nil { frozen = fraction(at: ProcessInfo.processInfo.systemUptime) }
        if deadline != nil { frozen = 1 }
        self.duration = duration
        self.deadline = deadline
    }

    func fraction(at now: TimeInterval) -> Double {
        guard let deadline else { return frozen }
        return min(max((deadline - now) / duration, 0), 1)
    }
}

/// SayCaret 不是前景 app：`acceptsFirstMouse` 讓按鈕第一下就有反應；`.activeAlways` 的追蹤區域才收得到滑鼠進出。
private final class HintHostingView: NSHostingView<AnyView> {
    var onHover: ((Bool) -> Void)?
    private(set) var hovering = false

    func setHovering(_ inside: Bool) {
        guard hovering != inside else { return }
        hovering = inside
        onHover?(inside)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for a in trackingAreas where a.owner === self { removeTrackingArea(a) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { setHovering(true) }
    override func mouseExited(with event: NSEvent) { setHovering(false) }
}

/// 設計稿 `.ncard`：黑底、圓角 20、寬 380；左邊 30×30 圖示方塊，右上 ×，底部 3 點橘色倒數條。
struct HintCard: View {
    let hint: Hint
    @ObservedObject var countdown: HintCountdown
    let tap: (Hint.Button) -> Void
    let close: () -> Void
    @State private var appeared = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Icon(hint.icon.icon, size: 16)
                .foregroundStyle(iconColor)
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: 9).fill(CapsulePalette.raised))
            VStack(alignment: .leading, spacing: 1) {
                Text(hint.title).font(Fonts.ui(size: 14, weight: .semibold)).foregroundStyle(CapsulePalette.fg)
                    .padding(.trailing, 18)
                Text(hint.body).font(Fonts.ui(size: 14)).foregroundStyle(CapsulePalette.fg3)
                    .fixedSize(horizontal: false, vertical: true)
                if !hint.buttons.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(hint.buttons.indices, id: \.self) { i in
                            let b = hint.buttons[i]
                            Button(b.title) { tap(b) }.buttonStyle(HintButtonStyle(primary: i == 0))
                        }
                    }
                    .padding(.top, 10)
                }
            }
            .lineSpacing(3)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(EdgeInsets(top: 16, leading: 16, bottom: 16, trailing: 18))
        .frame(width: 380, alignment: .leading)
        .overlay(alignment: .topTrailing) { CloseButton(action: close).padding(12) }
        .overlay(alignment: .bottomLeading) {
            TimelineView(.animation) { _ in
                GeometryReader { geo in
                    Rectangle().fill(CapsulePalette.orange)
                        .frame(width: geo.size.width * countdown.fraction(at: ProcessInfo.processInfo.systemUptime))
                }
                .frame(height: 3)
            }
        }
        .background(CapsulePalette.body)
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(CapsulePalette.cardBorder, lineWidth: 1))
        // 從膠囊的位置放大變形成卡片（設計稿 morph：0.42 秒，cubic-bezier(.2,1.2,.35,1)）
        .scaleEffect(x: appeared ? 1 : 0.5, y: appeared ? 1 : 0.2, anchor: .bottom)
        .opacity(appeared ? 1 : 0)
        .onAppear {
            withAnimation(.timingCurve(0.2, 1.2, 0.35, 1, duration: 0.42)) { appeared = true }
        }
    }

    private var iconColor: Color {
        switch hint.tone {
        case .orange: CapsulePalette.orange
        case .red: CapsulePalette.red
        case .gray: CapsulePalette.fg2
        }
    }
}

private struct CloseButton: View {
    let action: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            Icon(.x, size: 12)
                .foregroundStyle(hovering ? Color.white : CapsulePalette.fg4)
                .frame(width: 20, height: 20)
                .background(Circle().fill(hovering ? CapsulePalette.raised : .clear))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("關閉")
    }
}

private struct HintButtonStyle: ButtonStyle {
    let primary: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Fonts.ui(size: 13, weight: .medium))
            .foregroundStyle(primary ? CapsulePalette.ink : CapsulePalette.fg)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 8)
                .fill(primary ? (configuration.isPressed ? CapsulePalette.pressed : CapsulePalette.fg)
                      : Color.white.opacity(configuration.isPressed ? 0.14 : 0.08)))
            .contentShape(Rectangle())
    }
}
