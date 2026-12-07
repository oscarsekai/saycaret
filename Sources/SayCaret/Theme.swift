import AppKit
import SayCaretCore
import SwiftUI

/// 設計稿 `:root` 與 `[data-theme="dark"]` 的色票（PRD 主題色；淺色是使用者 2026-11-26 定案的霧藍，設計稿 384d016）。
/// 主視窗、設定、權限說明的顏色只從這裡取，換色票只改這裡的值。顏色跟著所在視窗的外觀自動換淺色或深色；
/// 膠囊與提示卡一律黑底，不用這組。
enum Palette {
    private static func dynamic(_ light: UInt32, _ dark: UInt32, alpha: CGFloat = 1) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor(hex: isDark ? dark : light, alpha: alpha)
        })
    }

    static let win = dynamic(0xE6EAEF, 0x202020)
    static let surface = dynamic(0xF5F7FA, 0x1A1A1A)
    static let sunken = dynamic(0xEBEEF3, 0x232322)
    static let sec = dynamic(0xDDE3EA, 0x30302F)
    static let hover = dynamic(0xE3E8EE, 0x2A2A29)
    static let active = dynamic(0xD6DDE6, 0x333331)
    static let border = dynamic(0xDFE4EA, 0x2E2E2D)
    static let borderStrong = dynamic(0xCBD3DD, 0x3A3A38)
    static let fg = dynamic(0x1B2129, 0xE9E8E1)
    static let fg2 = dynamic(0x3D4653, 0xC9C8C1)
    static let fg3 = dynamic(0x66707E, 0x9D9C98)
    static let fg4 = dynamic(0x98A1AD, 0x6B6A66)
    static let primary = dynamic(0x1B2129, 0xF3F2EC)
    static let onPrimary = dynamic(0xF6F8FB, 0x1A1A1A)
    static let accent = dynamic(0xD0612F, 0xF08A54)
    static let accentSoft = dynamic(0xF5E2D6, 0x3B2619)
    static let rec = dynamic(0xD9443F, 0xFF6369)
    static let ok = dynamic(0x2F7D55, 0x34D399)
    static let okSoft = dynamic(0xDBEBE1, 0x133027)
    static let warn = dynamic(0xB3470F, 0xFB923C)
    static let warnSoft = dynamic(0xF5E3D2, 0x3A2414)
    static let switchOff = dynamic(0xC5C0B3, 0x4A4946)
    /// 筆記視窗逐字稿：「對方」的顏色與氣泡底、「我」的氣泡底（設計稿 `--them`、`--them-soft`、`--me-soft`）。
    static let them = dynamic(0x24706A, 0x5EC9B6)
    static let themSoft = dynamic(0xDBEAE7, 0x18302C)
    static let meSoft = dynamic(0xEBEEF3, 0x2A2A29)
    /// 說話者的固定顏色（speakers 第 12 條、設計稿 `--sp0`…`--sp5` 與 `-soft`）：「我」以外依說話者表的顏色序號循環取；
    /// 「我」不在這組，沿用 accent／meSoft。
    private static let speakerColors: [(fg: Color, soft: Color)] = [
        (dynamic(0x24706A, 0x5EC9B6), dynamic(0xDBEAE7, 0x18302C)),
        (dynamic(0x3A62B5, 0x84A7F2), dynamic(0xDFE6F4, 0x1C2639)),
        (dynamic(0x7B4FAE, 0xB796EC), dynamic(0xEBE3F4, 0x2A2239)),
        (dynamic(0x4F7A22, 0x9FD06C), dynamic(0xE2ECD6, 0x21301A)),
        (dynamic(0xAD3F78, 0xF08DBF), dynamic(0xF4DFEA, 0x3A1D2C)),
        (dynamic(0x8A6914, 0xE3C164), dynamic(0xF0E8D1, 0x342B14)),
    ]
    /// 顏色序號超過就從頭循環。
    static func speaker(_ index: Int) -> (fg: Color, soft: Color) {
        let n = speakerColors.count
        return speakerColors[(index % n + n) % n]
    }
    /// `.btn.ghost:hover` 的底色（設計稿寫死 rgba(197,192,179,.22)，兩種外觀都一樣）。
    static let ghostHover = Color(hex: 0xC5C0B3, opacity: 0.22)
    /// 設定、改正對話框後面的遮罩。
    static let scrim = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 0, alpha: 0.5) : NSColor(srgbRed: 20 / 255, green: 16 / 255, blue: 10 / 255, alpha: 0.28)
    })
    /// 「失敗」標籤、紅色提示條：rec 混 14%／7% 的透明。
    static func recTint(_ amount: Double) -> Color { rec.opacity(amount) }

    /// 狀態卡、選單、「關於」的色點（PRD：就緒＝綠、模型載入中＝橘、其他＝紅）。
    static func dot(_ tone: AppStatus.Tone) -> Color {
        switch tone {
        case .ready: ok
        case .loading: accent
        case .error: rec
        }
    }
}

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}

extension Color {
    init(hex: UInt32, opacity: Double = 1) { self.init(nsColor: NSColor(hex: hex, alpha: opacity)) }
}

/// 膠囊與提示卡的色票（設計稿 `.capsule`、`.card`）：一律黑底，不跟外觀設定走，所以不放進 `Palette`。
enum CapsulePalette {
    static let body = Color(hex: 0x0B0B0B)
    static let capsuleBorder = Color(hex: 0x30302F)
    static let cardBorder = Color(hex: 0x262625)
    /// 提示卡圖示底、× 滑過的底。
    static let raised = Color(hex: 0x222221)
    /// 展開後的「聽寫」鍵。
    static let button = Color(hex: 0x2A2A29)
    /// 鎖定錄音的停止鍵底。
    static let stopButton = Color(hex: 0x2C2C2B)
    static let fg = Color(hex: 0xFCFCFB)
    static let fg2 = Color(hex: 0xD8D7D1)
    static let fg3 = Color(hex: 0xB3B2AD)
    static let fg4 = Color(hex: 0x71716E)
    /// 鎖頭、「載入中」。
    static let muted = Color(hex: 0x9D9C98)
    /// 主要按鈕（淺底）上的字。
    static let ink = Color(hex: 0x1A1A1A)
    static let pressed = Color(hex: 0xE9E8E1)
    static let orange = Color(hex: 0xFFB37A)
    static let red = Color(hex: 0xFF7A7F)
    /// 轉錄中繞著膠囊轉的光圈。
    /// 筆記錄音中的紅點（設計稿 `.rdot`）、紅點膠囊的邊框（rgba(255,90,95,.45)）。
    static let recDot = Color(hex: 0xFF5A5F)
    static let noteRecBorder = Color(hex: 0xFF5A5F, opacity: 0.45)
    /// 展開後「筆記」鍵的圖示、鍵之間的分隔線。
    static let noteIcon = Color(hex: 0xFF7A7F)
    static let separator = Color(hex: 0x3A3A38)
    /// 開會提醒長條卡（設計稿 `.pillcard`）：底色、邊框。
    static let barBody = Color(hex: 0x1B1B1A)
    static let barBorder = Color(hex: 0x30302F)
    static let transcribingRing = [0xFFD6A8, 0xDD6431, 0xFFF1E0, 0xB9461D, 0xFFD6A8].map { Color(hex: $0) }
}

/// 字型（PRD 字型）：全部畫面的字型只在這裡決定。英文、數字用打包進 app 的 Roboto（`Resources/Fonts`，OFL 授權檔在旁邊），
/// 中文落到蘋方（PingFang TC）；頁面大標題也用 Roboto，靠字重與字級區分。Roboto 註冊失敗時整套退回系統字體（記在 app.log）。
enum Fonts {
    private static let family = "Roboto"
    private static let cjkFamily = "PingFang TC"
    @MainActor private static var robotoReady = false

    /// 啟動時呼叫一次：只註冊給這個 process 用，不裝進使用者的字型冊。
    @MainActor static func register() {
        let candidates = [Bundle.main.url(forResource: "Roboto", withExtension: "ttf", subdirectory: "Fonts"),
                          URL(fileURLWithPath: "Resources/Fonts/Roboto.ttf")]  // 開發時在 repo 根目錄直接跑執行檔
        guard let url = candidates.compactMap({ $0 }).first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            AppLog.write("字型：找不到 Roboto.ttf，改用系統字體")
            return
        }
        var error: Unmanaged<CFError>?
        if CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error) {
            robotoReady = true
        } else {
            AppLog.write("字型：Roboto 註冊失敗，改用系統字體（\(error?.takeRetainedValue().localizedDescription ?? "不明")）")
        }
    }

    /// AppKit 元件用的字型；SwiftUI 的 `ui`、`title` 也從這裡來，所以兩邊一樣。
    @MainActor static func nsUI(size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        let system = NSFont.systemFont(ofSize: size, weight: weight)
        guard robotoReady else { return system }
        let traits: [NSFontDescriptor.TraitKey: Any] = [.weight: weight]
        let cjk = NSFontDescriptor(fontAttributes: [.family: cjkFamily, .traits: traits])
        let descriptor = NSFontDescriptor(fontAttributes: [.family: family, .traits: traits, .cascadeList: [cjk]])
        return NSFont(descriptor: descriptor, size: size) ?? system
    }

    /// 內文、按鈕、標籤等一般文字。
    @MainActor static func ui(size: CGFloat, weight: NSFont.Weight = .regular) -> Font { Font(nsUI(size: size, weight: weight)) }

    /// 頁面大標題（「聽寫」「詞庫」、權限說明的大標題）：設計稿 `.serif` 改成 Roboto 600、字距 -.01em（字距由呼叫端 `.tracking` 給）。
    @MainActor static func title(_ size: CGFloat) -> Font { ui(size: size, weight: .semibold) }

    /// 設計稿 `.overline`：11px、600、字距 .075em、灰。
    @MainActor static var overline: Font { ui(size: 11, weight: .semibold) }
}

/// 「外觀」設定（PRD 設定 › 一般）：主視窗、設定、權限說明視窗跟著走；存在 UserDefaults，預設跟隨系統。
enum AppearanceSetting: String, CaseIterable {
    case system, light, dark

    static let key = "appearance"

    var title: String {
        switch self {
        case .system: "跟隨系統"
        case .light: "淺色"
        case .dark: "深色"
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }

    static func load(_ defaults: UserDefaults) -> AppearanceSetting {
        defaults.string(forKey: key).flatMap(AppearanceSetting.init(rawValue:)) ?? .system
    }
}

// MARK: - 共用元件（設計稿 .btn、.iconbtn、.field、.kbd、.tag、.switch、.radio）

struct PrimaryButtonStyle: ButtonStyle {
    var small = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Fonts.ui(size: small ? 13 : 14, weight: .medium))
            .foregroundStyle(Palette.onPrimary)
            .padding(.horizontal, small ? 10 : 14)
            .frame(height: small ? 28 : 32)
            .background(RoundedRectangle(cornerRadius: 8).fill(Palette.primary))
            .opacity(configuration.isPressed ? 0.85 : 1)
            .contentShape(Rectangle())
    }
}

struct SecondaryButtonStyle: ButtonStyle {
    var small = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Fonts.ui(size: small ? 13 : 14, weight: .semibold))
            .foregroundStyle(Palette.fg)
            .padding(.horizontal, small ? 10 : 14)
            .frame(height: small ? 28 : 32)
            .background(RoundedRectangle(cornerRadius: 8).fill(configuration.isPressed ? Palette.active : Palette.sec))
            .contentShape(Rectangle())
    }
}

/// `.btn.ghost`：平常沒有底色，滑過淡淡的底。
struct GhostButtonStyle: ButtonStyle {
    var small = true
    /// 設計稿 `.btn.danger`：紅字（刪除）。
    var danger = false
    func makeBody(configuration: Configuration) -> some View {
        GhostBody(configuration: configuration, small: small, danger: danger)
    }

    private struct GhostBody: View {
        let configuration: Configuration
        let small: Bool
        let danger: Bool
        @State private var hovering = false
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            configuration.label
                .font(Fonts.ui(size: small ? 13 : 14, weight: .medium))
                .foregroundStyle(danger ? Palette.rec : Palette.fg)
                .opacity(enabled ? 1 : 0.4)  // 筆記錄音中三組快捷鍵的「編輯」要看得出停用（T5）
                .padding(.horizontal, small ? 10 : 14)
                .frame(height: small ? 28 : 32)
                .background(RoundedRectangle(cornerRadius: 8)
                    .fill(enabled && (hovering || configuration.isPressed) ? Palette.ghostHover : .clear))
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}

/// `.btn.outline`。
struct OutlineButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(enabled ? 1 : 0.4)
            .font(Fonts.ui(size: 13, weight: .medium))
            .foregroundStyle(Palette.fg)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 8).fill(configuration.isPressed ? Palette.hover : Palette.surface))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Palette.borderStrong, lineWidth: 1))
            .contentShape(Rectangle())
    }
}

/// `.iconbtn`：28×28、圓角 7、灰，滑過有底色。
struct IconButton: View {
    let icon: Icon.Name
    var size: CGFloat = 15
    var help: String
    var tint: Color = Palette.fg3
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Icon(icon, size: size)
                .foregroundStyle(hovering ? Palette.fg : tint)
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 7).fill(hovering ? Palette.hover : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { hovering = $0 }
        .accessibilityLabel(help)
    }
}

/// `.kbd` 鍵帽：快捷鍵每顆鍵一個。
struct Keycaps: View {
    let keys: [String]
    var body: some View {
        HStack(spacing: 4) {
            ForEach(keys.indices, id: \.self) { i in
                Text(keys[i])
                    .font(Fonts.ui(size: 12, weight: .semibold))
                    .foregroundStyle(Palette.fg2)
                    .padding(.horizontal, 6)
                    .frame(minWidth: 22, minHeight: 22)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Palette.surface))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Palette.borderStrong, lineWidth: 1))
                    .background(RoundedRectangle(cornerRadius: 6).fill(Palette.borderStrong).offset(y: 1))
                    .fixedSize()
            }
        }
    }
}

/// `.tag`：20 高的小標籤。
struct Tag: View {
    enum Kind { case plain, ok, warn, rec, accent }
    let text: String
    var kind: Kind = .plain

    var body: some View {
        let (bg, fg): (Color, Color) = switch kind {
        case .plain: (Palette.sec, Palette.fg3)
        case .ok: (Palette.okSoft, Palette.ok)
        case .warn: (Palette.warnSoft, Palette.warn)
        case .rec: (Palette.recTint(0.14), Palette.rec)
        case .accent: (Palette.accentSoft, Palette.accent)
        }
        Text(text)
            .font(Fonts.ui(size: 11, weight: .semibold))
            .foregroundStyle(fg)
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(RoundedRectangle(cornerRadius: 6).fill(bg))
            .fixedSize()
    }
}

/// `.field`：32 高、圓角 8、內框線，focus 時框線加粗。
struct FieldBox<Content: View>: View {
    var height: CGFloat = 32
    var focused = false
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 8) { content }
            .padding(.horizontal, 10)
            .frame(height: height)
            .background(RoundedRectangle(cornerRadius: 8).fill(Palette.surface))
            .overlay(RoundedRectangle(cornerRadius: 8)
                .strokeBorder(focused ? Palette.fg4 : Palette.borderStrong, lineWidth: focused ? 2 : 1))
    }
}

/// `.switch`：36×22。
struct ToggleSwitch: View {
    let isOn: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule().fill(isOn ? Palette.primary : Palette.switchOff).frame(width: 36, height: 22)
                Circle().fill(isOn && scheme == .dark ? Color(hex: 0x1A1A1A) : .white)
                    .frame(width: 18, height: 18)
                    .shadow(color: .black.opacity(0.2), radius: 1, y: 1)
                    .padding(2)
            }
            .animation(.timingCurve(0.3, 1.4, 0.5, 1, duration: 0.2), value: isOn)
        }
        .buttonStyle(.plain)
    }
}

/// `.radio`：16×16。
struct RadioDot: View {
    let on: Bool
    var body: some View {
        Circle()
            .strokeBorder(on ? Palette.primary : Palette.fg4, lineWidth: on ? 5 : 1.5)
            .frame(width: 16, height: 16)
    }
}

/// 設計稿 `.dot`：7px 色點。
struct StatusDot: View {
    let color: Color
    var size: CGFloat = 7
    var body: some View { Circle().fill(color).frame(width: size, height: size) }
}

/// `.overline` 文字。
struct Overline: View {
    let text: String
    var body: some View {
        Text(text).font(Fonts.overline).tracking(11 * 0.075).foregroundStyle(Palette.fg3)
    }
}
