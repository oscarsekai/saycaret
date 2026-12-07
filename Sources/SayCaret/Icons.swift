import AppKit
import SayCaretCore
import SwiftUI

/// 設計稿的圖示（`prototype/ui-design/index.html` 的 `P` 表）：24×24、線寬 1.75、圓頭。
/// 用 SVG 交給 `NSImage(data:)`（macOS 14 起原生支援）做成 template 圖，顏色由使用處決定。
struct Icon: View {
    enum Name: String {
        case mic, copy, pencil, play, stop, search, settings, book, x, check, plus, refresh, folder, info
        case hand, bluetooth, alert, timer, mute, shield, keyboard, speaker
        case note, sparkle, up, export, more, chevronDown, chevronRight, cpu, trash
    }

    private static let paths: [Name: String] = [
        .mic: #"<rect x="9" y="3" width="6" height="11" rx="3"/><path d="M5.5 11a6.5 6.5 0 0 0 13 0M12 17.5V21M8.5 21h7"/>"#,
        .copy: #"<rect x="8.5" y="8.5" width="12" height="12" rx="2.5"/><path d="M15.5 8.5V6a2.5 2.5 0 0 0-2.5-2.5H6A2.5 2.5 0 0 0 3.5 6v7A2.5 2.5 0 0 0 6 15.5h2.5"/>"#,
        .pencil: #"<path d="M4 20h4L19 9a2.8 2.8 0 0 0-4-4L4 16z"/><path d="m13.5 6.5 4 4"/>"#,
        .play: #"<path d="M7 4.8v14.4a.8.8 0 0 0 1.2.7l11.3-7.2a.8.8 0 0 0 0-1.4L8.2 4.1a.8.8 0 0 0-1.2.7z" fill="black" stroke="none"/>"#,
        .stop: #"<rect x="6" y="6" width="12" height="12" rx="2" fill="black" stroke="none"/>"#,
        .search: #"<circle cx="11" cy="11" r="6.5"/><path d="m20 20-4.2-4.2"/>"#,
        .settings: #"<path d="M4 7h9M17 7h3M4 17h3M11 17h9"/><circle cx="15" cy="7" r="2.2"/><circle cx="9" cy="17" r="2.2"/>"#,
        .book: #"<path d="M5 18.5V6a2.5 2.5 0 0 1 2.5-2.5h11v13h-11A2.5 2.5 0 0 0 5 19a1.5 1.5 0 0 0 1.5 1.5h12"/><path d="M9 8h5.5"/>"#,
        .x: #"<path d="M6.5 6.5l11 11M17.5 6.5l-11 11"/>"#,
        .check: #"<path d="m5 12.5 4.5 4.5L19 7.5"/>"#,
        .plus: #"<path d="M12 5v14M5 12h14"/>"#,
        .refresh: #"<path d="M19.5 12a7.5 7.5 0 1 1-2.2-5.3M19.5 4v4.5H15"/>"#,
        .folder: #"<path d="M3.5 7A2.5 2.5 0 0 1 6 4.5h3.5l2 2H18A2.5 2.5 0 0 1 20.5 9v8.5A2.5 2.5 0 0 1 18 20H6a2.5 2.5 0 0 1-2.5-2.5z"/>"#,
        .info: #"<circle cx="12" cy="12" r="8.5"/><path d="M12 11v5M12 8h.01"/>"#,
        .hand: #"<path d="M8 13V5.5a1.5 1.5 0 0 1 3 0V11M11 10V4a1.5 1.5 0 0 1 3 0v6M14 10V5.5a1.5 1.5 0 0 1 3 0V14a6.5 6.5 0 0 1-6.5 6.5c-2.4 0-4-1.2-5.2-3L3.6 14.5a1.5 1.5 0 0 1 2.4-1.8L8 15"/>"#,
        .bluetooth: #"<path d="m7 7.5 10 9-5 4.5v-18l5 4.5-10 9"/>"#,
        .alert: #"<path d="M10.3 4.3 2.9 17.5A2 2 0 0 0 4.6 20.5h14.8a2 2 0 0 0 1.7-3L13.7 4.3a2 2 0 0 0-3.4 0z"/><path d="M12 9.5v4M12 17h.01"/>"#,
        .timer: #"<circle cx="12" cy="13" r="7.5"/><path d="M12 9.5V13l2 1.5M9.5 2.5h5"/>"#,
        .mute: #"<path d="M4 9.5h3.5L12 5.5v13l-4.5-4H4z"/><path d="m16 9.5 5 5M21 9.5l-5 5"/>"#,
        .shield: #"<path d="M12 3.5 5 6v5.5c0 4.5 3 7.6 7 9 4-1.4 7-4.5 7-9V6z"/>"#,
        .keyboard: #"<rect x="2.5" y="6" width="19" height="12" rx="2.5"/><path d="M6.5 10h.01M10 10h.01M14 10h.01M17.5 10h.01M7.5 14h9"/>"#,
        .speaker: #"<path d="M4 9.5h3.5L12 5.5v13l-4.5-4H4z"/><path d="M15.5 9a4 4 0 0 1 0 6M18 6.5a7.5 7.5 0 0 1 0 11"/>"#,
        // 以下是 notetaker 加的（設計稿 `P` 表同名圖示）
        .note: #"<path d="M14 3.5H7A2.5 2.5 0 0 0 4.5 6v12A2.5 2.5 0 0 0 7 20.5h10a2.5 2.5 0 0 0 2.5-2.5V9z"/><path d="M14 3.5V9h5.5M8.5 13h7M8.5 16.5h4.5"/>"#,
        .sparkle: #"<path d="M12 3.5 13.7 9a1.5 1.5 0 0 0 1 1l5.5 1.7-5.5 1.7a1.5 1.5 0 0 0-1 1L12 20l-1.7-5.6a1.5 1.5 0 0 0-1-1L3.8 11.7 9.3 10a1.5 1.5 0 0 0 1-1z"/>"#,
        .up: #"<path d="M12 19V5.5M6 11.5l6-6 6 6"/>"#,
        .export: #"<path d="M12 15V3.5M7.5 8 12 3.5 16.5 8M5 13v5.5A2 2 0 0 0 7 20.5h10a2 2 0 0 0 2-2V13"/>"#,
        .more: #"<circle cx="5.5" cy="12" r="1.3" fill="black" stroke="none"/><circle cx="12" cy="12" r="1.3" fill="black" stroke="none"/><circle cx="18.5" cy="12" r="1.3" fill="black" stroke="none"/>"#,
        .chevronDown: #"<path d="m6 9.5 6 6 6-6"/>"#,
        .chevronRight: #"<path d="m9.5 6 6 6-6 6"/>"#,
        .cpu: #"<rect x="6" y="6" width="12" height="12" rx="2.5"/><path d="M9.5 2.5V6M14.5 2.5V6M9.5 18v3.5M14.5 18v3.5M2.5 9.5H6M2.5 14.5H6M18 9.5h3.5M18 14.5h3.5"/>"#,
        .trash: #"<path d="M4.5 7h15M10 11v6M14 11v6M6.5 7l.8 12a1.7 1.7 0 0 0 1.7 1.5h6a1.7 1.7 0 0 0 1.7-1.5l.8-12M9 7V4.5h6V7"/>"#,
    ]

    @MainActor private static var cache: [Name: NSImage] = [:]

    /// template 圖；選單項目也用這個。
    @MainActor static func image(_ name: Name, size: CGFloat = 16) -> NSImage {
        let base = cache[name] ?? {
            let svg = #"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="black" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round">"#
                + (paths[name] ?? "") + "</svg>"
            let img = NSImage(data: Data(svg.utf8)) ?? NSImage()
            cache[name] = img
            return img
        }()
        let sized = base.copy() as! NSImage
        sized.size = NSSize(width: size, height: size)
        sized.isTemplate = true
        return sized
    }

    let name: Name
    let size: CGFloat

    init(_ name: Name, size: CGFloat = 16) {
        self.name = name
        self.size = size
    }

    var body: some View {
        Image(nsImage: Icon.image(name, size: size))
            .renderingMode(.template)
            .resizable()
            .frame(width: size, height: size)
    }
}

extension HintIcon {
    var icon: Icon.Name {
        switch self {
        case .hand: .hand
        case .xmark: .x
        case .bluetooth: .bluetooth
        case .mic: .mic
        case .alert: .alert
        case .timer: .timer
        case .mute: .mute
        case .shield: .shield
        case .note: .note
        case .speaker: .speaker
        }
    }
}

/// app 圖示（PRD app 圖示）：app 包裡的 `AppIcon.svg`。
enum AppIconImage {
    @MainActor static let image: NSImage = {
        // 開發時在 repo 根目錄直接跑執行檔（模擬、截圖模式）沒有 app 包，讀 repo 裡的同一張 SVG
        let candidates = [Bundle.main.url(forResource: "AppIcon", withExtension: "svg"),
                          URL(fileURLWithPath: "Resources/AppIcon.svg")]
        for url in candidates.compactMap({ $0 }) {
            if let img = NSImage(contentsOf: url) { return img }
        }
        return NSApp.applicationIconImage ?? NSImage()
    }()

    struct View: SwiftUI.View {
        let size: CGFloat
        var body: some SwiftUI.View {
            Image(nsImage: AppIconImage.image).resizable().interpolation(.high).frame(width: size, height: size)
        }
    }
}

/// 選單列圖示（PRD 選單列圖示）：app 圖示的單色版，20×20。template 圖，跟著選單列深淺色變黑或白；
/// 錯誤時右上加小三角形（同色），模型載入中半透明。紅點不能是 template（要保持紅色），由選單列另外疊上。
enum TrayIcon {
    private static let glyph = #"<g fill="black"><rect x="1.5" y="8" width="2" height="4" rx="1"/><rect x="4.6" y="5.5" width="2" height="9" rx="1"/><rect x="13.4" y="5.5" width="2" height="9" rx="1"/><rect x="16.5" y="8" width="2" height="4" rx="1"/></g><g stroke="black" stroke-width="1.6" stroke-linecap="round" fill="none"><path d="M10 4.5v11"/><path d="M7.6 3c1.4 0 2.4.5 2.4 1.5 0-1 1-1.5 2.4-1.5"/><path d="M7.6 17c1.4 0 2.4-.5 2.4-1.5 0 1 1 1.5 2.4 1.5"/></g>"#
    /// 右上的小三角形：圖案的右上角讓出位置（遮掉最右那根聲波的上緣），三角形是實心。
    private static let triangle = #"<path d="M17.3 0.6 20.2 5.8H14.4z" fill="black" stroke="black" stroke-width="0.6" stroke-linejoin="round"/>"#

    enum Variant { case plain, warning, dimmed }

    @MainActor static func image(_ variant: Variant) -> NSImage {
        let body = switch variant {
        case .plain: glyph
        case .warning: #"<g opacity="1">"# + glyph + "</g>" + triangle
        case .dimmed: #"<g opacity=".45">"# + glyph + "</g>"
        }
        let svg = #"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 20 20">"# + body + "</svg>"
        let img = NSImage(data: Data(svg.utf8)) ?? NSImage()
        img.size = NSSize(width: 18, height: 18)
        img.isTemplate = true
        return img
    }
}
