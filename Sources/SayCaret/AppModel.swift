import Foundation
import SayCaretCore

/// 畫面看得到的全部狀態（主執行緒）。狀態句、色點、選單列圖示、膠囊都從這裡算（規則在 Core 的 `AppStatus`、`CapsuleState`）。
@MainActor
final class AppModel: ObservableObject {
    @Published var workerState: Transcriber.WorkerState = .loading
    @Published var missingFiles: [String] = []
    @Published var accessibilityMissing = false
    @Published var inputMonitoringMissing = false
    @Published var needsRelaunch = false
    @Published var micAuthorization: PermissionSheet.Mic = .notDetermined
    /// 輸入監控：快捷鍵監聽已在跑，或系統回報已允許（權限說明視窗那一列用）。
    @Published var inputMonitoringGranted = false
    @Published var recording: CapsuleState.Recording?
    /// 目前在錄的筆記（膠囊紅點計時、選單「結束筆記」、側欄紅點、選單列圖示、Dock 用）。
    @Published var noteRecording: NoteRecordingInfo?
    /// 筆記錄音的時間軸秒數（膠囊計時，T50）。故意不 `@Published`：每 0.5 秒變一次，發布的話整個 app 的畫面跟著重畫；
    /// 膠囊自己每 0.25 秒重讀。
    var noteTimelineSec: Double = 0
    /// 這次錄音最初按下的時間（systemUptime），跟熱鍵狀態機的 1200 秒上限同一個起點。
    var recordingSince: TimeInterval = 0
    /// 麥克風選單：目前的輸入裝置與選擇（dictation-polish 決策 12）。
    @Published var inputDevices: [AudioInputDevice] = []
    @Published var micSelection: MicSelection?
    /// 系統預設的輸入裝置名稱（設定 › 麥克風「系統預設」那列的副標）。
    @Published var defaultInputName: String?
    /// 已結束錄音、還沒貼上或失敗的次數。
    @Published var pending = 0
    /// 膠囊短訊息（留不留、誰取代誰的規則在 Core 的 `CapsuleFlashBoard`，lean-memory 第 16 條）。
    @Published var flashBoard = CapsuleFlashBoard()
    @Published var historyError: HistoryProblem?
    /// 「打開記錄檔資料夾」失敗（設定 › 關於，按鈕下面顯示）。
    @Published var logsError: String?
    @Published var loginItemError: String?
    /// 「開機時自動啟動」的系統實際狀態（選單勾選與設定開關同步）。
    @Published var loginItemEnabled = false
    @Published var vocabTruncated = false
    @Published var settings: ShortcutSettings
    @Published var capturing: ShortcutRole?
    @Published var captureError: (role: ShortcutRole, message: String)?
    @Published var appearance: AppearanceSetting = .system
    /// 歷史（由新到舊）：主視窗聽寫頁與選單「最近一次」共用。
    @Published var history: [HistoryEntry] = []

    init(settings: ShortcutSettings) { self.settings = settings }

    var micDenied: Bool { micAuthorization == .denied }

    var flash: CapsuleFlash? { flashBoard.current }

    var status: AppStatus {
        var s = AppStatus()
        s.missingFiles = !missingFiles.isEmpty
        s.workerState = workerState
        s.needsRelaunch = needsRelaunch
        s.accessibilityMissing = accessibilityMissing
        s.inputMonitoringMissing = inputMonitoringMissing
        s.micDenied = micDenied
        s.recording = recording != nil
        s.noteRecording = noteRecording != nil
        s.transcribing = pending > 0
        s.showingErrorMessage = flash?.isError == true
        return s
    }

    var capsuleState: CapsuleState {
        CapsuleState.from(recording: recording, loading: workerState.capsuleLoading, recordingSince: recordingSince,
                          flash: flash?.text, flashIsError: flash?.isError == true, pending: pending,
                          noteRecording: noteRecording != nil)
    }

    var holdKeyName: String { settings.hold.displayName }

    var micDevices: [MicDevice] { inputDevices.map { MicDevice(uid: $0.uid, name: $0.name, isBluetooth: $0.isBluetooth) } }

    var permissionSheet: PermissionSheet {
        PermissionSheet(mic: micAuthorization, accessibility: !accessibilityMissing, inputMonitoring: inputMonitoringGranted,
                        needsRelaunch: needsRelaunch, holdKey: holdKeyName)
    }

    var extraErrors: [String] {
        [historyError?.message, loginItemError, vocabTruncated ? "詞庫太長，部分詞沒用到" : nil].compactMap { $0 }
    }
}

/// 歷史出的問題（聽寫頁紅色提示條、選單 ⚠︎）。每個來源成功時只清掉自己那種，不會蓋掉別的。
enum HistoryProblem: Equatable {
    case writeFailed, purgeFailed

    var message: String {
        switch self {
        case .writeFailed: "歷史寫入失敗"
        case .purgeFailed: "歷史整理失敗"
        }
    }
}
