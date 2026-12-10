import Foundation
import Testing
@testable import LeewayCore

/// What `codex app-server` prints for Leeway's three messages: the handshake answer, a notification, then the limits.
func appServerOutput(week: Double = 74, five: Double? = nil, plan: String = "prolite") -> String {
    let weekly = "{\"usedPercent\":\(week),\"windowDurationMins\":10080,\"resetsAt\":\(reset.timeIntervalSince1970)}"
    let session = five.map {
        "{\"usedPercent\":\($0),\"windowDurationMins\":300,\"resetsAt\":\(now.addingTimeInterval(hour).timeIntervalSince1970)}"
    } ?? "null"
    return """
    {"id":0,"result":{"userAgent":"codex"}}
    {"method":"remoteControl/status/changed","params":{}}
    {"id":1,"result":{"rateLimits":{"limitId":"codex","primary":\(weekly),"secondary":\(session),"planType":"\(plan)"},"accountId":"hidden-account"}}

    """
}

private let codexTarget = Target(id: "codex-default", provider: .codex, label: "Codex",
    configDir: URL(fileURLWithPath: "/example/.codex"))

private func limitsReader(_ output: ProcessOutput, environment: [String: String] = [:]) -> (CodexLimitsReader, FakeRunner) {
    let runner = FakeRunner(output: output)
    return (CodexLimitsReader(runner: runner, environment: environment, clock: { now }), runner)
}

@Test func codexLimits_SignedInAccount_ReadsTheAccountWindowsAndPlan() throws {
    let (reader, _) = limitsReader(ProcessOutput(exitCode: 0, stdout: appServerOutput(week: 74, five: 10)))
    let snapshot = try reader.read(codexTarget)
    #expect(snapshot.account == "codex-default")
    #expect(snapshot.at == now)
    #expect(snapshot.plan == "prolite")
    #expect(snapshot.sevenDay == UsageWindow(pct: 74, resetsAt: reset))
    #expect(snapshot.fiveHour == UsageWindow(pct: 10, resetsAt: now.addingTimeInterval(hour)))
    #expect(!(try JSONCodec.string(snapshot)).contains("hidden-account"))
}

@Test func codexLimits_WeeklyOnlyPlan_LeavesTheSessionWindowEmpty() throws {
    let (reader, _) = limitsReader(ProcessOutput(exitCode: 0, stdout: appServerOutput(week: 2)))
    let snapshot = try reader.read(codexTarget)
    #expect(snapshot.sevenDay.pct == 2)
    #expect(snapshot.fiveHour == UsageWindow())
}

@Test func codexLimits_Request_AsksTheFolderAccountThroughTheAppServer() throws {
    let (reader, runner) = limitsReader(ProcessOutput(exitCode: 0, stdout: appServerOutput()), environment: [
        "PATH": "/usr/bin", "CODEX_HOME": "/other", "OPENAI_API_KEY": "test-key", "CODEX_API_KEY": "test-key",
        "CODEX_ACCESS_TOKEN": "test-token", "OPENAI_FEDERATION_RULE_ID": "test-rule", "OPENAI_IDENTITY_TOKEN_FILE": "/test/token",
        "OPENAI_IDENTITY_TOKEN_SOURCE": "test", "SPIFFE_ENDPOINT_SOCKET": "/test/socket", "OPENAI_SPIFFE_AUDIENCE": "test",
        "OPENAI_SPIFFE_ID": "test", "OPENAI_WORKLOAD_IDENTITY_CONTEXT": "test",
        // Any Codex or OpenAI override, such as where a saved login's refresh token is sent.
        "CODEX_REFRESH_TOKEN_URL_OVERRIDE": "https://example.com", "OPENAI_BASE_URL": "https://example.com"])
    _ = try reader.read(codexTarget)
    let request = try #require(runner.calls.first)
    #expect(runner.calls.count == 1)
    #expect(request.executable == "codex")
    // The usage request goes to OpenAI's own address, whatever a profile or system config sets.
    #expect(request.arguments == ["app-server", "--disable", "plugins", "-c", "chatgpt_base_url=\"https://chatgpt.com/backend-api/\""])
    #expect(request.environment == ["PATH": "/usr/bin", "CODEX_HOME": "/example/.codex"])
    let methods = (request.input ?? "").split(separator: "\n").compactMap { jsonObject(Data($0.utf8))?["method"] as? String }
    #expect(methods == ["initialize", "initialized", "account/rateLimits/read"])
    let limitsRequest = (request.input ?? "").split(separator: "\n").compactMap { jsonObject(Data($0.utf8)) }.last
    #expect((limitsRequest?["params"] as? [String: Any])?["excludeResetCreditDetails"] as? Bool == true)
    let closes = try #require(request.closesInputWhen)
    #expect(!closes("{\"id\":0,\"result\":{}}\n"))
    #expect(closes(appServerOutput()))
}

@Test func codexLimits_SignedOut_ThrowsNotSignedIn() {
    let output = """
    {"id":0,"result":{}}
    {"error":{"code":-32600,"message":"codex account authentication required to read rate limits"},"id":1}

    """
    let (reader, _) = limitsReader(ProcessOutput(exitCode: 0, stdout: output))
    #expect(throws: AccountReadError.notSignedIn) { try reader.read(codexTarget) }
}

@Test(arguments: [
    (ProcessOutput(exitCode: 127, stdout: ""), AccountReadError.cliMissing),
    (ProcessOutput(exitCode: 124, stdout: ""), .timeout),
    (ProcessOutput(exitCode: 0, stdout: "{\"id\":0,\"result\":{}}\n"), .probeFailed),
    (ProcessOutput(exitCode: 0, stdout: "{\"id\":1,\"error\":{\"code\":-32603,\"message\":\"private detail\"}}\n"), .probeFailed),
    (ProcessOutput(exitCode: 0, stdout: appServerOutput(week: 101)), .invalidOutput),
    (ProcessOutput(exitCode: 0, stdout: "{\"id\":1,\"result\":{\"rateLimits\":{\"primary\":null,\"secondary\":null}}}\n"), .invalidOutput),
])
func codexLimits_NoUsableAnswer_ThrowsItsSafeReason(_ output: ProcessOutput, _ reason: AccountReadError) {
    let (reader, _) = limitsReader(output)
    #expect(throws: reason) { try reader.read(codexTarget) }
}

@Test func codexLimits_ModelSpecificBucket_IsNotTheAccountQuota() {
    let output = appServerOutput().replacingOccurrences(of: "\"limitId\":\"codex\"", with: "\"limitId\":\"codex_other_model\"")
    let (reader, _) = limitsReader(ProcessOutput(exitCode: 0, stdout: output))
    #expect(throws: AccountReadError.invalidOutput) { try reader.read(codexTarget) }
}
