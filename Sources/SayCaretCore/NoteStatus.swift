import Foundation

/// 整理逐字稿目前的進展（轉錄程序送第一個 `note_progress` 才算開始，CONTRACT 3.1 表、決策 4）。
public enum FinalizePhase: Equatable, Sendable {
    /// 排隊中，或等轉錄程序 ready。
    case queued
    /// 正在整理；`percent` 0–100。
    case running(percent: Int)
}

/// 狀態顯示對照與清單內容（CONTRACT 3.1 表、2.8、PRD T42）。純函式，清單與筆記視窗共用。
public enum NoteStatusText {
    /// 清單上的狀態字。`refreshing`＝重新整理逐字稿排隊或進行中，優先顯示（speakers 第 9 條、DECISIONS 28）。
    public static func list(_ note: Note, phase: FinalizePhase = .queued, refreshing: Bool = false) -> String {
        if refreshing { return self.refreshing(phase) }
        switch note.status {
        case .recording: return "錄音中"
        case .finalizing:
            if case .running = phase { return "整理中" }
            return "整理中（排隊）"
        case .done:
            if note.finalizeError != nil { return "整理失敗" }
            return note.interrupted ? "完成（曾中斷）" : "完成"
        }
    }

    /// 筆記視窗上的狀態字。
    public static func window(_ note: Note, phase: FinalizePhase = .queued) -> String {
        switch note.status {
        case .recording: return "聆聽中…"
        case .finalizing:
            if case .running(let p) = phase { return "整理逐字稿中 \(min(max(p, 0), 100))%" }
            return "整理中（排隊）"
        case .done: return list(note)
        }
    }

    /// 重新整理逐字稿排隊或進行中的狀態字「重新整理中 N%」（speakers 第 9 條）；清單與筆記視窗都用這個，排隊是 0%。
    public static func refreshing(_ phase: FinalizePhase) -> String { "重新整理中 \(refreshPercent(phase))%" }

    /// 重新整理的百分比（筆記視窗的進度條）：排隊是 0，跑起來後限在 0–100。
    public static func refreshPercent(_ phase: FinalizePhase) -> Int {
        runningPercent(phase) ?? 0
    }

    /// 清單列的進度條（整理中、重新整理中）：收到第一個進度後才有、限在 0–100；排隊或其他狀態回 nil（不畫）。
    public static func listProgress(_ note: Note, phase: FinalizePhase, refreshing: Bool) -> Int? {
        guard note.status == .finalizing || refreshing else { return nil }
        return runningPercent(phase)
    }

    private static func runningPercent(_ phase: FinalizePhase) -> Int? {
        if case .running(let p) = phase { return min(max(p, 0), 100) }
        return nil
    }

    /// 清單的摘要標記：正在產生「摘要中」，有摘要「有摘要」，其他不顯示。
    public static func summaryBadge(_ note: Note, generating: Bool) -> String? {
        if generating { return "摘要中" }
        return note.summary == nil ? nil : "有摘要"
    }

    /// 錄音中、整理中（含排隊）的不能刪（PRD T42）。
    public static func canDelete(_ note: Note) -> Bool { note.status == .done }
}

/// 「筆記」頁清單的內容：錄音中那份只放橫幅，其他由新到舊（2.8、T42）。
public struct NoteListContent: Equatable, Sendable {
    public let recording: Note?
    public let rest: [Note]

    public init(notes: [Note]) {
        let current = notes.filter { $0.status == .recording }.max { $0.createdAt < $1.createdAt }
        recording = current
        rest = notes.filter { $0.id != current?.id }.sorted { $0.createdAt > $1.createdAt }
    }

    /// 空狀態字：完全沒有筆記也沒在錄 →「還沒有筆記」（整頁）；只有正在錄的那份 →「還沒有其他筆記」（清單區）。
    public var emptyText: String? {
        guard rest.isEmpty else { return nil }
        return recording == nil ? "還沒有筆記" : "還沒有其他筆記"
    }
}

/// 各份筆記整理逐字稿的進展：送出 `note_finalize` 時是「排隊」，收到第一個 `note_progress` 才算開始（決策 4）。
/// app 把 `Transcriber.NoteEvent` 餵進來，清單與筆記視窗用 `phase(_:)` 取狀態字。
public struct FinalizePhases: Sendable {
    private var phases: [String: FinalizePhase] = [:]

    public init() {}

    public mutating func queued(_ noteID: String) { phases[noteID] = .queued }

    public mutating func apply(_ event: Transcriber.NoteEvent) {
        switch event {
        case .progress(let id, let done, let total):
            let pct = total > 0 ? Int((done / total * 100).rounded(.down)) : 0
            phases[id] = .running(percent: min(max(pct, 0), 100))
        case .finalized(let id, _, _, _, _), .finalizeFailed(let id, _):
            phases[id] = nil
        default:
            break
        }
    }

    /// 沒記錄（還沒送出、已結束）視為排隊。
    public func phase(_ noteID: String) -> FinalizePhase { phases[noteID] ?? .queued }
}
