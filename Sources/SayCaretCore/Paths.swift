import Foundation

/// 檔案位置（CONTRACT 決策 3、4，2.6、2.7，3.2）。
public enum Paths {
    public static var support: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SayCaret", isDirectory: true)
    }
    public static var venvPython: URL { support.appendingPathComponent("venv/bin/python") }
    public static var vocab: URL { support.appendingPathComponent("vocab.txt") }
    public static var history: URL { support.appendingPathComponent("history", isDirectory: true) }
    public static var workerLog: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/SayCaret/worker.log")
    }

    /// app 內附的轉錄程序腳本；開發時可用環境變數 `SAYCARET_WORKER_SCRIPT` 指到 repo 裡的版本。
    public static var workerScript: URL {
        if let override = ProcessInfo.processInfo.environment["SAYCARET_WORKER_SCRIPT"] {
            return URL(fileURLWithPath: override)
        }
        return Bundle.main.resourceURL!.appendingPathComponent("worker/saycaret_worker.py")
    }

    /// 用哪個語音模型只寫在轉錄程序腳本旁的 `asr_model.txt`（lean-memory 第 7 條）：讀「這次要啟動的腳本」旁那份，
    /// app 與轉錄程序讀的是同一份。
    public static var asrModelFile: URL { workerScript.deletingLastPathComponent().appendingPathComponent("asr_model.txt") }

    /// `~/.cache/<asr_model.txt 的內容>`；檔案讀不到是 nil（`missingFiles` 會列出 `asr_model.txt`）。
    public static var asrModelDir: URL? {
        guard let name = try? String(contentsOf: asrModelFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/\(name)", isDirectory: true)
    }

    /// 轉錄程序要的模型檔（決策 4）。
    public static var modelFiles: [URL] {
        let cache = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache")
        let asr = asrModelDir.map { [$0.appendingPathComponent("config.json"), $0.appendingPathComponent("weights.safetensors")] }
            ?? [asrModelFile]
        return asr + [
            cache.appendingPathComponent(
                "punct/sherpa-onnx-punct-ct-transformer-zh-en-vocab272727-2024-04-12-int8/model.int8.onnx"),
        ]
    }

    /// 缺的檔案路徑（模型、venv、轉錄程序腳本）；空陣列表示都在。
    public static func missingFiles() -> [String] {
        (modelFiles + [venvPython, workerScript]).map(\.path).filter { !FileManager.default.fileExists(atPath: $0) }
    }
}
