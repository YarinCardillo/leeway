import Foundation

/// Blocking provider access runs on a dispatch worker, outside the service actor and Swift executor.
struct SourceReadings: Sendable {
    let home: URL
    let runner: any ProcessRunner
    let environment: [String: String]
    let clock: @Sendable () -> Date

    func read(_ targets: [Target]) async -> [(String, [Snapshot], AccountReadError?)] {
        let cancellation = ReadingCancellation()
        return await withTaskCancellationHandler {
            await read(targets, cancellation: cancellation)
        } onCancel: { cancellation.cancel() }
    }

    /// The local Codex log readings of each target, without launching Codex.
    func codexLogs(_ targets: [Target]) async -> [(String, [Snapshot])] {
        await onWorker { targets.map { ($0.id, codexLogs($0)) } }
    }

    private func read(_ targets: [Target], cancellation: ReadingCancellation) async -> [(String, [Snapshot], AccountReadError?)] {
        await onWorker {
            targets.map { target -> (String, [Snapshot], AccountReadError?) in
                guard !cancellation.isCancelled else { return (target.id, [], nil) }
                do {
                    if target.provider == .grok {
                        let snapshot = try GrokBotReader.read(home: target.configDir, account: target.id, now: clock())
                        return (target.id, snapshot.map { [$0] } ?? [], snapshot == nil ? .invalidOutput : nil)
                    }
                    if target.provider == .codex { return try codexReadings(target, cancellation: cancellation) }
                    let snapshot = try ClaudeReader(runner: runner, home: home, environment: environment, clock: clock,
                        isCancelled: { cancellation.isCancelled }).read(target)
                    return (target.id, [snapshot], nil)
                } catch { return (target.id, [], (error as? AccountReadError) ?? .invalidOutput) }
            }
        }
    }

    private func onWorker<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: body()) }
        }
    }

    /// The app server answers for the account wherever its sessions run. The local logs add readings between
    /// polls and stand in when the app server cannot answer; its failure is still reported, so an old log
    /// reading never passes for a current one.
    private func codexReadings(_ target: Target, cancellation: ReadingCancellation) throws -> (String, [Snapshot], AccountReadError?) {
        let logs = codexLogs(target)
        do {
            let current = try CodexLimitsReader(runner: runner, environment: environment, clock: clock,
                isCancelled: { cancellation.isCancelled }).read(target)
            return (target.id, logs + [current], nil)
        } catch let error as AccountReadError {
            return (target.id, logs, error)
        }
    }

    /// The logs only supplement the app server, so an unreadable rollout never stops a reading.
    private func codexLogs(_ target: Target) -> [Snapshot] {
        do { return try CodexReader.history(home: target.configDir, account: target.id) }
        catch {
            FileHandle.standardError.write(Data("Codex rollout logs unreadable; skipping them\n".utf8))
            return []
        }
    }
}

private final class ReadingCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}
