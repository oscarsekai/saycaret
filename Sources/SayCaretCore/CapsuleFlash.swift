import Foundation

/// 膠囊上的一則短訊息（lean-memory 第 16 條）。`isError`＝帶錯誤圖示（選單列圖示同時變錯誤）。
public struct CapsuleFlash: Equatable, Sendable {
    public let text: String
    public let isError: Bool
    /// 「轉錄失敗」是哪一次聽寫；晚到的結果只換掉同一次的失敗提示。
    public let dictationID: String?
    /// 幾秒後自己消失；nil＝留著（錯誤）。
    public var expiresAfter: TimeInterval? { isError ? nil : CapsuleFlashBoard.infoDuration }
    /// 同一句可能接連出現兩次，舊的那則到期時不能收掉新的。
    let serial: Int
}

/// 膠囊短訊息「留不留、什麼時候收、誰取代誰」（lean-memory 第 16 條；app 層沒有測試 target，規則放這裡才測得到）。
/// 純 struct。錯誤：無。副作用：無；到期的計時由呼叫端照 `expiresAfter` 排，到時叫 `expire`。
public struct CapsuleFlashBoard: Equatable, Sendable {
    /// 非錯誤的短訊息約 2 秒消失（照舊）。
    public static let infoDuration: TimeInterval = 2
    /// 聽寫失敗（錯誤，留著；晚到的結果只換掉這一種）。
    public static let transcriptionFailed = "轉錄失敗"
    /// 聽寫的 final 是空字串（第 16 條「轉不出字」）。
    public static let nothingHeard = "沒聽到內容"
    /// 晚到的結果補寫進歷史（第 16 條「晚到的結果」）。
    public static let lateSaved = "已轉出，存在歷史"

    public private(set) var current: CapsuleFlash?
    private var serial = 0

    public init() {}

    /// 錯誤一律顯示、取代任何舊的；非錯誤遇到留著的錯誤就不顯示（錯誤照留）。回傳真的顯示的那則，沒顯示是 nil。
    @discardableResult
    public mutating func show(_ text: String, error: Bool, dictationID: String? = nil) -> CapsuleFlash? {
        if !error, current?.isError == true { return nil }
        return put(text, error: error, dictationID: dictationID)
    }

    /// 非錯誤的那則到期：還是同一則才收（錯誤不會到期）。
    public mutating func expire(_ flash: CapsuleFlash) {
        if current == flash, !flash.isError { current = nil }
    }

    /// 按聽寫快捷鍵開始、點膠囊：收掉留著的錯誤。回傳有沒有收掉。
    @discardableResult
    public mutating func dismissError() -> Bool {
        guard current?.isError == true else { return false }
        current = nil
        return true
    }

    /// 晚到的結果補寫進歷史：膠囊還留著那一次的「轉錄失敗」才換成「已轉出，存在歷史」；
    /// 已經被收掉或被別的訊息取代就不顯示（回 nil）。
    public mutating func lateResult(dictationID: String) -> CapsuleFlash? {
        guard let current, current.isError, current.dictationID == dictationID else { return nil }
        return put(Self.lateSaved, error: false, dictationID: nil)
    }

    private mutating func put(_ text: String, error: Bool, dictationID: String?) -> CapsuleFlash {
        serial += 1
        let f = CapsuleFlash(text: text, isError: error, dictationID: dictationID, serial: serial)
        current = f
        return f
    }
}
