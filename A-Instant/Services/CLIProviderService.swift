import Foundation
import Combine

/// Runs prompts through locally installed, already-authenticated agent CLIs
/// (Codex CLI and Claude Code), so the user's existing subscription login is
/// reused without A-Instant ever handling credentials.
final class CLIProviderService {
    static let shared = CLIProviderService()

    enum Tool: String {
        case codex
        case claude

        var displayName: String {
            switch self {
            case .codex: return "Codex CLI"
            case .claude: return "Claude Code"
            }
        }

        var installHint: String {
            switch self {
            case .codex: return "Install it with `npm i -g @openai/codex` (or `brew install codex`) and run `codex login`."
            case .claude: return "Install Claude Code from https://claude.com/claude-code and run `claude` once to sign in."
            }
        }
    }

    // Serial so the lazily resolved environment is only ever built on one thread.
    private let queue = DispatchQueue(label: "com.a-instant.cli-provider", qos: .userInitiated)
    private let promptTimeout: TimeInterval = 120
    private let listTimeout: TimeInterval = 30

    // MARK: - Environment discovery

    /// GUI apps launched from Finder don't inherit the user's shell PATH, and
    /// npm-installed CLIs need `node` on PATH, so resolve the login-shell PATH once.
    private lazy var environment: [String: String] = {
        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var paths: [String] = []

        let shell = env["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        if let result = try? runSync(executable: shell, arguments: ["-lc", "printf %s \"$PATH\""], environment: env, timeout: 5),
           result.status == 0 {
            paths += result.stdout.split(separator: ":").map(String.init)
        }

        paths += [
            "\(home)/.local/bin",
            "\(home)/.claude/local",
            "\(home)/.npm-global/bin",
            "\(home)/.bun/bin",
            "\(home)/.volta/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
        ]
        paths += (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)

        var seen = Set<String>()
        env["PATH"] = paths.filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ":")
        // Never let a stray API key in the environment override the subscription login.
        env.removeValue(forKey: "ANTHROPIC_API_KEY")
        env.removeValue(forKey: "OPENAI_API_KEY")
        env.removeValue(forKey: "CLAUDECODE")
        return env
    }()

    func executablePath(for tool: Tool) -> String? {
        let fm = FileManager.default
        for dir in (environment["PATH"] ?? "").split(separator: ":") {
            let candidate = "\(dir)/\(tool.rawValue)"
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    // MARK: - Public API

    func fetchModels(tool: Tool) -> AnyPublisher<[String], AIServiceError> {
        run { [self] in
            let executable = try requireExecutable(tool)
            switch tool {
            case .codex: return try codexModels(executable: executable)
            case .claude: return try claudeModels(executable: executable)
            }
        }
    }

    func sendPrompt(tool: Tool, text: String, systemPrompt: String?, model: String) -> AnyPublisher<String, AIServiceError> {
        run { [self] in
            let executable = try requireExecutable(tool)
            switch tool {
            case .codex: return try codexPrompt(executable: executable, text: text, systemPrompt: systemPrompt, model: model)
            case .claude: return try claudePrompt(executable: executable, text: text, systemPrompt: systemPrompt, model: model)
            }
        }
    }

    // MARK: - Codex

    private func codexModels(executable: String) throws -> [String] {
        let input = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"a-instant","version":"1.0"}}}"#,
            #"{"jsonrpc":"2.0","method":"initialized"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"model/list","params":{}}"#,
        ].joined(separator: "\n") + "\n"

        // app-server keeps running until stdin closes; stop as soon as the model list arrives.
        let result = try runSync(
            executable: executable,
            arguments: ["app-server"],
            stdin: input,
            keepStdinOpen: true,
            timeout: listTimeout,
            stopWhen: { $0.contains(#""id":2,"#) && $0.hasSuffix("\n") }
        )

        for line in result.stdout.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (json["id"] as? Int) == 2 else { continue }
            if let error = json["error"] as? [String: Any] {
                throw AIServiceError.apiError("Codex: \(error["message"] as? String ?? "model/list failed")")
            }
            let entries = (json["result"] as? [String: Any])?["data"] as? [[String: Any]] ?? []
            let visible = entries.filter { ($0["hidden"] as? Bool) != true }
            // Put the CLI's default model first so it gets picked automatically.
            let sorted = visible.filter { ($0["isDefault"] as? Bool) == true } + visible.filter { ($0["isDefault"] as? Bool) != true }
            let models = sorted.compactMap { ($0["model"] as? String) ?? ($0["id"] as? String) }
            if models.isEmpty { throw AIServiceError.apiError("Codex returned no models. Run `codex login` in Terminal.") }
            return models
        }
        throw AIServiceError.apiError("Codex did not return a model list. \(result.stderr.suffix(300))")
    }

    private func codexPrompt(executable: String, text: String, systemPrompt: String?, model: String) throws -> String {
        let workDir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: workDir) }
        let outputFile = workDir.appendingPathComponent("last-message.txt")

        var args = [
            "exec",
            "--skip-git-repo-check",
            "--ephemeral",
            "--sandbox", "read-only",
            "-C", workDir.path,
            "-c", "model_reasoning_effort=\"low\"",
            "-o", outputFile.path,
        ]
        if !model.isEmpty {
            args += ["-m", model]
        }
        if let systemPrompt, !systemPrompt.isEmpty {
            args += ["-c", "developer_instructions=\(tomlString(systemPrompt))"]
        }
        args.append("-")

        let result = try runSync(executable: executable, arguments: args, stdin: text, timeout: promptTimeout, currentDirectory: workDir)
        let output = (try? String(contentsOf: outputFile, encoding: .utf8)) ?? ""
        guard result.status == 0, !output.isEmpty else {
            throw AIServiceError.apiError("Codex failed (exit \(result.status)): \(lastLines(result.stderr))")
        }
        return output
    }

    // MARK: - Claude Code

    private var claudeBaseArgs: [String] {
        [
            "-p",
            "--tools", "",
            "--setting-sources", "",
            "--strict-mcp-config",
            "--no-session-persistence",
        ]
    }

    private func claudeModels(executable: String) throws -> [String] {
        let input = #"{"type":"control_request","request_id":"models","request":{"subtype":"initialize"}}"# + "\n"
        let result = try runSync(
            executable: executable,
            arguments: claudeBaseArgs + ["--input-format", "stream-json", "--output-format", "stream-json", "--verbose"],
            stdin: input,
            timeout: listTimeout
        )

        for line in result.stdout.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["type"] as? String == "control_response",
                  let response = json["response"] as? [String: Any] else { continue }
            if response["subtype"] as? String == "error" {
                throw AIServiceError.apiError("Claude Code: \(response["error"] as? String ?? "initialize failed")")
            }
            let entries = (response["response"] as? [String: Any])?["models"] as? [[String: Any]] ?? []
            let models = entries.compactMap { $0["value"] as? String }
            if models.isEmpty { throw AIServiceError.apiError("Claude Code returned no models. Run `claude` in Terminal to sign in.") }
            return models
        }
        throw AIServiceError.apiError("Claude Code did not return a model list. \(lastLines(result.stderr))")
    }

    private func claudePrompt(executable: String, text: String, systemPrompt: String?, model: String) throws -> String {
        let workDir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: workDir) }

        var args = claudeBaseArgs + ["--output-format", "json"]
        if !model.isEmpty {
            args += ["--model", model]
        }
        if let systemPrompt, !systemPrompt.isEmpty {
            args += ["--system-prompt", systemPrompt]
        }

        let result = try runSync(executable: executable, arguments: args, stdin: text, timeout: promptTimeout, currentDirectory: workDir)
        guard let data = result.stdout.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AIServiceError.apiError("Claude Code failed (exit \(result.status)): \(lastLines(result.stderr + result.stdout))")
        }
        let output = json["result"] as? String ?? ""
        if (json["is_error"] as? Bool) == true || output.isEmpty {
            throw AIServiceError.apiError("Claude Code: \(output.isEmpty ? lastLines(result.stderr) : output)")
        }
        return output
    }

    // MARK: - Process helpers

    private struct ProcessResult {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    private func run<T>(_ work: @escaping () throws -> T) -> AnyPublisher<T, AIServiceError> {
        Future { [queue] promise in
            queue.async {
                do {
                    promise(.success(try work()))
                } catch let error as AIServiceError {
                    Logger.shared.log("CLI provider error: \(error.localizedDescription)")
                    promise(.failure(error))
                } catch {
                    Logger.shared.log("CLI provider error: \(error)")
                    promise(.failure(.unknown(error)))
                }
            }
        }
        .eraseToAnyPublisher()
    }

    private func requireExecutable(_ tool: Tool) throws -> String {
        guard let path = executablePath(for: tool) else {
            throw AIServiceError.apiError("\(tool.displayName) was not found. \(tool.installHint)")
        }
        return path
    }

    private func makeScratchDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("a-instant-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func runSync(
        executable: String,
        arguments: [String],
        environment overrideEnv: [String: String]? = nil,
        stdin: String? = nil,
        keepStdinOpen: Bool = false,
        timeout: TimeInterval,
        currentDirectory: URL? = nil,
        stopWhen: ((String) -> Bool)? = nil
    ) throws -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = overrideEnv ?? environment
        process.currentDirectoryURL = currentDirectory ?? FileManager.default.temporaryDirectory

        let outPipe = Pipe()
        let errPipe = Pipe()
        let inPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = inPipe

        let lock = NSLock()
        var outData = Data()
        var errData = Data()
        let finished = DispatchSemaphore(value: 0)
        let stopSignal = DispatchSemaphore(value: 0)

        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { return }
            lock.lock()
            outData.append(chunk)
            let shouldStop = stopWhen.map { $0(String(decoding: outData, as: UTF8.self)) } ?? false
            lock.unlock()
            if shouldStop { stopSignal.signal() }
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { return }
            lock.lock()
            errData.append(chunk)
            lock.unlock()
        }
        process.terminationHandler = { _ in finished.signal() }

        do {
            try process.run()
        } catch {
            throw AIServiceError.apiError("Could not launch \(executable): \(error.localizedDescription)")
        }

        if let stdin, let data = stdin.data(using: .utf8) {
            try? inPipe.fileHandleForWriting.write(contentsOf: data)
        }
        if !keepStdinOpen {
            try? inPipe.fileHandleForWriting.close()
        }

        let deadline = DispatchTime.now() + timeout
        var timedOut = false
        if stopWhen != nil {
            // Wait for either the stop condition or process exit.
            let waiter = DispatchSemaphore(value: 0)
            DispatchQueue.global().async { stopSignal.wait(); waiter.signal() }
            DispatchQueue.global().async { finished.wait(); finished.signal(); waiter.signal() }
            if waiter.wait(timeout: deadline) == .timedOut { timedOut = true }
            if process.isRunning {
                try? inPipe.fileHandleForWriting.close()
                process.terminate()
            }
            _ = finished.wait(timeout: .now() + 3)
            stopSignal.signal() // release the helper if it is still waiting
        } else if finished.wait(timeout: deadline) == .timedOut {
            timedOut = true
            process.terminate()
            _ = finished.wait(timeout: .now() + 3)
        }
        if keepStdinOpen { try? inPipe.fileHandleForWriting.close() }

        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        let restOut = outPipe.fileHandleForReading.readDataToEndOfFile()
        let restErr = errPipe.fileHandleForReading.readDataToEndOfFile()

        lock.lock()
        outData.append(restOut)
        errData.append(restErr)
        let stdout = String(decoding: outData, as: UTF8.self)
        let stderr = String(decoding: errData, as: UTF8.self)
        lock.unlock()

        if timedOut && stopWhen.map({ !$0(stdout) }) ?? true {
            throw AIServiceError.apiError("\(URL(fileURLWithPath: executable).lastPathComponent) timed out after \(Int(timeout))s")
        }
        return ProcessResult(status: process.isRunning ? -1 : process.terminationStatus, stdout: stdout, stderr: stderr)
    }

    private func tomlString(_ value: String) -> String {
        var escaped = ""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\\": escaped += "\\\\"
            case "\"": escaped += "\\\""
            case "\n": escaped += "\\n"
            case "\r": escaped += "\\r"
            case "\t": escaped += "\\t"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    escaped += String(format: "\\u%04X", scalar.value)
                } else {
                    escaped.unicodeScalars.append(scalar)
                }
            }
        }
        return "\"\(escaped)\""
    }

    private func lastLines(_ text: String, count: Int = 4) -> String {
        text.split(separator: "\n").suffix(count).joined(separator: "\n")
    }
}
