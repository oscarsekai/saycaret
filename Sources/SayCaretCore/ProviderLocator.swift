import Foundation

/// 找模型提供者的執行檔（CONTRACT 3.3）。順序：設定裡填的路徑 → 固定資料夾 → `zsh -lc 'command -v <名稱>'`（5 秒逾時）。
/// 填的路徑不存在時照順序往下找，不擋住後面（規格未定，見 DECISIONS-b1）。
/// 錯誤：都找不到回 nil（那一家顯示「找不到執行檔」）。副作用：只有最後一步會跑 zsh。
public struct ProviderLocator: Sendable {
    public var searchDirs: [URL]
    public var shellQuery: @Sendable (String) -> URL?

    public static var defaultSearchDirs: [URL] {
        [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin"),
         URL(fileURLWithPath: "/opt/homebrew/bin"), URL(fileURLWithPath: "/usr/local/bin")]
    }

    public init(searchDirs: [URL] = ProviderLocator.defaultSearchDirs,
                shellQuery: @escaping @Sendable (String) -> URL? = ProviderLocator.zshCommandV) {
        self.searchDirs = searchDirs
        self.shellQuery = shellQuery
    }

    public func locate(_ kind: ProviderKind, configuredPath: String?) -> URL? {
        if let p = configuredPath?.trimmingCharacters(in: .whitespaces), !p.isEmpty, Self.isExecutable(p) {
            return URL(fileURLWithPath: p)
        }
        for dir in searchDirs {
            let url = dir.appendingPathComponent(kind.executableName)
            if Self.isExecutable(url.path) { return url }
        }
        return shellQuery(kind.executableName)
    }

    static func isExecutable(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && !isDir.boolValue
            && FileManager.default.isExecutableFile(atPath: path)
    }

    /// `/bin/zsh -lc 'command -v <name>'`，5 秒逾時（`DispatchTime` 不含睡眠時間）。GUI app 不繼承終端機的 PATH，
    /// 用登入 shell 才找得到 nvm、asdf 裝的 CLI。
    @Sendable public static func zshCommandV(_ name: String) -> URL? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = ["-lc", "command -v \(name)"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        proc.standardInput = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in done.signal() }
        guard (try? proc.run()) != nil else { return nil }
        guard done.wait(timeout: .now() + 5) == .success else {
            proc.terminate()
            return nil
        }
        let text = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        guard let line = text.split(separator: "\n").last.map(String.init), line.hasPrefix("/"),
              isExecutable(line) else { return nil }
        return URL(fileURLWithPath: line)
    }
}
