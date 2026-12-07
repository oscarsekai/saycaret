import Foundation

/// 整理逐字稿回來的說話者部分（speakers tasks.md「協定」）。`error` 不是 nil＝分說話者失敗，段只標「我／對方」。
public struct SpeakerFinalizeResult: Equatable, Sendable {
    public var groups: [NoteSpeakerTable.Group]
    /// 跟段同順序。
    public var voiceprints: [NoteVoiceprints.Entry]
    public var error: String?

    public init(groups: [NoteSpeakerTable.Group], voiceprints: [NoteVoiceprints.Entry], error: String?) {
        self.groups = groups; self.voiceprints = voiceprints; self.error = error
    }
}

/// 整理逐字稿完成後寫回筆記（第一次整理與重新整理，speakers 第 5、7、9、10 條）。純函式。
public enum NoteFinalizeApply {
    public struct Output: Equatable, Sendable {
        public var note: Note
        /// 要一起寫出的每段聲紋檔；nil＝不寫（分說話者失敗、重新整理失敗）。
        public var voiceprints: NoteVoiceprints?
        /// 認出、而且還在清單上的人：「最後出現」改成這份筆記的錄音日期（只會往後改）。
        public var recognized: [String]
    }

    /// 第一次整理（含接手後重新送的整理）。分說話者失敗 → 段只標「我／對方」、`speaker_error` 帶原因，不做部分成功。
    public static func first(_ note: Note, segments: [Note.Segment], echoDropped: Int,
                             speakers: SpeakerFinalizeResult?, people: [KnownPerson]) -> Output {
        var n = note
        n.liveSegments = n.transcriptSource == .final ? n.liveSegments : n.segments
        n.transcriptSource = .final
        n.echoDropped = echoDropped
        n.finalizeError = nil
        n.status = .done
        n.finalizeCount = max(n.finalizeCount, 1)
        return fill(n, segments: segments, speakers: speakers, people: people)
    }

    /// 重新整理（第 9 條）：完整成功（含分說話者）才換掉，整理次數加 1、摘要標「逐字稿已更新」、兩個錯誤清空；
    /// 分說話者失敗 → 原本的全部保留，`refresh_error` 存原因。轉錄本身失敗走 `refreshFailed`。
    /// 例外：第一次整理就整個失敗的筆記（有 `finalize_error`）轉錄成功就換上，分說話者失敗只標「我／對方」、
    /// `speaker_error` 帶原因（DECISIONS 40，使用者 11-30 決定：不然模型不在時永遠拿不回整理過的逐字稿）。
    public static func refreshed(_ note: Note, segments: [Note.Segment], echoDropped: Int,
                                 speakers: SpeakerFinalizeResult?, people: [KnownPerson]) -> Output {
        let rescue = note.finalizeError != nil
        if !rescue {
            guard let speakers, speakers.error == nil else {
                return Output(note: refreshFailed(note, reason: speakers?.error ?? noResult), voiceprints: nil,
                              recognized: [])
            }
            guard speakers.voiceprints.count == segments.count else {
                return Output(note: refreshFailed(note, reason: mismatch), voiceprints: nil, recognized: [])
            }
        }
        var n = note
        n.liveSegments = n.transcriptSource == .final ? n.liveSegments : n.segments
        n.transcriptSource = .final
        n.echoDropped = echoDropped
        n.finalizeError = nil
        n.finalizeCount += 1
        n.refreshError = nil
        if n.summary != nil { n.summary?.stale = true }
        // 救回整理失敗的筆記時，沒帶分說話者結果也算分說話者失敗（要顯示原因）
        let result = speakers ?? (rescue ? SpeakerFinalizeResult(groups: [], voiceprints: [], error: noResult) : nil)
        return fill(n, segments: segments, speakers: result, people: people)
    }

    private static let mismatch = "分說話者的結果對不上"
    private static let noResult = "沒有分說話者的結果"

    public static func refreshFailed(_ note: Note, reason: String) -> Note {
        var n = note
        n.refreshError = reason
        return n
    }

    private static func fill(_ note: Note, segments: [Note.Segment], speakers: SpeakerFinalizeResult?,
                             people: [KnownPerson]) -> Output {
        var n = note
        guard let speakers, speakers.error == nil, speakers.voiceprints.count == segments.count else {
            n.segments = segments.map { var s = $0; s.speaker = nil; return s }
            n.speakers = nil
            n.speakerError = speakers?.error ?? (speakers == nil ? nil : mismatch)
            return Output(note: n, voiceprints: nil, recognized: [])
        }
        let built = NoteSpeakerTable.build(groups: speakers.groups, segments: segments, people: people)
        n.segments = segments
        n.speakers = built.speakers
        n.nextSpeakerNumber = built.nextSpeakerNumber
        n.nextColorIndex = built.nextColorIndex
        n.speakerError = nil
        return Output(note: n, voiceprints: NoteVoiceprints(finalizeCount: n.finalizeCount, segments: speakers.voiceprints),
                      recognized: built.recognized)
    }
}

/// 「重新整理逐字稿」可不可以按、逐字稿上方的提示行（speakers 第 9、10 條）。純函式。
public enum NoteRefresh {
    /// 不能按時的原因（同時符合多個取第一個）；可以按回 nil。`busy`＝這份筆記整理中（含重新整理排隊與進行中）或錄音中；
    /// `recordingThis`＝正在錄的就是這份：它的原因是「錄筆記時不能重新整理」，不是「整理中」。
    public static func disabledReason(audioExists: Bool, busy: Bool, anyRecording: Bool, recordingThis: Bool = false) -> String? {
        if !audioExists { return "錄音已刪除" }
        if busy && !recordingThis { return "整理中" }
        if anyRecording || recordingThis { return "錄筆記時不能重新整理" }
        return nil
    }

    public static let confirmText = "會重新整理並分出說話者。你對這份逐字稿做過的說話者修正會清掉；記住的人的聲紋不受影響。"

    public struct Notice: Equatable, Sendable {
        public var text: String
        /// 附「重新整理」連結（錄音還在時）。
        public var refreshLink: Bool
        /// 連結不能按的原因（同「…」選單的 `disabledReason`）：反灰並寫原因；nil＝可以按。
        public var linkDisabledReason: String? = nil
    }

    /// 逐字稿上方最多一行：「重新整理失敗」＞「沒分出說話者」＞舊筆記的提示。
    /// `refreshDisabledReason`：「重新整理逐字稿」現在不能按的原因（`disabledReason`），連結照同一個條件反灰（第 10 條「同第 9 條」）。
    public static func notice(_ note: Note, audioExists: Bool, refreshDisabledReason: String? = nil) -> Notice? {
        guard note.status == .done else { return nil }
        if let e = note.refreshError { return Notice(text: "重新整理失敗：\(e)", refreshLink: false) }
        if let e = note.speakerError {
            return Notice(text: "沒分出說話者：\(e)", refreshLink: audioExists,
                          linkDisabledReason: audioExists ? refreshDisabledReason : nil)
        }
        // 整理失敗的筆記不是舊筆記：不顯示「可以分出說話者」（DECISIONS 40）
        if !note.hasSpeakerTable && audioExists && note.finalizeError == nil {
            return Notice(text: "按『…』→『重新整理逐字稿』可以分出說話者", refreshLink: false)
        }
        return nil
    }
}
