import AppKit
import SayCaretCore
import SwiftUI

/// 開會提醒的長條卡（設計稿 `.pillcard`、CONTRACT 2.2）：左邊 app 圖示、「{app} 正在用麥克風」加小字、「開始」鍵、小字連結「這個 app 不再提醒」。
/// 點卡片本體＝點「開始」。圖示拿不到時用麥克風圖示（T7）。錯誤：無。副作用：只透過 `tap` 回報按鈕。
struct MeetingBarCard: View {
    let hint: Hint
    let tap: (Hint.Button) -> Void
    @State private var appeared = false

    private var bundleID: String? {
        if case .meetingReminder(let id, _, _) = hint { return id }
        return nil
    }

    var body: some View {
        HStack(spacing: 10) {
            appIcon
            VStack(alignment: .leading, spacing: 0) {
                Text(hint.title).font(Fonts.ui(size: 13, weight: .medium)).foregroundStyle(CapsulePalette.fg)
                Text(hint.body).font(Fonts.ui(size: 11)).foregroundStyle(CapsulePalette.muted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .lineLimit(1)
            if let first = hint.buttons.first {
                Button(first.title) { tap(first) }.buttonStyle(BarStartButtonStyle())
            }
            if hint.buttons.count > 1 {
                Button(hint.buttons[1].title) { tap(hint.buttons[1]) }.buttonStyle(BarLinkButtonStyle())
            }
        }
        .padding(.leading, 10).padding(.trailing, 10)
        .frame(width: 460, height: 48)
        .background(CapsulePalette.barBody)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(CapsulePalette.barBorder, lineWidth: 1.5))
        .contentShape(RoundedRectangle(cornerRadius: 16))
        .onTapGesture { if let first = hint.buttons.first { tap(first) } }  // 點本體也開始（T7）
        .scaleEffect(x: appeared ? 1 : 0.5, y: appeared ? 1 : 0.2, anchor: .bottom)
        .opacity(appeared ? 1 : 0)
        .onAppear { withAnimation(.timingCurve(0.2, 1.2, 0.35, 1, duration: 0.42)) { appeared = true } }
    }

    @ViewBuilder
    private var appIcon: some View {
        if let id = bundleID, let image = MeetingAppResolver.icon(bundleID: id) {
            Image(nsImage: image).resizable().interpolation(.high).frame(width: 28, height: 28)
        } else {
            Icon(.mic, size: 16).foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 8).fill(CapsulePalette.raised))
        }
    }
}

/// 設計稿 `.pillcard .nbtn`：淺底深字、高 30、圓角 10。
private struct BarStartButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Fonts.ui(size: 13, weight: .semibold))
            .foregroundStyle(CapsulePalette.ink)
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 10).fill(configuration.isPressed ? CapsulePalette.pressed : CapsulePalette.fg))
            .contentShape(Rectangle())
    }
}

/// 「這個 app 不再提醒」：小字連結，滑過變亮。
private struct BarLinkButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        LinkBody(configuration: configuration)
    }

    private struct LinkBody: View {
        let configuration: Configuration
        @State private var hovering = false
        var body: some View {
            configuration.label
                .font(Fonts.ui(size: 11))
                .foregroundStyle(hovering || configuration.isPressed ? Color.white : CapsulePalette.muted)
                .padding(.horizontal, 6)
                .frame(height: 30)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}
