import Foundation
import Testing
@testable import LeewayCore

/// A Codex home whose local logs hold one reading of the given age, as when its sessions run on another machine.
private func codexHome(logAge: TimeInterval, week: Double) throws -> URL {
    let home = try temporaryDirectory()
    let sessions = home.appendingPathComponent(".codex/sessions")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    try codexLine(at: now.addingTimeInterval(-logAge), week: week)
        .write(to: sessions.appendingPathComponent("rollout-one.jsonl"), atomically: true, encoding: .utf8)
    return home
}

private func codexService(_ home: URL, store: SnapshotStore, runner: any ProcessRunner, at time: Date = now) -> UsageService {
    UsageService(home: home, policy: Policy(), store: store, runner: runner, environment: [:], clock: { time })
}

private let signedOut = """
    {"id":0,"result":{}}
    {"error":{"code":-32600,"message":"codex account authentication required to read rate limits"},"id":1}

    """

@Test func codexRefresh_SessionsRunElsewhere_ReadsTheAccountFromTheAppServer() async throws {
    let home = try codexHome(logAge: 30 * hour, week: 2)
    defer { try? FileManager.default.removeItem(at: home) }
    let runner = FakeRunner(output: ProcessOutput(exitCode: 0, stdout: appServerOutput(week: 74, five: 10)))
    let service = codexService(home, store: try SnapshotStore(path: ":memory:"), runner: runner)
    let account = try #require(try await service.status(refresh: true).accounts.first)
    #expect(account.sevenDay.pct == 74)
    #expect(account.asOf == now)
    #expect(!account.stale)
    #expect(account.error == nil)
    #expect(account.source == "codex-app-server")
    #expect(runner.calls.map(\.arguments) == [["app-server", "--disable", "plugins"]])
}

@Test func codexRefresh_NeverReadLiveWithoutTheCLI_ReadsTheLogsAsBefore() async throws {
    let home = try codexHome(logAge: 60, week: 9)
    defer { try? FileManager.default.removeItem(at: home) }
    let store = try SnapshotStore(path: ":memory:")
    let poller = codexService(home, store: store, runner: FakeRunner(output: ProcessOutput(exitCode: 127, stdout: "")))
    let account = try #require(try await poller.status(refresh: true).accounts.first)
    #expect(account.sevenDay.pct == 9)
    #expect(!account.stale)
    #expect(account.error == nil)
    #expect(account.source == "codex-log")
}

@Test func codexRefresh_NeverReadLiveAndSignedOut_ReadsTheLogsAsBefore() async throws {
    let home = try codexHome(logAge: 60, week: 9)
    defer { try? FileManager.default.removeItem(at: home) }
    let store = try SnapshotStore(path: ":memory:")
    let poller = codexService(home, store: store, runner: FakeRunner(output: ProcessOutput(exitCode: 0, stdout: signedOut)))
    let account = try #require(try await poller.status(refresh: true).accounts.first)
    #expect(account.sevenDay.pct == 9)
    #expect(!account.stale)
    #expect(account.error == nil)
    #expect(account.source == "codex-log")
}

@Test func codexRefresh_AppServerRecovers_ClearsTheFailure() async throws {
    let home = try codexHome(logAge: 8 * hour, week: 9)
    defer { try? FileManager.default.removeItem(at: home) }
    let store = try SnapshotStore(path: ":memory:")
    _ = try await codexService(home, store: store, runner: FakeRunner(output: ProcessOutput(exitCode: 124, stdout: "")))
        .status(refresh: true)
    let recovered = codexService(home, store: store,
        runner: FakeRunner(output: ProcessOutput(exitCode: 0, stdout: appServerOutput(week: 40, five: 3))))
    let account = try #require(try await recovered.status(refresh: true).accounts.first)
    #expect(account.sevenDay.pct == 40)
    #expect(!account.stale)
    #expect(account.error == nil)
}

@Test func codexRefresh_UnreadableRolloutLog_StillReadsTheAppServer() async throws {
    let home = try codexHome(logAge: 8 * hour, week: 9)
    let log = home.appendingPathComponent(".codex/sessions/rollout-one.jsonl")
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: log.path)
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: log.path)
        try? FileManager.default.removeItem(at: home)
    }
    let runner = FakeRunner(output: ProcessOutput(exitCode: 0, stdout: appServerOutput(week: 40, five: 3)))
    let account = try #require(try await codexService(home, store: try SnapshotStore(path: ":memory:"), runner: runner)
        .status(refresh: true).accounts.first)
    #expect(account.sevenDay.pct == 40)
    #expect(!account.stale)
    #expect(account.error == nil)
}

@Test func codexRefresh_PartialLogReadingWithoutTheCLI_IsStale() async throws {
    let home = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    let sessions = home.appendingPathComponent(".codex/sessions")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    // The log keeps only the weekly window while an earlier reading's five-hour window is still active.
    try codexLine(at: now.addingTimeInterval(-hour), week: 9).replacingOccurrences(of: "\"primary\":", with: "\"ignored\":")
        .write(to: sessions.appendingPathComponent("rollout-one.jsonl"), atomically: true, encoding: .utf8)
    let store = try SnapshotStore(path: ":memory:")
    try store.record(Snapshot(account: "codex-default", at: now.addingTimeInterval(-2 * hour),
        fiveHour: UsageWindow(pct: 2, resetsAt: now.addingTimeInterval(hour)), sevenDay: UsageWindow(pct: 8, resetsAt: reset)))
    _ = try await codexService(home, store: store, runner: FakeRunner(output: ProcessOutput(exitCode: 127, stdout: "")))
        .status(refresh: true)
    let account = try #require(try await codexService(home, store: store, runner: FakeRunner()).status().accounts.first)
    #expect(account.stale)
    #expect(account.error == .invalidOutput)
}

private func tokenLine(_ at: Date) -> String {
    "{\"timestamp\":\"\(ISO8601DateFormatter().string(from: at))\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\","
        + "\"info\":{\"last_token_usage\":{\"input_tokens\":100,\"output_tokens\":50}}}}"
}

@Test func codexRefresh_NewAccount_BackfillsTheWeekBeforeItsFirstLiveReading() async throws {
    let home = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    let sessions = home.appendingPathComponent(".codex/sessions")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    let lines = [-60.0, -40, -20, -5].map { tokenLine(now.addingTimeInterval($0 * hour)) } + [codexLine(at: now.addingTimeInterval(-2 * hour), week: 9)]
    try lines.joined(separator: "\n").write(to: sessions.appendingPathComponent("rollout-one.jsonl"), atomically: true, encoding: .utf8)
    let runner = FakeRunner(output: ProcessOutput(exitCode: 0, stdout: appServerOutput(week: 12, five: 3)))
    let document = try await codexService(home, store: try SnapshotStore(path: ":memory:"), runner: runner).status(refresh: true)
    let history = try #require(document.history["codex-default"])
    let estimated = history.filter(\.estimated)
    #expect(!estimated.isEmpty)
    #expect(estimated.allSatisfy { $0.at < now && $0.pct <= 12 })
    // Log readings never join an account read live.
    #expect(history.filter { !$0.estimated }.map(\.pct) == [12])
}

@Test func codexStatus_NoPoller_ReadsTheLocalLogsWithoutLaunchingCodex() async throws {
    let home = try codexHome(logAge: 60, week: 95)
    defer { try? FileManager.default.removeItem(at: home) }
    let runner = FakeRunner()
    let account = try #require(try await codexService(home, store: try SnapshotStore(path: ":memory:"), runner: runner)
        .status().accounts.first)
    #expect(account.sevenDay.pct == 95)
    #expect(!account.stale)
    #expect(account.source == "codex-log")
    #expect(runner.calls.isEmpty)
}

@Test func codexStatus_ReadingFromAnEarlierBuild_ReportsTheLogSource() async throws {
    let home = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
    let store = try SnapshotStore(path: ":memory:")
    try store.record(Snapshot(account: "codex-default", at: now.addingTimeInterval(-60), sevenDay: UsageWindow(pct: 9, resetsAt: reset)))
    let account = try #require(try await codexService(home, store: store, runner: FakeRunner()).status().accounts.first)
    #expect(account.sevenDay.pct == 9)
    #expect(account.source == "codex-log")
}

@Test func codexStatus_ReadLiveOnce_IgnoresLaterLogsAndKeepsAFailure() async throws {
    let home = try codexHome(logAge: 8 * hour, week: 9)
    defer { try? FileManager.default.removeItem(at: home) }
    let store = try SnapshotStore(path: ":memory:")
    _ = try await codexService(home, store: store, runner: FakeRunner(output: ProcessOutput(exitCode: 0, stdout: appServerOutput(week: 40, five: 3))),
        at: now.addingTimeInterval(-hour)).status(refresh: true)
    // A local session then writes limits it cached earlier, and the next request fails.
    try codexLine(at: now.addingTimeInterval(-60), week: 20)
        .write(to: home.appendingPathComponent(".codex/sessions/rollout-two.jsonl"), atomically: true, encoding: .utf8)
    _ = try await codexService(home, store: store, runner: FakeRunner(output: ProcessOutput(exitCode: 124, stdout: ""))).status(refresh: true)
    let document = try await codexService(home, store: store, runner: FakeRunner()).status()
    let account = try #require(document.accounts.first)
    #expect(account.sevenDay.pct == 40)
    #expect(account.source == "codex-app-server")
    #expect(account.error == .timeout)
    #expect(account.stale)
    #expect(try #require(document.history["codex-default"]).filter { !$0.estimated }.map(\.pct) == [40])
}

@Test func codexRefresh_AnswerWithoutFiveHourAfterAnExpiredLogWindow_ReportsTheAppServer() async throws {
    let home = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
    let store = try SnapshotStore(path: ":memory:")
    try store.record(Snapshot(account: "codex-default", at: now.addingTimeInterval(-10 * hour),
        fiveHour: UsageWindow(pct: 40, resetsAt: now.addingTimeInterval(-5 * hour)), sevenDay: UsageWindow(pct: 9, resetsAt: reset),
        source: .codexLog))
    let weekOnly = "{\"id\":0,\"result\":{}}\n{\"id\":1,\"result\":{\"rateLimits\":{\"primary\":{\"usedPercent\":12,"
        + "\"windowDurationMins\":10080,\"resetsAt\":\(reset.timeIntervalSince1970)},\"secondary\":null}}}\n"
    let runner = FakeRunner(output: ProcessOutput(exitCode: 0, stdout: weekOnly))
    let account = try #require(try await codexService(home, store: store, runner: runner).status(refresh: true).accounts.first)
    #expect(account.sevenDay.pct == 12)
    #expect(account.source == "codex-app-server")
}

@Test func codexRefresh_BatchWithThreeReadingsOfTheWeek_SkipsTheBackfill() async throws {
    let home = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    let sessions = home.appendingPathComponent(".codex/sessions")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    let lines = [-60.0, -40, -20, -5].map { tokenLine(now.addingTimeInterval($0 * hour)) }
        + [-4.0, -3, -2].map { codexLine(at: now.addingTimeInterval($0 * hour), week: 9) }
    try lines.joined(separator: "\n").write(to: sessions.appendingPathComponent("rollout-one.jsonl"), atomically: true, encoding: .utf8)
    let store = try SnapshotStore(path: ":memory:")
    let runner = FakeRunner(output: ProcessOutput(exitCode: 127, stdout: ""))
    _ = try await codexService(home, store: store, runner: runner).status(refresh: true)
    #expect(try store.windowHistory("codex-default", resetsAt: reset).allSatisfy { !$0.estimated })
}

@Test func codexStatus_InvalidOutputFromAnEarlierLogRead_DoesNotOutliveANewerReading() async throws {
    let home = try codexHome(logAge: 60, week: 30)
    defer { try? FileManager.default.removeItem(at: home) }
    let store = try SnapshotStore(path: ":memory:")
    // Earlier builds recorded this when the logs held no reading yet.
    try store.markFailed("codex-default", at: now.addingTimeInterval(-2 * hour), reason: .invalidOutput)
    let account = try #require(try await codexService(home, store: store, runner: FakeRunner()).status().accounts.first)
    #expect(account.sevenDay.pct == 30)
    #expect(account.error == nil)
    #expect(!account.stale)
}

@Test func codexRefresh_FolderWithADotenv_ReadsTheLogsWithoutLaunchingCodex() async throws {
    let home = try codexHome(logAge: 60, week: 9)
    defer { try? FileManager.default.removeItem(at: home) }
    // Codex loads this file after launch, which can switch the identity the request answers for.
    try "OPENAI_IDENTITY_TOKEN_FILE=/dev/null\n".write(to: home.appendingPathComponent(".codex/.env"), atomically: true, encoding: .utf8)
    let runner = FakeRunner(output: ProcessOutput(exitCode: 0, stdout: appServerOutput(week: 40, five: 3)))
    let account = try #require(try await codexService(home, store: try SnapshotStore(path: ":memory:"), runner: runner)
        .status(refresh: true).accounts.first)
    #expect(runner.calls.isEmpty)
    #expect(account.sevenDay.pct == 9)
    #expect(account.source == "codex-log")
}

@Test func codexRefresh_ReadLiveThenADotenvAppears_KeepsTheLastRequestFailure() async throws {
    let home = try codexHome(logAge: 60, week: 9)
    defer { try? FileManager.default.removeItem(at: home) }
    let store = try SnapshotStore(path: ":memory:")
    _ = try await codexService(home, store: store, runner: FakeRunner(output: ProcessOutput(exitCode: 0, stdout: appServerOutput(week: 40, five: 3))),
        at: now.addingTimeInterval(-hour)).status(refresh: true)
    _ = try await codexService(home, store: store, runner: FakeRunner(output: ProcessOutput(exitCode: 124, stdout: ""))).status(refresh: true)
    try "OPENAI_IDENTITY_TOKEN_FILE=/dev/null\n".write(to: home.appendingPathComponent(".codex/.env"), atomically: true, encoding: .utf8)
    _ = try await codexService(home, store: store, runner: FakeRunner()).status(refresh: true)
    let account = try #require(try await codexService(home, store: store, runner: FakeRunner()).status().accounts.first)
    #expect(account.sevenDay.pct == 40)
    #expect(account.error == .timeout)
}

@Test func codexRefresh_NeverReadLiveWithNoLogReading_KeepsTheRequestFailure() async throws {
    let home = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
    let store = try SnapshotStore(path: ":memory:")
    let polled = try #require(try await codexService(home, store: store, runner: FakeRunner(output: ProcessOutput(exitCode: 0, stdout: signedOut)))
        .status(refresh: true).accounts.first)
    #expect(polled.error == .notSignedIn)
    let cached = try #require(try await codexService(home, store: store, runner: FakeRunner()).status().accounts.first)
    #expect(cached.error == .notSignedIn)
}

@Test func codexRefresh_ProfileWithItsOwnUsageEndpoint_ReadsTheLogsWithoutLaunchingCodex() async throws {
    let home = try codexHome(logAge: 60, week: 9)
    defer { try? FileManager.default.removeItem(at: home) }
    // Codex would send the saved login to this address; Leeway never asks it to.
    try "model = \"gpt-5\"\n\n[profiles.work]\nchatgpt_base_url = \"https://example.com/backend-api\"\n"
        .write(to: home.appendingPathComponent(".codex/config.toml"), atomically: true, encoding: .utf8)
    let runner = FakeRunner(output: ProcessOutput(exitCode: 0, stdout: appServerOutput(week: 40, five: 3)))
    let account = try #require(try await codexService(home, store: try SnapshotStore(path: ":memory:"), runner: runner)
        .status(refresh: true).accounts.first)
    #expect(runner.calls.isEmpty)
    #expect(account.source == "codex-log")
}

@Test func codexRefresh_NeverReadLiveWithOnlyExpiredLogWindows_KeepsTheRequestFailure() async throws {
    let home = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    let sessions = home.appendingPathComponent(".codex/sessions")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    let expired = ISO8601DateFormatter().string(from: now.addingTimeInterval(-9 * 24 * hour))
    let past = now.addingTimeInterval(-2 * 24 * hour).timeIntervalSince1970
    try ("{\"timestamp\":\"\(expired)\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"rate_limits\":{"
        + "\"primary\":{\"used_percent\":5,\"window_minutes\":300,\"resets_at\":\(past)},"
        + "\"secondary\":{\"used_percent\":9,\"window_minutes\":10080,\"resets_at\":\(past)}}}}")
        .write(to: sessions.appendingPathComponent("rollout-one.jsonl"), atomically: true, encoding: .utf8)
    let account = try #require(try await codexService(home, store: try SnapshotStore(path: ":memory:"),
        runner: FakeRunner(output: ProcessOutput(exitCode: 0, stdout: signedOut))).status(refresh: true).accounts.first)
    #expect(account.error == .notSignedIn)
}
