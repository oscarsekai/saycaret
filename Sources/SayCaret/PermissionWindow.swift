import AppKit
import SayCaretCore
import SwiftUI

/// 權限說明視窗（PRD 權限說明視窗；T41–T44）：三個權限同一頁，允許一個打勾一個；全部好了顯示「完成」或「重開 SayCaret」。
/// 內容由 Core 的 `PermissionSheet` 決定，畫面跟著 `AppModel` 每秒的權限檢查即時更新。
///
/// 錯誤：無。副作用：開關視窗；開關時呼叫 `onOpenChange`（Dock 規則）。按鈕動作交給呼叫端。
@MainActor
final class PermissionWindowController: NSObject, NSWindowDelegate {
    struct Actions {
        var perform: (PermissionSheet.Action) -> Void
        var done: () -> Void
        var relaunch: () -> Void
    }

    private let model: AppModel
    private let actions: Actions
    private var window: NSWindow?
    var onOpenChange: () -> Void = {}
    private(set) var isOpen = false

    init(model: AppModel, actions: Actions) {
        self.model = model
        self.actions = actions
    }

    var nsWindow: NSWindow? { window }

    func show() {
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

    /// 「稍後再說」、關閉鈕、⌘W、完成。
    func close() {
        window?.close()
    }

    func applyAppearance() { window?.appearance = model.appearance.nsAppearance }

    private func makeWindow() -> NSWindow {
        let view = PermissionView(model: model, actions: actions, later: { [weak self] in self?.close() })
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 640),
                         styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered,
                         defer: false)
        w.contentView = NSHostingView(rootView: view)
        w.title = "SayCaret"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        return w
    }

    func windowWillClose(_ notification: Notification) {
        isOpen = false
        onOpenChange()
    }
}

struct PermissionView: View {
    @ObservedObject var model: AppModel
    let actions: PermissionWindowController.Actions
    let later: () -> Void

    var body: some View {
        let sheet = model.permissionSheet
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                AppIconImage.View(size: 72)
                Text("讓 SayCaret 開始聽你說").font(Fonts.title(28)).foregroundStyle(Palette.fg)
                    .padding(.top, 18).padding(.bottom, 6)
                Text("需要三個權限，都在「系統設定 › 隱私權與安全性」。\n打開後回到這裡，會自動打勾，不用重開 app。")
                    .multilineTextAlignment(.center).lineSpacing(3)
                    .font(Fonts.ui(size: 14)).foregroundStyle(Palette.fg3)
                    .padding(.bottom, 26)
                switch sheet.screen {
                case .list:
                    VStack(spacing: 10) { ForEach(sheet.rows, id: \.title) { row($0) } }
                case .done:
                    finish(text: sheet.doneText, button: "完成", action: actions.done)
                case .needsRelaunch:
                    finish(text: PermissionSheet.relaunchText, button: "重開 SayCaret", action: actions.relaunch)
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 56).padding(.horizontal, 48).padding(.bottom, 24)
            Rectangle().fill(Palette.border).frame(height: 1)
            HStack {
                HStack(spacing: 6) {
                    ForEach(sheet.rows.indices, id: \.self) { i in
                        Capsule().fill(i < sheet.grantedCount ? Palette.fg : Palette.sec).frame(width: 18, height: 4)
                    }
                }
                Text(sheet.progress).font(Fonts.ui(size: 12)).foregroundStyle(Palette.fg3).padding(.leading, 8)
                Spacer()
                if sheet.showsLater { Button("稍後再說", action: later).buttonStyle(GhostButtonStyle()) }
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
        }
        .frame(width: 600, height: 640)
        .background(Palette.surface)
        .ignoresSafeArea()
    }

    private func row(_ r: PermissionSheet.Row) -> some View {
        let icon: Icon.Name = switch r.kind {
        case .microphone: .mic
        case .accessibility: .hand
        case .inputMonitoring: .keyboard
        }
        let current = r.state == .current
        return HStack(spacing: 14) {
            Icon(r.state == .allowed ? .check : icon, size: 18)
                .foregroundStyle(r.state == .allowed ? Palette.ok : Palette.fg2)
                .frame(width: 38, height: 38)
                .background(RoundedRectangle(cornerRadius: 11).fill(r.state == .allowed ? Palette.okSoft : Palette.sec))
            VStack(alignment: .leading, spacing: 1) {
                Text(r.title).font(Fonts.ui(size: 14, weight: .semibold)).foregroundStyle(Palette.fg)
                Text(r.detail).font(Fonts.ui(size: 12)).foregroundStyle(Palette.fg3).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            switch (r.state, r.action) {
            case (.allowed, _):
                HStack(spacing: 4) { Icon(.check, size: 12); Text("已允許") }
                    .font(Fonts.ui(size: 11, weight: .semibold)).foregroundStyle(Palette.ok)
                    .padding(.horizontal, 7).frame(height: 20)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Palette.okSoft))
            case (.current, let action?):
                Button(r.buttonTitle ?? "") { actions.perform(action) }.buttonStyle(PrimaryButtonStyle(small: true))
            case (_, let action?):
                Button(r.buttonTitle ?? "") { actions.perform(action) }.buttonStyle(GhostButtonStyle())
            default:
                EmptyView()
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .background(RoundedRectangle(cornerRadius: 14).fill(current ? Palette.surface : Palette.sunken)
            .shadow(color: .black.opacity(current ? 0.1 : 0), radius: 8, y: 6))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(current ? Palette.borderStrong : .clear, lineWidth: 1))
        .animation(.easeOut(duration: 0.2), value: r.state)
    }

    private func finish(text: String, button: String, action: @escaping () -> Void) -> some View {
        VStack(spacing: 18) {
            Icon(.check, size: 28).foregroundStyle(Palette.ok)
                .frame(width: 56, height: 56)
                .background(Circle().fill(Palette.okSoft))
            Text(text).font(Fonts.ui(size: 15, weight: .semibold)).foregroundStyle(Palette.fg).multilineTextAlignment(.center)
            Button(button, action: action).buttonStyle(PrimaryButtonStyle())
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
        .background(RoundedRectangle(cornerRadius: 14).fill(Palette.sunken))
    }
}
