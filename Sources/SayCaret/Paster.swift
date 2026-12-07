import AppKit
import Carbon.HIToolbox

/// 貼上佇列（決策 7、8，2.4，2.10 末條）：一次一項，每項「等修飾鍵放開 → 比對前景 app → 存剪貼簿 → 放入文字 → ⌘V → 0.8 秒後還原」做完才換下一項，
/// 所以連續兩次貼上不會重疊，第二次存到的就是第一次還原後的內容（T10）。
///
/// 錯誤：沒有錯誤路徑；前景 app 變了、前景是 SayCaret 自己、沒有輔助使用權限、安全輸入中就走「已複製」。副作用：改剪貼簿、送出帶標記的 ⌘V。
/// 結果在主執行緒回呼：貼上是 ⌘V 一送出就回呼（不等 0.8 秒後還原剪貼簿），已複製是放進剪貼簿後回呼。
final class Paster: @unchecked Sendable {
    enum Result { case pasted, copied }

    private let q = DispatchQueue(label: "saycaret.paste")
    private static let restoreDelay: TimeInterval = 0.8
    private static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    func enqueue(_ text: String, expectedApp: String?, done: @escaping (Result) -> Void) {
        q.async {
            Self.waitForModifierRelease()
            let front = DispatchQueue.main.sync { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }
            // 焦點移到密碼欄這類安全輸入狀態時也不貼（PRD 已知限制「不錄音也不貼上」），跟前景 app 變了一樣走「已複製」。
            // 沒有輔助使用權限時 ⌘V 會被系統默默丟掉、前景是 SayCaret 自己（設定視窗）時會貼進設定視窗，也走「已複製」（決策 18）
            guard let expectedApp, front == expectedApp, front != Bundle.main.bundleIdentifier,
                  HotkeyMonitor.isAccessibilityUsable(),
                  !IsSecureEventInputEnabled()
            else {
                // 「已複製」：文字留在剪貼簿給使用者自己貼，不還原（決策 8）
                DispatchQueue.main.sync { Self.put(text) }
                DispatchQueue.main.async { done(.copied) }
                return
            }
            let saved = DispatchQueue.main.sync { Self.snapshot() }
            DispatchQueue.main.sync { Self.put(text) }
            Self.pressCommandV()
            // ⌘V 送出就回報：膠囊這時收起，跟字出現在畫面上同步；還原剪貼簿在佇列裡接著做（下一項照樣等它做完）
            DispatchQueue.main.async { done(.pasted) }
            Thread.sleep(forTimeInterval: Self.restoreDelay)
            DispatchQueue.main.sync { Self.restore(saved) }
        }
    }

    /// 使用者按著 ⌘⌥⌃⇧ 時送 ⌘V 會變成別的快捷鍵，等全部放開再貼，沒有時間上限。Fn 不影響 ⌘V。
    private static func waitForModifierRelease() {
        let mods: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
        while !CGEventSource.flagsState(.hidSystemState).intersection(mods).isEmpty {
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    private static func snapshot() -> [[(NSPasteboard.PasteboardType, Data)]] {
        // 延遲提供（promised）的資料只存得到當下讀得到的型別（2.4 已知限制）
        (NSPasteboard.general.pasteboardItems ?? []).map { item in
            item.types.compactMap { t in item.data(forType: t).map { (t, $0) } }
        }
    }

    private static func restore(_ items: [[(NSPasteboard.PasteboardType, Data)]]) {
        let pb = NSPasteboard.general
        pb.clearContents()
        guard !items.isEmpty else { return }
        pb.writeObjects(items.map { pairs in
            let item = NSPasteboardItem()
            for (t, d) in pairs { item.setData(d, forType: t) }
            return item
        })
    }

    private static func put(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setData(Data(), forType: transientType)  // 剪貼簿管理工具看到這個型別就不記錄
        pb.writeObjects([item])
    }

    private static func pressCommandV() {
        let src = CGEventSource(stateID: .privateState)
        let v = CGKeyCode(kVK_ANSI_V)
        for keyDown in [true, false] {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: v, keyDown: keyDown) else { continue }
            e.flags = .maskCommand  // 明確只帶 ⌘，不吃使用者實體按著的其他修飾鍵
            e.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
            e.post(tap: .cghidEventTap)
        }
    }
}
