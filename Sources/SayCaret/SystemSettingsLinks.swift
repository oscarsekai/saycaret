import Foundation

/// 系統設定的深層連結；提示卡按鈕與筆記視窗共用同一份。
enum SystemSettingsLinks {
    /// 隱私權與安全性 →「錄製系統音訊」（筆記錄不到對方的聲音時）。
    static let audioCapture = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!
    /// 聲音 → 輸入。
    static let soundInput = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension?input")!
}
