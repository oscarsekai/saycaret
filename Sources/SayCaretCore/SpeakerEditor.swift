import Foundation

/// 改名、合併到、這一段改成（speakers 第 6 條）時一起變動的東西：這份筆記、記住的人、「我」的樣本集。
public struct SpeakerWorld: Equatable, Sendable {
    public var note: Note
    public var people: [KnownPerson]
    public var meSamples: [VoiceSample]

    public init(note: Note, people: [KnownPerson], meSamples: [VoiceSample]) {
        self.note = note; self.people = people; self.meSamples = meSamples
    }
}

/// 一段可以改成誰（「這一段改成 ▸」「合併到 ▸」的選項）。
public enum SpeakerTarget: Equatable, Sendable, Hashable {
    case me
    case speaker(String)
    /// 新的說話者（只有「這一段改成」有）。
    case new
}

public enum SpeakerEditResult: Equatable, Sendable {
    case applied(SpeakerWorld)
    /// 改名的名字跟這份筆記裡另一位一樣：先問「合併到 {name}？」，確認後呼叫 `merge`。
    case confirmMerge(into: SpeakerTarget, name: String)
    /// 擋下，`reason` 是固定中文（「名字不能是空的」「這是保留的名字」）。
    case rejected(String)
}

/// 選單（第 6 條、T13）：這份筆記在錄音中、整理中（含重新整理）或只標「我／對方」不開選單。
public struct SpeakerMenu: Equatable, Sendable {
    /// 「改名…」「合併到 ▸」只有「我」以外的說話者有。
    public var canRename: Bool
    public var mergeTargets: [SpeakerTarget]
    public var reassignTargets: [SpeakerTarget]

    /// 點第 `segment` 段開頭的名字時的選單；不能開回 nil。
    public static func make(note: Note, segment: Int, busy: Bool) -> SpeakerMenu? {
        guard !busy, note.status == .done, let table = note.speakers, note.segments.indices.contains(segment),
              let code = note.segments[segment].speaker else { return nil }
        let others = table.filter { $0.id != code }.map { SpeakerTarget.speaker($0.id) }
        if code == meSpeakerID {
            return SpeakerMenu(canRename: false, mergeTargets: [], reassignTargets: others + [.new])
        }
        return SpeakerMenu(canRename: true, mergeTargets: others + [.me], reassignTargets: others + [.me, .new])
    }
}

/// 改說話者的純邏輯（第 6 條）。`prints` 是這份筆記的每段聲紋（`NoteVoiceprints.load`）；nil＝讀不到，
/// 這時只改顯示名字與段的歸屬：不新建、不對應記住的人、不移動任何樣本（第 7 條）。
/// 錯誤怎麼表現：擋下回 `.rejected`；說話者或段不存在回原樣的 `.applied`。副作用：無。
public enum SpeakerEditor {
    /// 「改名…」。`newPersonID` 給新建的記住的人 id。
    public static func rename(_ w: SpeakerWorld, speaker id: String, to typed: String, prints: NoteVoiceprints?,
                              newPersonID: () -> String) -> SpeakerEditResult {
        if let problem = SpeakerName.problem(typed) { return .rejected(problem) }
        guard let current = w.note.speaker(id) else { return .applied(w) }
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        let table = w.note.speakers ?? []
        // 2. 跟這份筆記裡另一位顯示的名字相同 → 問要不要合併
        if let other = table.first(where: { $0.id != id && SpeakerName.same($0.displayName, name) }) {
            return .confirmMerge(into: .speaker(other.id), name: other.displayName)
        }
        var w = w
        let person = w.people.first { SpeakerName.same($0.name, name) }
        // 3. 跟某位記住的人目前的名字相同
        if let person, let other = table.first(where: { $0.id != id && $0.personID == person.id }) {
            return .confirmMerge(into: .speaker(other.id), name: other.displayName)
        }
        guard prints != nil else {
            update(&w.note, id) { $0.name = name; $0.personID = nil }
            return .applied(touch(w))
        }
        let oldOwner = owner(of: current, in: w.people)
        if let person {
            if oldOwner == person.id {
                update(&w.note, id) { $0.name = person.name }
                return .applied(touch(w))
            }
            update(&w.note, id) { $0.name = person.name; $0.personID = person.id }
        } else {
            // 4. 新建一位記住的人
            let pid = newPersonID()
            w.people.append(KnownPerson(id: pid, name: name, samples: [], lastSeen: w.note.createdAt))
            update(&w.note, id) { $0.name = name; $0.personID = pid }
        }
        let target = w.note.speaker(id)!.personID!
        if let i = w.people.firstIndex(where: { $0.id == target }) { w.people[i].seen(at: w.note.createdAt) }
        for seg in w.note.segments.indices where w.note.segments[seg].speaker == id {
            moveSample(&w, segment: seg, from: oldOwner.map(Owner.person), to: .person(target), prints: prints)
        }
        return .applied(touch(w))
    }

    /// 「合併到 ▸」：來源的每一段都改成目標，來源從這份筆記消失。
    public static func merge(_ w: SpeakerWorld, from id: String, into target: SpeakerTarget,
                             prints: NoteVoiceprints?) -> SpeakerEditResult {
        guard w.note.speaker(id) != nil, target != .speaker(id), target != .new else { return .applied(w) }
        var w = w
        for seg in w.note.segments.indices where w.note.segments[seg].speaker == id {
            assign(&w, segment: seg, to: target, prints: prints)
        }
        dropEmpty(&w.note)
        return .applied(touch(w))
    }

    /// 「這一段改成 ▸」：只改這一段；說話者的段全部被改走後從這份筆記消失。
    public static func reassign(_ w: SpeakerWorld, segment: Int, to target: SpeakerTarget,
                                prints: NoteVoiceprints?) -> SpeakerEditResult {
        guard w.note.segments.indices.contains(segment), w.note.hasSpeakerTable else { return .applied(w) }
        var w = w
        var dest = target
        if target == .new {
            let code = freshCode(w.note)
            w.note.speakers!.append(NoteSpeaker(id: code, name: nil, number: w.note.nextSpeakerNumber, personID: nil,
                                                colorIndex: w.note.nextColorIndex))
            w.note.nextSpeakerNumber += 1
            w.note.nextColorIndex += 1
            dest = .speaker(code)
        }
        assign(&w, segment: segment, to: dest, prints: prints)
        dropEmpty(&w.note)
        return .applied(touch(w))
    }

    // MARK: - 內部

    private enum Owner: Equatable { case me, person(String) }

    /// 對應的記住的人還在清單上才算（已刪除的人當成沒對應，第 6 條）。
    private static func owner(of speaker: NoteSpeaker, in people: [KnownPerson]) -> String? {
        guard let pid = speaker.personID, people.contains(where: { $0.id == pid }) else { return nil }
        return pid
    }

    private static func ownerOf(code: String?, _ w: SpeakerWorld) -> Owner? {
        guard let code else { return nil }
        if code == meSpeakerID { return .me }
        return w.note.speaker(code).flatMap { owner(of: $0, in: w.people) }.map(Owner.person)
    }

    private static func assign(_ w: inout SpeakerWorld, segment: Int, to target: SpeakerTarget,
                               prints: NoteVoiceprints?) {
        let from = ownerOf(code: w.note.segments[segment].speaker, w)
        let code: String
        switch target {
        case .me: code = meSpeakerID
        case .speaker(let id): code = id
        case .new: return
        }
        w.note.segments[segment].speaker = code
        moveSample(&w, segment: segment, from: from, to: ownerOf(code: code, w), prints: prints)
    }

    /// 那段的樣本（第 6 條）：從原本的人（含「我」）移除、加進新的人；聲紋讀不到不動；沒名字的說話者不收樣本。
    private static func moveSample(_ w: inout SpeakerWorld, segment: Int, from: Owner?, to: Owner?,
                                   prints: NoteVoiceprints?) {
        guard let prints, from != to else { return }
        let seg = w.note.segments[segment]
        let source = VoiceSample.Source.note(noteID: w.note.id, finalizeCount: w.note.finalizeCount,
                                             startSec: seg.startSec, endSec: seg.endSec)
        switch from {
        case .me: w.meSamples.removeAll { $0.source == source }
        case .person(let pid):
            if let i = w.people.firstIndex(where: { $0.id == pid }) { w.people[i].samples.removeAll { $0.source == source } }
        case nil: break
        }
        guard let sample = prints.sample(segment, of: w.note) else { return }
        switch to {
        case .me: w.meSamples = VoiceSample.adding(sample, to: w.meSamples, limit: MeVoice.sampleLimit)
        case .person(let pid):
            if let i = w.people.firstIndex(where: { $0.id == pid }) {
                w.people[i].samples = VoiceSample.adding(sample, to: w.people[i].samples, limit: KnownPerson.sampleLimit)
            }
        case nil: break
        }
    }

    private static func update(_ note: inout Note, _ id: String, _ f: (inout NoteSpeaker) -> Void) {
        guard let i = note.speakers?.firstIndex(where: { $0.id == id }) else { return }
        f(&note.speakers![i])
    }

    private static func dropEmpty(_ note: inout Note) {
        let used = Set(note.segments.compactMap(\.speaker))
        note.speakers?.removeAll { !used.contains($0.id) }
    }

    private static func freshCode(_ note: Note) -> String {
        let taken = Set((note.speakers ?? []).map(\.id))
        var k = (note.speakers?.count ?? 0) + 1
        while taken.contains("s\(k)") { k += 1 }
        return "s\(k)"
    }

    /// 改名、合併、改段都讓已產生的摘要標成「逐字稿已更新」（第 6 條最後一點）。
    private static func touch(_ w: SpeakerWorld) -> SpeakerWorld {
        var w = w
        if w.note.summary != nil { w.note.summary?.stale = true }
        return w
    }
}
