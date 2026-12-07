/// SayCaret 現在的狀態：主視窗狀態卡、選單標頭、「關於」用同一句狀態與色點；選單列圖示也從這裡算（PRD 主視窗 › 狀態卡、選單列圖示；T27、T28）。
/// 純 struct。錯誤：無。副作用：無。
public struct AppStatus: Equatable, Sendable {
    public enum Tone: Equatable, Sendable { case ready, loading, error }
    public enum MenuBarIcon: Equatable, Sendable { case idle, recording, error, transcribing, loading }

    public var missingFiles = false
    public var workerState: Transcriber.WorkerState = .loading
    public var needsRelaunch = false
    public var accessibilityMissing = false
    public var inputMonitoringMissing = false
    /// 麥克風被拒；還沒問過不算。
    public var micDenied = false
    public var recording = false
    /// 筆記錄音中：麥克風開著，選單列圖示照聽寫錄音顯示（規格未定，比照「使用者要看得出麥克風開著」）。
    public var noteRecording = false
    public var transcribing = false
    /// 膠囊正在顯示錯誤類的短訊息（沒有麥克風權限、麥克風無法啟動、轉錄失敗、無法重開）。
    public var showingErrorMessage = false

    public init() {}

    /// 狀態句與色點一起決定，改字不會改到顏色。
    private var condition: (line: String, tone: Tone) {
        if missingFiles { return ("缺模型檔", .error) }
        if workerState == .failed { return ("轉錄程序錯誤", .error) }
        if needsRelaunch { return ("請重開 SayCaret", .error) }
        if accessibilityMissing { return ("缺少輔助使用權限", .error) }
        if inputMonitoringMissing { return ("缺少輸入監控權限", .error) }
        if micDenied { return ("缺少麥克風權限", .error) }
        if workerState == .loading { return ("模型載入中", .loading) }
        return ("就緒", .ready)
    }

    public var statusLine: String { condition.line }

    /// 色點：就緒＝綠、模型載入中＝橘、其他＝紅。
    public var tone: Tone { condition.tone }

    private var hasError: Bool { tone == .error }

    /// 錄音優先於錯誤：這包讓缺權限時也能點膠囊錄音，使用者要看得出麥克風開著（PRD 選單列圖示，刻意的改變）。
    public var menuBarIcon: MenuBarIcon {
        if recording || noteRecording { return .recording }
        if hasError || showingErrorMessage { return .error }
        if transcribing { return .transcribing }
        if workerState == .loading { return .loading }
        return .idle
    }

    /// 「缺權限」＝缺輔助使用或輸入監控（決定手動打開時跳權限說明視窗，PRD 主視窗）。
    public var permissionMissing: Bool { accessibilityMissing || inputMonitoringMissing }

    /// 開始錄音前就知道不能錄的原因（按快捷鍵或點膠囊時顯示）。
    /// 缺模型檔、轉錄程序錯誤排在狀態句最前面，所以原因就是狀態句。
    public var blockingReason: String? { missingFiles || workerState == .failed ? statusLine : nil }
}
