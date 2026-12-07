import AppKit
import SayCaretCore
import SwiftUI

/// 詞庫頁的狀態（規則在 Core 的 `VocabEditor`）。錯誤：提示條。副作用：讀寫 `vocab.txt`。
@MainActor
final class VocabPageModel: ObservableObject {
    @Published private(set) var editor: VocabEditor
    @Published var input = ""

    init(url: URL) { editor = VocabEditor(url: url) }

    func reload() { editor.reload() }

    func submit() {
        if editor.add(input) { input = "" }
    }

    func remove(_ word: String) { editor.remove(word) }
}

struct VocabPageView: View {
    @ObservedObject var vocab: VocabPageModel
    @ObservedObject var model: AppModel
    @FocusState private var focused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    switch vocab.editor.banner {
                    case .readFailed: ErrorBanner(text: "詞庫讀不到，暫時不能修改")
                    case .writeFailed: ErrorBanner(text: "詞庫存不進去")
                    case nil: EmptyView()
                    }
                    if model.vocabTruncated { ErrorBanner(text: "詞太多，排在後面的詞這次沒用上", warning: true) }
                }
                .padding(.bottom, vocab.editor.banner != nil || model.vocabTruncated ? 16 : 0)
                VStack(alignment: .leading, spacing: 4) {
                    Text("詞庫").font(Fonts.title(30)).tracking(-0.3).foregroundStyle(Palette.fg)
                    Text("這些詞會提示給轉錄模型，中英夾雜、專有名詞會更準。").font(Fonts.ui(size: 14)).foregroundStyle(Palette.fg3)
                }
                .padding(.bottom, 20)
                FieldBox(height: 40, focused: focused) {
                    Icon(.plus, size: 15).foregroundStyle(Palette.fg3)
                    VocabInputField(text: $vocab.input, onSubmit: vocab.submit)
                        .focused($focused)
                }
                .frame(maxWidth: 520)
                .disabled(!vocab.editor.canEdit)
                .opacity(vocab.editor.canEdit ? 1 : 0.5)
                .padding(.bottom, 18)
                if vocab.editor.canEdit {
                    if vocab.editor.words.isEmpty {
                        Text("還沒有詞").foregroundStyle(Palette.fg3).padding(.top, 8)
                    } else {
                        FlowLayout(spacing: 8) {
                            ForEach(vocab.editor.words, id: \.self) { word in
                                Chip(word: word) { vocab.remove(word) }
                            }
                        }
                    }
                }
            }
            .padding(EdgeInsets(top: 36, leading: 44, bottom: 32, trailing: 44))
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct Chip: View {
    let word: String
    let remove: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Text(word).font(Fonts.ui(size: 14, weight: .medium)).foregroundStyle(Palette.fg)
            Button(action: remove) {
                Icon(.x, size: 12)
                    .foregroundStyle(hovering ? Palette.fg : Palette.fg4)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(hovering ? Palette.active : .clear))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .help("刪除")
        }
        .padding(.leading, 12).padding(.trailing, 6)
        .frame(height: 32)
        .background(Capsule().fill(Palette.sunken))
        .overlay(Capsule().strokeBorder(Palette.border, lineWidth: 1))
    }
}

/// 單行輸入框，但貼上的換行保留下來（PRD：貼上有換行時每一行當一個詞）；Return 送出。
private struct VocabInputField: NSViewRepresentable {
    @Binding var text: String
    let onSubmit: () -> Void

    func makeNSView(context: Context) -> NSTextField {
        let f = NSTextField()
        f.isBordered = false
        f.drawsBackground = false
        f.focusRingType = .none
        f.font = Fonts.nsUI(size: 14)
        f.placeholderAttributedString = NSAttributedString(
            string: "加一個詞，例如 Kubernetes",
            attributes: [.foregroundColor: NSColor(Palette.fg4), .font: Fonts.nsUI(size: 14)])
        f.cell?.isScrollable = true
        f.cell?.wraps = false
        f.delegate = context.coordinator
        return f
    }

    func updateNSView(_ f: NSTextField, context: Context) {
        context.coordinator.parent = self
        if f.stringValue != text { f.stringValue = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: VocabInputField
        init(_ parent: VocabInputField) { self.parent = parent }

        func controlTextDidChange(_ note: Notification) {
            guard let f = note.object as? NSTextField else { return }
            parent.text = f.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if selector == #selector(NSResponder.insertNewline(_:)) {
                parent.text = textView.string
                parent.onSubmit()
                return true
            }
            return false
        }
    }
}

/// 標籤依寬度換行排列。
struct FlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews)
        let h = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0, height: h)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews) {
            var x = bounds.minX
            for i in row.items {
                let s = subviews[i].sizeThatFits(.unspecified)
                subviews[i].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
                x += s.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row { var items: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(width: CGFloat, _ subviews: Subviews) -> [Row] {
        var rows: [Row] = [Row()]
        for i in subviews.indices {
            let s = subviews[i].sizeThatFits(.unspecified)
            if !rows[rows.count - 1].items.isEmpty && rows[rows.count - 1].width + spacing + s.width > width {
                rows.append(Row())
            }
            var r = rows[rows.count - 1]
            r.width += (r.items.isEmpty ? 0 : spacing) + s.width
            r.height = max(r.height, s.height)
            r.items.append(i)
            rows[rows.count - 1] = r
        }
        return rows.filter { !$0.items.isEmpty }
    }
}
