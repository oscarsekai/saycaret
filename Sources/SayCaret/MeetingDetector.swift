import AppKit
import CoreAudio
import Foundation
import SayCaretCore

/// 開會偵測的輪詢（決策 11）：每 2 秒讀一次 process 清單，找出正在用麥克風的 app，餵給 `MeetingReminder`。
/// 不用屬性 listener（`IsRunningInput` 的 listener 在某些版本不會觸發）。
///
/// app 的辨識：Core Audio 回報的是「process」，Chrome、Teams 的聲音是 helper process 在用。
/// 解析順序（決策 11）：這個 PID 本身是一般 app（`NSRunningApplication`，`.regular`）→ 往上找父 PID 的一般 app →
/// 都不行就用 process 自己的 bundle id（已知對照表有名稱，例如 `com.apple.WebKit.GPU`、`com.apple.avconferenced`；
/// 其他的沒有名稱，泡泡寫「有 app 正在用麥克風」，PRD T7）→ 連 bundle id 都沒有就用 `process:<執行檔名>`。
/// 解析不到的也照樣提醒（spec review #6，取代 DECISIONS-c1 #3 的「略過」）；「不再提醒」用這個 id 當 key。
/// SayCaret 自己與 Wispr Flow 由 `MeetingReminder.alwaysExcluded` 排除。
///
/// 錯誤：讀不到 process 清單 → 這一輪不呼叫 `onPoll`，log 一行（CONTRACT 3 表）。副作用：每 2 秒讀 Core Audio 屬性。
@MainActor
final class MeetingDetector {
    static let interval: TimeInterval = 2

    /// 每輪的結果：正在用麥克風的 app（已解析的 bundle id，不含 SayCaret 自己的 PID）。
    var onPoll: ((Set<String>) -> Void)?

    private var timer: Timer?
    private var loggedFailure = false

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        poll()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func poll() {
        guard let list = AudioProcesses.list() else {
            if !loggedFailure { AppLog.write("開會偵測：讀不到 process 清單，這一輪不提醒") }
            loggedFailure = true
            return
        }
        loggedFailure = false
        let me = ProcessInfo.processInfo.processIdentifier
        let users = list.filter { $0.isRunningInput && $0.pid != me }.compactMap { Self.appID(pid: $0.pid, bundleID: $0.bundleID) }
        onPoll?(Set(users))
    }

    /// 這個 process 屬於哪個 app（bundle id）；找不到一般 app 時是 process 自己的 bundle id 或 `process:<執行檔名>`。
    /// 連執行檔名都讀不到（process 已經結束）回傳 nil。
    static func appID(pid: pid_t, bundleID: String?) -> String? {
        var current = pid
        for _ in 0..<6 {
            if let app = NSRunningApplication(processIdentifier: current), app.activationPolicy == .regular,
               let id = app.bundleIdentifier { return id }
            guard let parent = parentPID(of: current), parent > 1 else { break }
            current = parent
        }
        if let bundleID, !bundleID.isEmpty { return bundleID }
        return processName(pid).map { "process:\($0)" }
    }

    static func processName(_ pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: Int(MAXCOMLEN) * 2 + 1)
        guard proc_name(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        let name = String(cString: buf)
        return name.isEmpty ? nil : name
    }

    static func parentPID(of pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }
}

/// bundle id → 顯示名稱與圖示（決策 11 的解析順序最後兩步）。
enum MeetingAppResolver {
    /// 已知對照表：沒有一般 app 可以代表的 process。
    static let knownNames: [String: String] = [
        "com.apple.WebKit.GPU": "Safari 或網頁",
        "com.apple.avconferenced": "FaceTime",  // FaceTime 的收音在這個系統服務（spec review #6）
    ]
    private static let knownIconApp: [String: String] = [
        "com.apple.WebKit.GPU": "com.apple.Safari",
        "com.apple.avconferenced": "com.apple.FaceTime",
    ]

    /// 顯示名稱：app 的名稱 → 對照表；都沒有是 nil，泡泡寫「有 app 正在用麥克風」（PRD T7；PRD 是正本，
    /// 蓋過 CONTRACT 決策 11「顯示 bundle id」，見 DECISIONS 主控第 5 條）。
    static func displayName(bundleID: String) -> String? {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let bundle = Bundle(url: url)
            let name = bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                ?? bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String
                ?? FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
            if !name.isEmpty { return name }
        }
        return knownNames[bundleID]
    }

    /// 泡泡左邊的圖示；找不到 app 回傳 nil（C2 畫預設圖示）。
    static func icon(bundleID: String) -> NSImage? {
        let id = knownIconApp[bundleID] ?? bundleID
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return nil }
        return NSWorkspace.shared.icon(forFile: url.path)
    }
}
