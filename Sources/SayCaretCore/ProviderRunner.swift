import Foundation

/// 設定裡某一家提供者的路徑與模型（空白＝找／用該 CLI 的預設）。
public struct ProviderConfig: Equatable, Sendable {
    public var kind: ProviderKind
    public var path: String?
    public var model: String?
    public init(kind: ProviderKind, path: String? = nil, model: String? = nil) {
        self.kind = kind; self.path = path; self.model = model
    }
}

/// 模型提供者失敗的原因。`reason` 是給使用者看的固定中文（接在「摘要失敗：」「回答失敗：」後面，PRD T35）；
/// `failed` 的內容是 CLI 的 stderr 最後一行（規格明訂的例外，2.7）。
public enum ProviderError: Error, Equatable, Sendable {
    case notFound
    case promptTooLong
    case timeout(minutes: Int)
    case failed(String)
    case empty

    public var reason: String {
        switch self {
        case .notFound: "找不到執行檔"
        case .promptTooLong: "逐字稿太長，請改用其他提供者"
        case .timeout(let m): "超過 \(m) 分鐘沒有回應"
        case .failed(let line): line
        case .empty: "提供者沒有回傳內容"
        }
    }
}

/// 一次提供者呼叫要執行的指令（CONTRACT 3.3 表）。
public struct ProviderCommand: Equatable, Sendable {
    public var arguments: [String]
    /// 從 stdin 給的提示；Antigravity 放在參數裡所以是 nil。
    public var stdin: Data?
    /// 回答從這個檔讀（Codex 的 `-o`）；nil 表示讀 stdout。
    public var outputFile: URL?

    /// Antigravity 的提示上限（參數上限 1MB，超過 900KB 不送）。
    public static let antigravityMaxPromptBytes = 900 * 1024

    /// 組指令。關掉工具和 MCP 的參數見 3.3 表與 DECISIONS-b1（Codex 加了 `--ignore-user-config`）。
    /// 錯誤：Antigravity 提示超過上限丟 `ProviderError.promptTooLong`。
    public static func build(kind: ProviderKind, model: String?, prompt: String, outputFile: URL) throws -> ProviderCommand {
        let model = model?.trimmingCharacters(in: .whitespaces).nilIfEmpty
        switch kind {
        case .codex:
            var a = ["exec", "--ephemeral", "--skip-git-repo-check", "-s", "read-only", "--color", "never",
                     "--ignore-user-config", "-c", "mcp_servers={}"]
            if let model { a += ["-m", model] }
            a += ["-o", outputFile.path, "-"]
            return ProviderCommand(arguments: a, stdin: Data(prompt.utf8), outputFile: outputFile)
        case .claude:
            var a = ["-p", "--tools", "", "--no-session-persistence", "--strict-mcp-config", "--setting-sources", "",
                     "--output-format", "text"]
            if let model { a += ["--model", model] }
            return ProviderCommand(arguments: a, stdin: Data(prompt.utf8), outputFile: nil)
        case .antigravity:
            guard prompt.utf8.count <= antigravityMaxPromptBytes else { throw ProviderError.promptTooLong }
            var a = ["--output-format", "text", "--sandbox", "--mode", "plan"]
            if let model { a += ["--model", model] }
            a += ["-p", prompt]  // `-p` 之後的都會被當成提示，其他參數一定要放前面
            return ProviderCommand(arguments: a, stdin: nil, outputFile: nil)
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// 逾時公式（2.7）：120 秒＋逐字稿每 1 萬字加 120 秒（按比例，進位到整秒）。
public enum ProviderTimeout {
    public static func seconds(transcriptChars: Int) -> Double {
        (120 + 120 * Double(max(0, transcriptChars)) / 10000).rounded(.up)
    }
}

/// 呼叫本機模型提供者 CLI（決策 12、3.3）。
///
/// 每次呼叫：新建空的暫存工作資料夾當 cwd（另有一個資料夾放 stdin／stdout／stderr 檔，不污染 cwd）；
/// 子程序用 `posix_spawn` 加 `POSIX_SPAWN_SETPGROUP` 開在自己的 process group，逾時（`SuspendingClock`）或呼叫被取消時
/// `killpg` 整組；PATH 加上執行檔所在資料夾和固定資料夾（GUI app 不繼承終端機的 PATH）。
/// 同一份筆記（`noteID`）一次只跑一個，後來的排隊；不同筆記可以同時跑。
/// 錯誤怎麼表現：全部回傳 `.failure(ProviderError)`，不丟例外。副作用：建立與刪除暫存資料夾、啟動子程序。
/// 所有方法可以從任何執行緒呼叫。
public final class ProviderRunner: Sendable {
    public static let testPrompt = "只回覆兩個字：好的"

    private let locator: ProviderLocator
    private let timeoutScale: Double
    private let extraEnvironment: [String: String]
    private let tempRoot: URL
    private let gate = SerialGate()

    /// `timeoutScale` 只有測試會改（把逾時公式縮短）；`extraEnvironment` 疊在繼承來的環境變數上（測試給假提供者用）。
    public init(locator: ProviderLocator = ProviderLocator(), timeoutScale: Double = 1,
                extraEnvironment: [String: String] = [:], tempRoot: URL = FileManager.default.temporaryDirectory) {
        self.locator = locator
        self.timeoutScale = timeoutScale
        self.extraEnvironment = extraEnvironment
        self.tempRoot = tempRoot
    }

    /// 設定畫面的「找到執行檔了嗎」。
    public func executable(for config: ProviderConfig) -> URL? { locator.locate(config.kind, configuredPath: config.path) }

    /// 送出提示、等回答。`noteID` 相同的呼叫排隊（摘要、問答共用同一條）；`nil` 不排隊（測試鈕）。
    public func run(_ config: ProviderConfig, prompt: String, transcriptChars: Int, noteID: String?) async
        -> Result<String, ProviderError>
    {
        guard let noteID else { return await execute(config, prompt: prompt, transcriptChars: transcriptChars) }
        return await gate.run(key: noteID) { [self] in
            await execute(config, prompt: prompt, transcriptChars: transcriptChars)
        }
    }

    /// 「測試」鈕：送一句測試提示，有非空的回答就算成功（3.3）。不送任何筆記內容。
    public func test(_ config: ProviderConfig) async -> Result<String, ProviderError> {
        await run(config, prompt: Self.testPrompt, transcriptChars: 0, noteID: nil)
    }

    /// 模型清單（驗收修正 1-A）：Codex 跑 `codex debug models`、Antigravity 跑 `agy models`，Claude Code 用固定別名不跑子程序。
    /// 子程序做法同 `run`（自己的 process group、PATH、空的暫存 cwd），逾時 30 秒（乘 `timeoutScale`）。不送任何筆記內容。
    /// 錯誤：找不到執行檔 `.notFound`；逾時、結束碼非 0（stderr 最後一行）、看不懂格式、清單是空的 → `.failed(原因)`。
    public func listModels(_ config: ProviderConfig) async -> Result<[ProviderModel], ProviderError> {
        guard let arguments = ProviderModelList.arguments(for: config.kind) else { return .success(ProviderModelList.claudeAliases) }
        guard let exe = locator.locate(config.kind, configuredPath: config.path) else { return .failure(.notFound) }
        let timeout = ProviderModelList.timeoutSeconds * timeoutScale
        return await spawnInScratch(exe, timeout: timeout, prepare: { _ in .success((arguments, nil)) }) { outcome, io in
            switch outcome {
            case .timedOut: return .failure(.failed("超過 \(Int(ProviderModelList.timeoutSeconds)) 秒沒有回應"))
            case .exited(0):
                let data = (try? Data(contentsOf: io.stdout)) ?? Data()
                return ProviderModelList.parse(config.kind, stdout: data)
            default: return Self.commonFailure(outcome, io)
            }
        }
    }

    private func execute(_ config: ProviderConfig, prompt: String, transcriptChars: Int) async
        -> Result<String, ProviderError>
    {
        guard let exe = locator.locate(config.kind, configuredPath: config.path) else { return .failure(.notFound) }
        let timeout = ProviderTimeout.seconds(transcriptChars: transcriptChars) * timeoutScale
        var outputFile: URL?
        return await spawnInScratch(exe, timeout: timeout, prepare: { io in
            do {
                let command = try ProviderCommand.build(kind: config.kind, model: config.model, prompt: prompt,
                                                        outputFile: io.dir.appendingPathComponent("answer.txt"))
                outputFile = command.outputFile
                return .success((command.arguments, command.stdin))
            } catch let e as ProviderError {
                return .failure(e)
            } catch {
                return .failure(.failed(error.localizedDescription))
            }
        }) { outcome, io in
            switch outcome {
            case .timedOut: return .failure(.timeout(minutes: max(1, Int((timeout / 60).rounded(.up)))))
            case .exited(0):
                let source = outputFile ?? io.stdout
                let text = ((try? String(contentsOf: source, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? .failure(.empty) : .success(text)
            default: return Self.commonFailure(outcome, io)
            }
        }
    }

    /// 子程序的檔案：stdin、stdout、stderr 放在 `dir`，跟 cwd 分開（不污染 cwd）。
    private struct ScratchIO {
        let dir: URL
        var stdin: URL { dir.appendingPathComponent("stdin.txt") }
        var stdout: URL { dir.appendingPathComponent("stdout.txt") }
        var stderr: URL { dir.appendingPathComponent("stderr.txt") }
    }

    /// 建新的空暫存工作資料夾當 cwd、跑一個子程序、交給 `finish` 讀結果，最後刪掉暫存資料夾。
    /// `prepare` 拿到 io 資料夾，回傳參數與 stdin（nil＝空的）。
    private func spawnInScratch<T>(_ exe: URL, timeout: Double,
                                   prepare: (ScratchIO) -> Result<([String], Data?), ProviderError>,
                                   finish: (SpawnedProcess.Outcome, ScratchIO) -> Result<T, ProviderError>) async
        -> Result<T, ProviderError>
    {
        let fm = FileManager.default
        let base = tempRoot.appendingPathComponent("saycaret-provider-\(UUID().uuidString)", isDirectory: true)
        let work = base.appendingPathComponent("work", isDirectory: true)
        let io = ScratchIO(dir: base.appendingPathComponent("io", isDirectory: true))
        do {
            try fm.createDirectory(at: work, withIntermediateDirectories: true)
            try fm.createDirectory(at: io.dir, withIntermediateDirectories: true)
        } catch {
            return .failure(.failed("無法建立暫存資料夾"))
        }
        defer { try? fm.removeItem(at: base) }

        let arguments: [String], stdin: Data?
        switch prepare(io) {
        case .success(let p): (arguments, stdin) = p
        case .failure(let e): return .failure(e)
        }
        do {
            try (stdin ?? Data()).write(to: io.stdin)
        } catch {
            return .failure(.failed("無法建立暫存檔"))
        }
        let spawned = SpawnedProcess(executable: exe, arguments: arguments, environment: environment(for: exe),
                                     cwd: work, stdin: io.stdin, stdout: io.stdout, stderr: io.stderr)
        let outcome = await spawned.run(timeout: .milliseconds(Int(timeout * 1000)))
        return finish(outcome, io)
    }

    /// 啟動失敗、取消、結束碼非 0 的共同處理（逾時與成功由呼叫端決定）。
    private static func commonFailure<T>(_ outcome: SpawnedProcess.Outcome, _ io: ScratchIO) -> Result<T, ProviderError> {
        switch outcome {
        case .spawnFailed(let msg): return .failure(.failed(msg))
        case .cancelled: return .failure(.failed("已取消"))
        case .timedOut: return .failure(.failed("逾時"))
        case .exited(let code):
            let err = (try? String(contentsOf: io.stderr, encoding: .utf8)) ?? ""
            return .failure(.failed(lastLine(err) ?? "結束碼 \(code)"))
        }
    }

    /// stderr 最後一行，最多 200 字。
    static func lastLine(_ text: String) -> String? {
        guard let line = text.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) })
            .last(where: { !$0.isEmpty }) else { return nil }
        return String(line.prefix(200))
    }

    private func environment(for exe: URL) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let extra = [exe.deletingLastPathComponent().path] + ProviderLocator.defaultSearchDirs.map(\.path)
        let existing = (env["PATH"] ?? "/usr/bin:/bin").split(separator: ":").map(String.init)
        env["PATH"] = (extra + existing.filter { !extra.contains($0) }).joined(separator: ":")
        for (k, v) in extraEnvironment { env[k] = v }
        return env
    }
}

/// 同一個 key 的工作一次跑一個、依序排隊（同一份筆記一次只跑一個提供者子程序，決策 12）。
private actor SerialGate {
    private var tails: [String: Task<Void, Never>] = [:]

    func run<T: Sendable>(key: String, _ operation: @escaping @Sendable () async -> T) async -> T {
        let previous = tails[key]
        let task = Task<T, Never> {
            await previous?.value
            return await operation()
        }
        tails[key] = Task { _ = await task.value }
        // 呼叫端被取消（刪筆記）要傳到真正跑子程序的那個 Task，才會 killpg
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
}

/// 一個子程序：`posix_spawn` 開在自己的 process group，逾時或取消時整組結束。
private final class SpawnedProcess: @unchecked Sendable {
    enum Outcome { case exited(Int32), timedOut, cancelled, spawnFailed(String) }

    private let executable: URL
    private let arguments: [String]
    private let environment: [String: String]
    private let cwd: URL
    private let stdinURL: URL, stdoutURL: URL, stderrURL: URL
    private let lock = NSLock()
    private var pid: pid_t = 0
    private var finished = false
    private var killedBy: Outcome?

    init(executable: URL, arguments: [String], environment: [String: String], cwd: URL, stdin: URL, stdout: URL, stderr: URL) {
        self.executable = executable; self.arguments = arguments; self.environment = environment; self.cwd = cwd
        stdinURL = stdin; stdoutURL = stdout; stderrURL = stderr
    }

    func run(timeout: Duration) async -> Outcome {
        if Task.isCancelled { return .cancelled }
        if let message = spawn() { return .spawnFailed(message) }
        let clock = SuspendingClock()
        let timer = Task { [self] in
            try await clock.sleep(until: clock.now.advanced(by: timeout), tolerance: .milliseconds(10))
            killGroup(reason: .timedOut)
        }
        let code: Int32 = await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                DispatchQueue.global().async { [self] in
                    var status: Int32 = 0
                    while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
                    lock.withLock { finished = true }
                    cont.resume(returning: status)
                }
            }
        } onCancel: {
            killGroup(reason: .cancelled)
        }
        timer.cancel()
        if let k = lock.withLock({ killedBy }) { return k }
        // WIFEXITED / WEXITSTATUS；被訊號結束時回 128＋訊號
        return .exited(code & 0x7f == 0 ? (code >> 8) & 0xff : 128 + (code & 0x7f))
    }

    private func killGroup(reason: Outcome) {
        lock.withLock {
            guard !finished, pid > 0 else { return }
            if killedBy == nil { killedBy = reason }
            killpg(pid, SIGKILL)
        }
    }

    /// 啟動子程序；失敗回傳原因，成功回 nil。
    private func spawn() -> String? {
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attr, 0)  // 0＝新的 process group，group id 等於子程序 pid

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, stdinURL.path, O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, stdoutURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        posix_spawn_file_actions_addopen(&actions, 2, stderrURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        posix_spawn_file_actions_addchdir_np(&actions, cwd.path)

        let argv = ([executable.path] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }

        var child: pid_t = 0
        let rc = lock.withLock { () -> Int32 in
            let rc = posix_spawn(&child, executable.path, &actions, &attr, argv, envp)
            if rc == 0 { pid = child }
            return rc
        }
        return rc == 0 ? nil : "無法啟動：\(String(cString: strerror(rc)))"
    }
}
