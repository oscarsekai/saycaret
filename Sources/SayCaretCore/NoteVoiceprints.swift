import Foundation

/// 每份筆記的聲紋檔 `notes/<id>/voiceprints.json`（speakers 第 7 條）：整理逐字稿時算出的每段聲紋，
/// 跟 `note.json` 的段同順序。只用在這份筆記（改名、合併、改段時移動樣本），刪筆記時跟著資料夾一起刪。
public struct NoteVoiceprints: Codable, Equatable, Sendable {
    public static let fileName = "voiceprints.json"

    public struct Entry: Codable, Equatable, Sendable {
        public var track: Note.Track
        public var startSec: Double
        public var endSec: Double
        /// nil＝這段沒有算出聲紋。
        public var voiceprint: [Float]?
        public var voicedSec: Double

        public init(track: Note.Track, startSec: Double, endSec: Double, voiceprint: [Float]?, voicedSec: Double) {
            self.track = track; self.startSec = startSec; self.endSec = endSec; self.voiceprint = voiceprint
            self.voicedSec = voicedSec
        }

        enum CodingKeys: String, CodingKey {
            case track, startSec = "start_sec", endSec = "end_sec", voiceprint, voicedSec = "voiced_sec"
        }
    }

    /// 寫出這份時筆記的整理次數；跟 `note.json` 對不上的當成讀不到。
    public var finalizeCount: Int
    public var segments: [Entry]

    public init(finalizeCount: Int, segments: [Entry]) { self.finalizeCount = finalizeCount; self.segments = segments }

    enum CodingKeys: String, CodingKey { case finalizeCount = "finalize_count", segments }

    /// 讀這份筆記的聲紋檔；不在、壞掉、跟筆記對不上（段數、時間、整理次數）都回 nil，呼叫端照第 7 條只改顯示。
    public static func load(folder: URL, for note: Note) -> NoteVoiceprints? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(fileName)),
              let v = try? JSONDecoder().decode(NoteVoiceprints.self, from: data),
              v.finalizeCount == note.finalizeCount, v.segments.count == note.segments.count,
              zip(v.segments, note.segments).allSatisfy({ $0.startSec == $1.startSec && $0.endSec == $1.endSec })
        else { return nil }
        return v
    }

    /// 原子寫入（暫存檔再改名）。錯誤：寫檔失敗時丟出。
    public func write(folder: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        try enc.encode(self).write(to: folder.appendingPathComponent(Self.fileName), options: .atomic)
    }

    /// 換掉這份筆記原本的聲紋檔前留的備份（第 9 條「失敗時兩個檔都保持原本的」）：聲紋檔先寫、`note.json` 後寫，
    /// `note.json` 沒換成功就 `restore()` 放回原本的（原本沒有就刪掉新寫的）。
    public struct Backup: Sendable {
        let url: URL
        let original: Data?

        /// 錯誤：寫回或刪除失敗時丟出。
        public func restore() throws {
            if let original {
                try original.write(to: url, options: .atomic)
            } else if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
    }

    /// 寫出新的聲紋檔，回傳原本那份的備份。錯誤：寫檔失敗時丟出（原本的不動）。
    public func replace(folder: URL) throws -> Backup {
        let url = folder.appendingPathComponent(Self.fileName)
        let backup = Backup(url: url, original: try? Data(contentsOf: url))
        try write(folder: folder)
        return backup
    }

    /// 第 i 段當聲紋樣本：短於 1 秒、沒有聲紋的回 nil（第 4、6 條）。
    public func sample(_ i: Int, of note: Note) -> VoiceSample? {
        guard segments.indices.contains(i), let vp = segments[i].voiceprint else { return nil }
        let e = segments[i]
        guard e.endSec - e.startSec >= 1.0 else { return nil }
        return VoiceSample(voiceprint: vp, voicedSec: e.voicedSec,
                           recordedAt: note.createdAt.addingTimeInterval(e.startSec),
                           source: .note(noteID: note.id, finalizeCount: finalizeCount, startSec: e.startSec,
                                         endSec: e.endSec))
    }
}
