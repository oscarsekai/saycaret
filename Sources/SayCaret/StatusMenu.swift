import AppKit
import Combine
import SayCaretCore
import SwiftUI

/// 選單列圖示與選單（PRD 選單列圖示、選單；T27–T31）。選單每次打開時依 `AppModel` 重建，勾選狀態一律反映系統實際狀態。
/// 要出現哪些項目、文字是什麼由 Core 的 `AppStatus`、`StatusMenuContent` 決定，這裡只負責畫出來。
///
/// 錯誤：無。副作用：選單列圖示；選單項目在主執行緒呼叫 `Actions`。
@MainActor
final class StatusMenuController: NSObject, NSMenuDelegate {
    struct Actions {
        var toggleNote: () -> Void
        var openMain: () -> Void
        var editVocab: () -> Void
        var openSettings: () -> Void
        var refreshLoginItem: () -> Void
        var toggleLoginItem: () -> Void
        var retryWorker: () -> Void
        var relaunch: () -> Void
        var openPrivacy: (PrivacyPane) -> Void
        var copyRecent: (String) -> Void
        var selectMic: (MicSelection?) -> Void
        var quit: () -> Void
    }

    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let model: AppModel
    private let actions: Actions
    private var cancellables: Set<AnyCancellable> = []
    private var handlers: [ObjectIdentifier: () -> Void] = [:]
    private let recDot = NSView()
    private var shownIcon: AppStatus.MenuBarIcon?

    init(model: AppModel, actions: Actions) {
        self.model = model
        self.actions = actions
        super.init()
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        // 紅點保持紅色（#FF453A），不能跟圖案一起用 template 圖；疊在圖案右上角
        recDot.wantsLayer = true
        recDot.layer?.backgroundColor = NSColor(hex: 0xFF453A).cgColor
        recDot.isHidden = true
        item.button?.addSubview(recDot)
        item.button?.setAccessibilityLabel("SayCaret")
        updateIcon()
        model.objectWillChange.receive(on: RunLoop.main)
            .sink { [weak self] in self?.updateIcon() }
            .store(in: &cancellables)
    }

    private func updateIcon() {
        let icon = model.status.menuBarIcon
        guard icon != shownIcon, let button = item.button else { return }
        shownIcon = icon
        let variant: TrayIcon.Variant = switch icon {
        case .error: .warning
        case .loading: .dimmed
        case .idle, .recording, .transcribing: .plain
        }
        button.image = TrayIcon.image(variant)
        recDot.isHidden = icon != .recording
        // 圖案 18×18 置中；紅點在設計稿 viewBox 20 的 (17.5, 3.5)、半徑 2.6
        let scale: CGFloat = 18 / 20
        let d = 2.6 * 2 * scale
        let imageOrigin = NSPoint(x: (button.bounds.width - 18) / 2, y: (button.bounds.height - 18) / 2)
        let cx = imageOrigin.x + 17.5 * scale
        let cyFromTop = imageOrigin.y + 3.5 * scale
        let y = button.isFlipped ? cyFromTop - d / 2 : button.bounds.height - cyFromTop - d / 2
        recDot.frame = NSRect(x: cx - d / 2, y: y, width: d, height: d)
        recDot.layer?.cornerRadius = d / 2
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        handlers = [:]
        actions.refreshLoginItem()
        let status = model.status

        menu.addItem(viewItem(MenuHeader(status: status, holdKey: model.holdKeyName)))
        menu.addItem(.separator())
        // 現有的錯誤項目，出現的條件不變
        let errorsBefore = menu.items.count
        for path in model.missingFiles { menu.addItem(disabled("缺：\(path)")) }
        for err in model.extraErrors { menu.addItem(disabled("⚠︎ \(err)")) }
        if model.workerState == .failed && model.missingFiles.isEmpty { add(menu, "重試", actions.retryWorker) }
        if model.needsRelaunch { add(menu, "重開 SayCaret", actions.relaunch) }
        if model.accessibilityMissing {
            add(menu, "打開系統設定（輔助使用）") { [actions] in actions.openPrivacy(.accessibility) }
        } else if model.inputMonitoringMissing {
            add(menu, "打開系統設定（輸入監控）") { [actions] in actions.openPrivacy(.inputMonitoring) }
        }
        if model.micDenied {
            add(menu, "打開系統設定（麥克風）") { [actions] in actions.openPrivacy(.microphone) }
        }
        if menu.items.count > errorsBefore { menu.addItem(.separator()) }

        // 「開始筆記」／「結束筆記」（T55）：右邊顯示筆記快捷鍵，未設定時不顯示；規則在 Core 的 `StatusMenuContent.noteItem`
        let note = StatusMenuContent.noteItem(recording: model.noteRecording != nil, noteKey: model.settings.noteKeyName)
        let noteMenuItem = add(menu, note.title, icon: .note, actions.toggleNote)
        if let shortcut = note.shortcut { noteMenuItem.attributedTitle = Self.titleWithShortcut(note.title, shortcut) }
        add(menu, "打開 SayCaret", actions.openMain).image = AppIconMenuImage.small
        if let recent = StatusMenuContent.recent(entries: model.history, now: Date(), calendar: .current,
                                                 appName: AppNames.name) {
            let copy = actions.copyRecent
            menu.addItem(viewItem(RecentView(recent: recent), onClick: { copy(recent.copyText) }))
        }
        menu.addItem(.separator())

        let mic = NSMenuItem(title: StatusMenuContent.micTitle(devices: model.micDevices, selection: model.micSelection),
                             action: nil, keyEquivalent: "")
        mic.image = Icon.image(.mic, size: 15)
        let sub = NSMenu()
        for option in StatusMenuContent.micOptions(devices: model.micDevices, selection: model.micSelection) {
            let select = actions.selectMic
            let i = add(sub, option.menuTitle) { select(option.selection) }
            i.state = option.selected ? .on : .off
        }
        mic.submenu = sub
        menu.addItem(mic)
        add(menu, "編輯詞庫…", icon: .book, actions.editVocab)
        add(menu, "設定…", icon: .settings, key: ",", actions.openSettings)
        menu.addItem(.separator())
        let login = add(menu, "開機時自動啟動", actions.toggleLoginItem)
        login.state = model.loginItemEnabled ? .on : .off
        add(menu, "結束 SayCaret", key: "q", actions.quit)
    }

    /// 標題靠左、快捷鍵靠右（跟標準選單項目的快捷鍵位置一樣）；設計稿 `.mi .sc`。
    private static func titleWithShortcut(_ title: String, _ shortcut: String) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.tabStops = [NSTextTab(textAlignment: .right, location: 268)]
        let font = NSFont.menuFont(ofSize: 0)
        return NSAttributedString(string: "\(title)\t\(shortcut)", attributes: [.font: font, .paragraphStyle: style])
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    @discardableResult
    private func add(_ menu: NSMenu, _ title: String, icon: Icon.Name? = nil, key: String = "",
                     _ handler: @escaping () -> Void) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: #selector(run(_:)), keyEquivalent: key)
        i.target = self
        if let icon { i.image = Icon.image(icon, size: 15) }
        handlers[ObjectIdentifier(i)] = handler
        menu.addItem(i)
        return i
    }

    private func viewItem<V: View>(_ view: V, onClick: (() -> Void)? = nil) -> NSMenuItem {
        let i = NSMenuItem()
        i.view = MenuItemView(content: view, onClick: onClick)
        return i
    }

    @objc private func run(_ sender: NSMenuItem) {
        handlers[ObjectIdentifier(sender)]?()
    }
}

private enum AppIconMenuImage {
    @MainActor static var small: NSImage {
        let img = AppIconImage.image.copy() as! NSImage
        img.size = NSSize(width: 16, height: 16)
        return img
    }
}

/// 選單裡的自訂畫面（標頭、最近一次）。可以點的那種滑過有底色，點了執行後關掉選單。
private final class MenuItemView<Content: View>: NSView {
    private let onClick: (() -> Void)?
    private let hover = MenuHover()

    init(content: Content, onClick: (() -> Void)?) {
        self.onClick = onClick
        super.init(frame: .zero)
        let host = NSHostingView(rootView: content.environmentObject(hover))
        host.translatesAutoresizingMaskIntoConstraints = false
        addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: leadingAnchor), host.trailingAnchor.constraint(equalTo: trailingAnchor),
            host.topAnchor.constraint(equalTo: topAnchor), host.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        frame.size = host.fittingSize
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for a in trackingAreas { removeTrackingArea(a) }
        guard onClick != nil else { return }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { hover.on = true }
    override func mouseExited(with event: NSEvent) { hover.on = false }

    override func mouseUp(with event: NSEvent) {
        guard let onClick else { return }
        enclosingMenuItem?.menu?.cancelTracking()
        onClick()
    }
}

final class MenuHover: ObservableObject {
    @Published var on = false
}

/// 標頭：app 圖示、「SayCaret」、色點加狀態句、「按住 {快捷鍵} 講話」。
struct MenuHeader: View {
    let status: AppStatus
    let holdKey: String

    var body: some View {
        HStack(spacing: 10) {
            AppIconImage.View(size: 34)
            VStack(alignment: .leading, spacing: 1) {
                Text("SayCaret").font(Fonts.ui(size: 13, weight: .bold))
                HStack(spacing: 4) {
                    StatusDot(color: Palette.dot(status.tone), size: 6)
                    Text("\(status.statusLine) · 按住 \(holdKey) 講話")
                }
                .font(Fonts.ui(size: 12))
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .frame(width: 300, alignment: .leading)
    }
}

/// 「最近一次」：灰色小字標頭與複製圖示，下面是顯示文字，寬 280、最多兩行。
struct RecentView: View {
    let recent: StatusMenuContent.Recent
    @EnvironmentObject private var hover: MenuHover

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(recent.header).lineLimit(1)
                Spacer(minLength: 4)
                Icon(.copy, size: 12)
            }
            .font(Fonts.ui(size: 11))
            .foregroundStyle(hover.on ? Color.white.opacity(0.85) : Color.secondary)
            Text(recent.body)
                .font(Fonts.ui(size: 12))
                .lineLimit(2)
                .truncationMode(.tail)
                .foregroundStyle(hover.on ? Color.white : Color.primary.opacity(0.8))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(width: 280, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8)
            .fill(hover.on ? Color(nsColor: .selectedContentBackgroundColor) : Color.gray.opacity(0.1)))
        .padding(.horizontal, 10).padding(.vertical, 2)
    }
}
