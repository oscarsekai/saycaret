import Foundation

/// 邊錄邊寫的 WAV 檔：16kHz 單聲道 16-bit（CONTRACT 決策 9、17）。
///
/// 長度欄位在 `append` 累積滿 `headerIntervalBytes`（預設 10 秒）時更新一次，`close()` 再更新一次；
/// 當掉時檔頭的長度最多少 10 秒，由 `repairHeader` 依實際檔案大小修好（T26）。
/// 錯誤：建檔、寫入失敗丟出，呼叫端要把它變成看得到的狀態（寫檔失敗不影響另一軌）。
/// 副作用：建立並持續寫入 `url`。不是執行緒安全，由呼叫端排隊。
public final class WAVWriter {
    public static let headerSize = 44
    public static let defaultHeaderInterval = WAV.sampleRate * 2 * 10

    public let url: URL
    public private(set) var dataBytes = 0
    private let handle: FileHandle
    private let headerIntervalBytes: Int
    private var bytesAtLastHeader = 0
    private var closed = false

    public init(url: URL, headerIntervalBytes: Int = WAVWriter.defaultHeaderInterval) throws {
        self.url = url
        self.headerIntervalBytes = headerIntervalBytes
        try WAV.encode(pcm16: Data()).write(to: url)
        handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
    }

    deinit { try? handle.close() }

    public func append(_ pcm16: Data) throws {
        guard !closed, !pcm16.isEmpty else { return }
        // 奇數位元組會讓後面的樣本錯位；呼叫端給的是整數個樣本，多出來的最後一個位元組丟掉
        let even = pcm16.count & ~1
        try handle.write(contentsOf: pcm16.prefix(even))
        dataBytes += even
        if dataBytes - bytesAtLastHeader >= headerIntervalBytes { try updateHeader() }
    }

    /// 把目前長度寫進檔頭。
    public func updateHeader() throws {
        guard !closed else { return }
        try Self.writeLengths(handle, dataBytes: dataBytes)
        bytesAtLastHeader = dataBytes
    }

    /// 寫完檔頭並關檔。
    public func close() throws {
        guard !closed else { return }
        try updateHeader()
        closed = true
        try handle.close()
    }

    private static func writeLengths(_ h: FileHandle, dataBytes: Int) throws {
        let end = try h.offset()
        defer { try? h.seek(toOffset: end) }
        var riff = Data(), data = Data()
        withUnsafeBytes(of: UInt32(36 + dataBytes).littleEndian) { riff.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(dataBytes).littleEndian) { data.append(contentsOf: $0) }
        try h.seek(toOffset: 4)
        try h.write(contentsOf: riff)
        try h.seek(toOffset: 40)
        try h.write(contentsOf: data)
    }

    /// 當掉後修檔頭：長度欄位照實際檔案大小改寫；檔頭本身被截斷（不足 44 位元組）就重寫一個空的檔頭。
    /// 回傳修好後的樣本數。錯誤：檔案不存在或不能寫時丟出。副作用：改寫該檔。
    @discardableResult
    public static func repairHeader(at url: URL) throws -> Int {
        let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int ?? 0
        if size < headerSize {
            try WAV.encode(pcm16: Data()).write(to: url)
            return 0
        }
        let h = try FileHandle(forUpdating: url)
        defer { try? h.close() }
        let dataBytes = (size - headerSize) & ~1
        if dataBytes != size - headerSize { try h.truncate(atOffset: UInt64(headerSize + dataBytes)) }
        try writeLengths(h, dataBytes: dataBytes)
        return dataBytes / 2
    }

    /// 讀檔頭宣告的資料長度（位元組）；檔頭讀不了回 nil。測試與接手判斷用。
    public static func declaredDataBytes(at url: URL) -> Int? {
        guard let h = try? FileHandle(forReadingFrom: url), let head = try? h.read(upToCount: headerSize),
              head.count == headerSize else { return nil }
        try? h.close()
        return head.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 40, as: UInt32.self))) }
    }
}
