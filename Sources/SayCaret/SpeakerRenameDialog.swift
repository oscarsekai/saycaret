import SayCaretCore
import SwiftUI

/// 改名框打開那一刻決定的東西（speakers 第 6、7、8 條）。
struct SpeakerRenameRequest: Identifiable, Equatable {
    let speakerID: String
    /// 標題用的顯示名字（「說話者 2」或名字）。
    let displayName: String
    /// 輸入框一開始的字：有名字的帶入名字，「說話者 N」帶空的（那是保留的名字）。
    let initialText: String
    /// 這份筆記的每段聲紋讀不到：框下只寫讀不到，不顯示第一次提示（第 7 條）。
    let voiceprintsReadable: Bool
    /// 這台 Mac 第一次打開改名框（第 8 條）。
    let firstTime: Bool
    var id: String { speakerID }
}

/// 改名框與「合併到 {名字}？」確認（設計稿 `.dlg`）。打的字在取消合併後還在。
/// 錯誤：擋下的原因（`SpeakerEditResult.rejected`）顯示在輸入框下。副作用：按確定呼叫 `submit`、確認合併呼叫 `merge`。
struct SpeakerRenameDialog: View {
    let request: SpeakerRenameRequest
    /// 記住的人目前的名字（供選擇）。
    let knownNames: [String]
    let submit: (String) -> SpeakerEditResult
    let merge: (SpeakerTarget) -> Void
    let close: () -> Void
    @State private var text: String
    @State private var error: String?
    @State private var confirming: Confirm?
    @FocusState private var focused: Bool

    struct Confirm: Equatable {
        let target: SpeakerTarget
        let name: String
    }

    /// `text`、`error`、`confirming` 只給截圖模式指定畫面狀態。
    init(request: SpeakerRenameRequest, knownNames: [String], submit: @escaping (String) -> SpeakerEditResult,
         merge: @escaping (SpeakerTarget) -> Void, close: @escaping () -> Void,
         text: String? = nil, error: String? = nil, confirming: Confirm? = nil) {
        self.request = request
        self.knownNames = knownNames
        self.submit = submit
        self.merge = merge
        self.close = close
        _text = State(initialValue: text ?? request.initialText)
        _error = State(initialValue: error)
        _confirming = State(initialValue: confirming)
    }

    /// 打了字就只留開頭對得上的名字（照第 6 條的名字比對）；全部對不上就不顯示清單。
    private var suggestions: [String] {
        let typed = SpeakerName.key(text)
        guard !typed.isEmpty else { return knownNames }
        return knownNames.filter { SpeakerName.key($0).hasPrefix(typed) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let confirming {
                Text("合併到 \(confirming.name)？").font(Fonts.ui(size: 17, weight: .semibold)).foregroundStyle(Palette.fg)
                buttons(cancel: { self.confirming = nil; focused = true }, okTitle: "合併", returnKey: true) {
                    merge(confirming.target)
                    close()
                }
            } else {
                form
            }
        }
        .padding(24)
        .frame(width: 400)
        .background(Palette.surface)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .shadow(color: .black.opacity(0.35), radius: 30, y: 24)
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.black.opacity(0.1), lineWidth: 0.5))
        .onExitCommand(perform: close)
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("幫「\(request.displayName)」改名").font(Fonts.ui(size: 17, weight: .semibold)).foregroundStyle(Palette.fg)
                .padding(.bottom, 14)
            FieldBox(focused: focused) {
                TextField("", text: $text, prompt: Text("名字").foregroundColor(Palette.fg4))
                    .textFieldStyle(.plain).font(Fonts.ui(size: 14)).foregroundStyle(Palette.fg)
                    .focused($focused)
                    .onSubmit(confirm)
            }
            if let error {
                Text(error).font(Fonts.ui(size: 12)).foregroundStyle(Palette.rec).padding(.top, 6)
            }
            if !suggestions.isEmpty {
                Overline(text: "記住的人").padding(.top, 12)
                FlowLayout(spacing: 6) {
                    ForEach(suggestions, id: \.self) { name in
                        Button { text = name; error = nil } label: {
                            Text(name).font(Fonts.ui(size: 12, weight: .medium)).foregroundStyle(Palette.fg2)
                                .padding(.horizontal, 12).frame(height: 28)
                                .background(Capsule().fill(Palette.surface))
                                .overlay(Capsule().strokeBorder(Palette.borderStrong, lineWidth: 1))
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 6)
            }
            if let hint {
                Text(hint.text).font(Fonts.ui(size: 12)).foregroundStyle(hint.warn ? Palette.warn : Palette.fg3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12)
            }
            // 輸入框按 Return 走 onSubmit；確定鍵不再綁 Return，免得一次送兩遍
            buttons(cancel: close, okTitle: "確定", returnKey: false, ok: confirm)
        }
        .onAppear { focused = true }
        .onChange(of: text) { _, _ in error = nil }
    }

    /// 框下小字（第 7、8 條）：聲紋讀不到優先，只寫讀不到；否則第一次打開才顯示會記住聲紋。
    private var hint: (text: String, warn: Bool)? {
        if !request.voiceprintsReadable { return ("這份筆記的聲紋讀不到，改名不會記住這個人", true) }
        if request.firstTime { return ("會記住這個人的聲紋，可以在設定刪除", false) }
        return nil
    }

    private func buttons(cancel: @escaping () -> Void, okTitle: String, returnKey: Bool,
                         ok: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Spacer()
            Button("取消", action: cancel).buttonStyle(SecondaryButtonStyle())
            Button(okTitle, action: ok).buttonStyle(PrimaryButtonStyle())
                .keyboardShortcut(returnKey ? KeyboardShortcut.defaultAction : nil)
        }
        .padding(.top, 18)
    }

    private func confirm() {
        switch submit(text) {
        case .rejected(let reason): error = reason
        case .confirmMerge(let into, let name): confirming = Confirm(target: into, name: name)
        case .applied: close()
        }
    }
}
