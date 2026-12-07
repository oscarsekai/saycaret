/// 聽寫頁的播放狀態（PRD 聽寫頁 › 播放、T14）：哪一列在播、哪一列「錄音檔讀不到」，以及什麼時候要停。
/// 純邏輯；外殼照回傳的指令開關播放器。錯誤：播放器開檔失敗時外殼送 `.failed`。副作用：無。
public struct PlaybackState: Equatable, Sendable {
    public enum Event: Equatable, Sendable {
        case tapPlay(String)
        /// 按下播放後才發現讀不到。
        case failed(String)
        /// 播完。
        case finished(String)
        /// 搜尋篩選後還看得到的列。
        case visibleRows(Set<String>)
        case pageSwitched, windowClosed, windowMiniaturized, dictationStarted
    }

    public enum Command: Equatable, Sendable {
        /// 停掉目前的播放器，從頭播這一筆。
        case play(String)
        case stop
    }

    public private(set) var playingID: String?
    public private(set) var unreadableID: String?

    public init() {}

    @discardableResult
    public mutating func handle(_ event: Event) -> Command? {
        switch event {
        case .tapPlay(let id):
            if playingID == id { return stop() }
            if unreadableID == id { unreadableID = nil }
            playingID = id
            return .play(id)
        case .failed(let id):
            if playingID == id { playingID = nil }
            unreadableID = id
            return nil
        case .finished(let id):
            if playingID == id { playingID = nil }
            return nil
        case .visibleRows(let ids):
            if let u = unreadableID, !ids.contains(u) { unreadableID = nil }
            if let p = playingID, !ids.contains(p) { return stop() }
            return nil
        case .pageSwitched, .windowClosed:
            unreadableID = nil
            return stop()
        case .windowMiniaturized, .dictationStarted:
            return stop()
        }
    }

    private mutating func stop() -> Command? {
        guard playingID != nil else { return nil }
        playingID = nil
        return .stop
    }
}
