import AppKit

if CommandLine.arguments.contains("--simulate") {
    Simulator.run(CommandLine.arguments)  // 命令列模式，沒有選單列和熱鍵，不受單一實例限制（決策 13）
}
if CommandLine.arguments.contains("--simulate-plan") {
    PlanSimulator.run(CommandLine.arguments)  // 計畫式模擬（lean-memory 第 11 條），評估組用
}
if CommandLine.arguments.contains("--simulate-note") {
    NoteSimulator.run(CommandLine.arguments)  // 筆記模擬模式（3.5）
}
if CommandLine.arguments.contains("--recover-notes") {
    NoteSimulator.recover(CommandLine.arguments)  // 跑一次啟動接手流程（3.5）
}
MainActor.assumeIsolated { Fonts.register() }  // 畫面（含截圖模式）用的 Roboto
if CommandLine.arguments.contains("--snapshot") {
    MainActor.assumeIsolated { ScreenshotRenderer.run(CommandLine.arguments) }  // 截圖比對頁用（ui-design T46）
}

// 一般模式只允許一個實例；萬一系統又啟動了第二個，通知第一個「被手動打開了一次」後結束（ui-design PRD 再打開 SayCaret）
let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
    .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
if !others.isEmpty {
    DistributedNotificationCenter.default().postNotificationName(
        .sayCaretManualOpen, object: nil, userInfo: nil, deliverImmediately: true)
    exit(0)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let controller = AppController()
    app.delegate = controller
    app.setActivationPolicy(.accessory)
    app.run()
}
