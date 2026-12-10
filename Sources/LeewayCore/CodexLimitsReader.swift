import Foundation

/// Asks the official Codex CLI for an account's current limits through its app server (`account/rateLimits/read`).
/// The answer covers the account wherever its sessions run, including other machines. The request reads limits
/// only: it starts no session and spends no quota, and Leeway never sees Codex credentials.
public struct CodexLimitsReader: Sendable {
    private static let timeout: TimeInterval = 30
    private static let answerID: Double = 1
    private static let messages = [
        #"{"method":"initialize","id":0,"params":{"clientInfo":{"name":"leeway","title":"Leeway","version":"\#(LeewayVersion.current)"}}}"#,
        #"{"method":"initialized"}"#,
        // Leeway never shows reset credits, and asking for them can hold the answer up to five seconds.
        #"{"method":"account/rateLimits/read","id":1,"params":{"excludeResetCreditDetails":true}}"#,
    ]
    private static let arguments = ["app-server", "--disable", "plugins"]
    /// Codex and OpenAI settings (keys, access tokens, workload identity, endpoint overrides such as where a
    /// refresh token goes) are meant for one profile, and Leeway asks several: the request answers only from the
    /// folder's saved login and Codex's defaults. `SPIFFE_ENDPOINT_SOCKET` selects a workload identity too.
    private static let removedPrefixes = ["CODEX_", "OPENAI_"]
    private static let removedVariables: Set<String> = ["SPIFFE_ENDPOINT_SOCKET"]

    private let runner: any ProcessRunner
    private let environment: [String: String]
    private let executable: String
    private let clock: @Sendable () -> Date
    private let isCancelled: @Sendable () -> Bool

    public init(runner: any ProcessRunner, environment: [String: String], executable: String = "codex",
                clock: @escaping @Sendable () -> Date, isCancelled: @escaping @Sendable () -> Bool = { Task.isCancelled }) {
        self.runner = runner; self.environment = environment; self.executable = executable
        self.clock = clock; self.isCancelled = isCancelled
    }

    /// Codex loads the folder's `.env` after launch, which can restore the variables removed below and answer
    /// for another identity, and sends the saved login to any `chatgpt_base_url` its `config.toml` sets, so a
    /// folder with either is never asked.
    public static func canRead(_ target: Target) -> Bool {
        let folder = target.configDir
        guard !FileManager.default.fileExists(atPath: folder.appendingPathComponent(".env").path) else { return false }
        let config = (try? String(contentsOf: folder.appendingPathComponent("config.toml"), encoding: .utf8)) ?? ""
        return !config.split(whereSeparator: \.isNewline).contains { line in
            !line.trimmingCharacters(in: .whitespaces).hasPrefix("#") && line.contains("chatgpt_base_url")
        }
    }

    /// Runs the app server with the account folder as `CODEX_HOME` and without plugins, so a poll never syncs or
    /// upgrades the profile's plugins. Process failures expose no output.
    /// - Throws: `AccountReadError` for every path that yields no usable reading, so callers can record the cause.
    public func read(_ target: Target) throws -> Snapshot {
        var env = environment.filter { variable in
            !Self.removedVariables.contains(variable.key) && !Self.removedPrefixes.contains { variable.key.hasPrefix($0) }
        }
        env["CODEX_HOME"] = target.configDir.path
        let output = try runner.run(ProcessRequest(executable: executable, arguments: Self.arguments, environment: env,
            workingDirectory: FileManager.default.temporaryDirectory, input: Self.messages.joined(separator: "\n") + "\n",
            closesInputWhen: { Self.answer(in: $0) != nil }, timeout: Self.timeout, isCancelled: isCancelled))
        if output.exitCode == 127 { throw AccountReadError.cliMissing }
        if output.exitCode == 124 { throw AccountReadError.timeout }
        guard let answer = Self.answer(in: output.stdout) else { throw AccountReadError.probeFailed }
        return try snapshot(answer, account: target.id)
    }

    private func snapshot(_ answer: [String: Any], account: String) throws -> Snapshot {
        if let error = answer["error"] as? [String: Any] {
            let message = error["message"] as? String ?? ""
            throw message.contains("authentication") ? AccountReadError.notSignedIn : AccountReadError.probeFailed
        }
        guard let result = answer["result"] as? [String: Any], let limits = result["rateLimits"] as? [String: Any],
              // Codex falls back to a model-specific bucket when the account's own `codex` one is missing.
              (limits["limitId"] as? String ?? "codex") == "codex" else { throw AccountReadError.invalidOutput }
        var windows: [Double: UsageWindow] = [:]
        for key in ["primary", "secondary"] {
            guard let raw = limits[key] as? [String: Any], let minutes = quotaNumber(raw["windowDurationMins"]),
                  let used = quotaNumber(raw["usedPercent"]), let reset = quotaDate(raw["resetsAt"]) else { continue }
            guard (0...100).contains(used) else { throw AccountReadError.invalidOutput }
            windows[minutes] = UsageWindow(pct: rounded(used), resetsAt: reset)
        }
        guard windows[300] != nil || windows[10080] != nil else { throw AccountReadError.invalidOutput }
        return Snapshot(account: account, at: clock(), plan: limits["planType"] as? String,
            fiveHour: windows[300] ?? UsageWindow(), sevenDay: windows[10080] ?? UsageWindow(), source: .codexAppServer)
    }

    /// The complete output line answering the limits request, if it has arrived.
    private static func answer(in output: String) -> [String: Any]? {
        output.split(separator: "\n").lazy.compactMap { jsonObject(Data($0.utf8)) }
            .first { quotaNumber($0["id"]) == answerID }
    }
}
