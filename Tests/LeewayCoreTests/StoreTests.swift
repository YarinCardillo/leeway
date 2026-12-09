import Foundation
import CSQLite
import Testing
@testable import LeewayCore

func temporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("leeway-test-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

@Test func storeKeepsLatestAndRepeatedReadingsAreIdempotent() throws {
    let store = try SnapshotStore(path: ":memory:")
    let older = Snapshot(account: "first", at: now.addingTimeInterval(-hour), sevenDay: UsageWindow(pct: 20, resetsAt: reset))
    let newer = Snapshot(account: "first", at: now, sevenDay: UsageWindow(pct: 30, resetsAt: reset))
    try store.record(newer)
    try store.record(older)
    try store.record(newer)
    #expect(try store.latest("first") == newer)
    #expect(try store.windowHistory("first", resetsAt: reset).map(\.pct) == [20, 30])
    #expect(try store.latest("absent") == nil)
}

@Test func storeIncludesTimestampWindowDespiteResetDriftAndUsesBoundParameters() throws {
    let store = try SnapshotStore(path: ":memory:")
    for (index, delta) in [-7 * 24 * hour, -3601, -3600, 0, 3600, 3601].enumerated() {
        try store.record(Snapshot(account: "x'; DROP TABLE snapshots;--", at: now.addingTimeInterval(Double(index)),
            sevenDay: UsageWindow(pct: Double(index), resetsAt: reset.addingTimeInterval(delta))))
    }
    #expect(try store.windowHistory("x'; DROP TABLE snapshots;--", resetsAt: reset).map(\.pct) == [0, 1, 2, 3, 4, 5])
}

@Test func storePersistsFailuresAcrossConnectionsAndClearsAfterSuccess() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("usage.sqlite").path
    let store = try SnapshotStore(path: path)
    try store.markFailed("first", at: now)
    #expect(try SnapshotStore(path: path).hasFailure("first"))
    try store.record(Snapshot(account: "first", at: now,
        fiveHour: UsageWindow(pct: 5, resetsAt: reset), sevenDay: UsageWindow(pct: 20, resetsAt: reset)))
    #expect(try !store.hasFailure("first"))
}

@Test func store_FreshWeeklyReading_DoesNotInheritExpiredFiveHourTimestamp() throws {
    let store = try SnapshotStore(path: ":memory:")
    try store.record(Snapshot(account: "one", at: now.addingTimeInterval(-24 * hour),
        fiveHour: UsageWindow(pct: 5, resetsAt: now.addingTimeInterval(-hour)), sevenDay: UsageWindow(pct: 10, resetsAt: reset)))
    try store.record(Snapshot(account: "one", at: now, sevenDay: UsageWindow(pct: 13, resetsAt: reset)))
    #expect(try store.latest("one")?.at == now)
    #expect(try !store.hasFailure("one"))
}

@Test func store_WindowBoundaryAndResetDrift_MatchEngineTimestampFilter() throws {
    let store = try SnapshotStore(path: ":memory:")
    let start = reset.addingTimeInterval(-Forecaster.week)
    try store.record(Snapshot(account: "one", at: start,
        sevenDay: UsageWindow(pct: 1, resetsAt: reset)))
    try store.record(Snapshot(account: "one", at: now,
        sevenDay: UsageWindow(pct: 13, resetsAt: reset.addingTimeInterval(7200))))
    #expect(try store.windowHistory("one", resetsAt: reset).map(\.pct) == [1, 13])
}

@Test func failureReason_SurvivesReopeningAndEndsWithTheNextReading() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("history.sqlite").path
    try SnapshotStore(path: path).markFailed("first", at: now, reason: .notSignedIn)
    let reopened = try SnapshotStore(path: path)
    #expect(try reopened.failureReason("first") == .notSignedIn)
    #expect(try reopened.failureReason("first", after: now) == nil)
    try reopened.record(Snapshot(account: "first", at: now.addingTimeInterval(60), sevenDay: UsageWindow(pct: 5, resetsAt: reset)))
    #expect(try reopened.failureReason("first") == nil)
}

@Test func failuresTableWithoutReasonColumn_IsMigratedInPlace() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("history.sqlite").path
    var legacy: OpaquePointer?
    #expect(sqlite3_open(path, &legacy) == SQLITE_OK)
    #expect(sqlite3_exec(legacy, "CREATE TABLE failures (account TEXT PRIMARY KEY NOT NULL, at REAL NOT NULL); INSERT INTO failures VALUES ('first', 100)", nil, nil, nil) == SQLITE_OK)
    sqlite3_close(legacy)
    let store = try SnapshotStore(path: path)
    #expect(try store.hasFailure("first"))
    #expect(try store.failureReason("first") == nil)
    try store.markFailed("first", at: now, reason: .timeout)
    #expect(try store.failureReason("first") == .timeout)
}

@Test func refreshRequests_CollapseAndAreTakenOnce() throws {
    let store = try SnapshotStore(path: ":memory:")
    #expect(try !store.hasRefreshRequest())
    #expect(try !store.takeRefreshRequest())
    try store.requestRefresh(at: now)
    try store.requestRefresh(at: now.addingTimeInterval(5))
    #expect(try store.hasRefreshRequest())
    #expect(try store.takeRefreshRequest())
    #expect(try !store.takeRefreshRequest())
}

private func storedSchemaVersion(_ path: String) -> Int32 {
    var connection: OpaquePointer?
    guard sqlite3_open_v2(path, &connection, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return -1 }
    defer { sqlite3_close(connection) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(connection, "PRAGMA user_version", -1, &statement, nil) == SQLITE_OK else { return -1 }
    defer { sqlite3_finalize(statement) }
    return sqlite3_step(statement) == SQLITE_ROW ? sqlite3_column_int(statement, 0) : -1
}

@Test func store_FreshDatabase_RecordsTheCurrentSchemaVersion() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("history.sqlite").path
    _ = try SnapshotStore(path: path)
    #expect(SnapshotStore.schemaVersion == 3)
    #expect(storedSchemaVersion(path) == SnapshotStore.schemaVersion)
}

@Test func store_VersionTwoDatabase_GainsReadingSourcesAndItsReadingsHaveNone() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("history.sqlite").path
    var legacy: OpaquePointer?
    #expect(sqlite3_open(path, &legacy) == SQLITE_OK)
    #expect(sqlite3_exec(legacy, """
        CREATE TABLE snapshots (account TEXT NOT NULL, at REAL NOT NULL, plan TEXT, five_pct REAL, five_reset REAL, week_pct REAL,
            week_reset REAL, estimated INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(account, at));
        INSERT INTO snapshots (account, at, week_pct, week_reset) VALUES ('codex-default', \(now.timeIntervalSince1970), 9, \(reset.timeIntervalSince1970));
        PRAGMA user_version = 2;
        """, nil, nil, nil) == SQLITE_OK)
    sqlite3_close(legacy)
    let store = try SnapshotStore(path: path)
    #expect(storedSchemaVersion(path) == 3)
    let old = try #require(try store.latest("codex-default"))
    #expect(old.sevenDay.pct == 9)
    #expect(old.source == nil)
    try store.record(Snapshot(account: "codex-default", at: now.addingTimeInterval(60), sevenDay: UsageWindow(pct: 10, resetsAt: reset),
        source: .codexAppServer))
    #expect(try store.latest("codex-default")?.source == .codexAppServer)
}

@Test func store_WindowsFromReadingsOfDifferentSources_HaveNoSingleSource() throws {
    let store = try SnapshotStore(path: ":memory:")
    try store.record(Snapshot(account: "codex-default", at: now.addingTimeInterval(-hour),
        fiveHour: UsageWindow(pct: 5, resetsAt: now.addingTimeInterval(hour)), sevenDay: UsageWindow(pct: 9, resetsAt: reset), source: .codexLog))
    try store.record(Snapshot(account: "codex-default", at: now, sevenDay: UsageWindow(pct: 10, resetsAt: reset), source: .codexAppServer))
    let merged = try #require(try store.latest("codex-default"))
    #expect(merged.fiveHour.pct == 5)
    #expect(merged.source == nil)
}

@Test func store_UnversionedLegacyDatabase_IsStampedWithoutLosingRows() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("history.sqlite").path
    var legacy: OpaquePointer?
    #expect(sqlite3_open(path, &legacy) == SQLITE_OK)
    #expect(sqlite3_exec(legacy, "CREATE TABLE failures (account TEXT PRIMARY KEY NOT NULL, at REAL NOT NULL); INSERT INTO failures VALUES ('first', 100)", nil, nil, nil) == SQLITE_OK)
    sqlite3_close(legacy)
    #expect(storedSchemaVersion(path) == 0)
    let store = try SnapshotStore(path: path)
    #expect(try store.hasFailure("first"))
    #expect(storedSchemaVersion(path) == SnapshotStore.schemaVersion)
}

@Test func store_NewerSchemaThanTheBinary_IsRefusedAndTheFileIsUntouched() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("history.sqlite")
    let newer = SnapshotStore.schemaVersion + 1
    var connection: OpaquePointer?
    #expect(sqlite3_open(file.path, &connection) == SQLITE_OK)
    #expect(sqlite3_exec(connection, "CREATE TABLE future (id INTEGER); PRAGMA user_version = \(newer)", nil, nil, nil) == SQLITE_OK)
    sqlite3_close(connection)
    let before = try Data(contentsOf: file)
    do {
        _ = try SnapshotStore(path: file.path)
        Issue.record("a store from a newer leeway was opened")
    } catch CoreError.storeNewerThanBinary {
    } catch { Issue.record("unexpected error \(error)") }
    #expect(try Data(contentsOf: file) == before)
    #expect(storedSchemaVersion(file.path) == newer)
}

private func openLegacyStoreFile(_ path: String, version: Int) throws {
    var connection: OpaquePointer?
    try #require(sqlite3_open(path, &connection) == SQLITE_OK)
    defer { sqlite3_close(connection) }
    let sql = """
        CREATE TABLE snapshots (account TEXT NOT NULL, at REAL NOT NULL, plan TEXT, five_pct REAL, five_reset REAL, week_pct REAL, week_reset REAL, PRIMARY KEY(account, at));
        CREATE TABLE failures (account TEXT PRIMARY KEY NOT NULL, at REAL NOT NULL, reason TEXT);
        CREATE TABLE refresh_requests (id INTEGER PRIMARY KEY NOT NULL CHECK (id = 1), at REAL NOT NULL);
        INSERT INTO snapshots VALUES ('old', \(now.timeIntervalSince1970 - 3600), NULL, NULL, NULL, 20, \(reset.timeIntervalSince1970));
        PRAGMA user_version = \(version)
        """
    try #require(sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK)
}

@Test func store_VersionOneDatabase_IsMigratedKeepingItsRowsAsReal() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("history.sqlite").path
    try openLegacyStoreFile(path, version: 1)
    let store = try SnapshotStore(path: path)
    #expect(storedSchemaVersion(path) == SnapshotStore.schemaVersion)
    #expect(try store.windowHistory("old", resetsAt: reset) == [HistoryPoint(at: now.addingTimeInterval(-3600), pct: 20)])
    try store.record(Snapshot(account: "old", at: now, sevenDay: UsageWindow(pct: 25, resetsAt: reset)))
    #expect(try SnapshotStore(path: path).windowHistory("old", resetsAt: reset).map(\.pct) == [20, 25])
}

@Test func store_EstimatedPoints_AreMarkedAndNeverBecomeTheLatestReading() throws {
    let store = try SnapshotStore(path: ":memory:")
    let anchor = Snapshot(account: "new", at: now, sevenDay: UsageWindow(pct: 30, resetsAt: reset))
    let backfill = [HistoryPoint(at: now.addingTimeInterval(-2 * hour), pct: 10, estimated: true),
                    HistoryPoint(at: now.addingTimeInterval(-hour), pct: 30, estimated: true)]
    #expect(try !store.hasReadings("new"))
    try store.record(anchor, estimated: backfill)
    #expect(try store.hasReadings("new"))
    #expect(try store.windowHistory("new", resetsAt: reset) == backfill + [HistoryPoint(at: now, pct: 30)])
    #expect(try store.latest("new") == anchor)
    try store.record(anchor, estimated: backfill)
    #expect(try store.windowHistory("new", resetsAt: reset).count == 3)
}

@Test func store_OlderLogValueAfterALiveReading_NeverLowersTheWindow() throws {
    // A Codex log record can repeat limits its session cached before the live reading.
    let store = try SnapshotStore(path: ":memory:")
    try store.record(Snapshot(account: "codex-default", at: now.addingTimeInterval(-hour),
        sevenDay: UsageWindow(pct: 96, resetsAt: reset), source: .codexAppServer))
    try store.record(Snapshot(account: "codex-default", at: now, sevenDay: UsageWindow(pct: 20, resetsAt: reset), source: .codexLog),
        standsIn: true)
    let shown = try #require(try store.latest("codex-default"))
    #expect(shown.sevenDay.pct == 96)
    #expect(shown.source == .codexAppServer)
    try store.record(Snapshot(account: "codex-default", at: now.addingTimeInterval(60), sevenDay: UsageWindow(pct: 97, resetsAt: reset),
        source: .codexLog), standsIn: true)
    #expect(try store.latest("codex-default")?.sevenDay.pct == 97)
}

@Test func store_LatestActiveAtNow_LeavesOutAWindowThatHasSinceExpired() throws {
    let store = try SnapshotStore(path: ":memory:")
    try store.record(Snapshot(account: "codex-default", at: now.addingTimeInterval(-3 * hour),
        fiveHour: UsageWindow(pct: 40, resetsAt: now.addingTimeInterval(-hour)), source: .codexLog))
    try store.record(Snapshot(account: "codex-default", at: now.addingTimeInterval(-2 * hour),
        sevenDay: UsageWindow(pct: 12, resetsAt: reset), source: .codexAppServer))
    let atReading = try #require(try store.latest("codex-default"))
    #expect(atReading.at == now.addingTimeInterval(-3 * hour))
    let atNow = try #require(try store.latest("codex-default", activeAt: now))
    #expect(atNow.at == now.addingTimeInterval(-2 * hour))
    #expect(atNow.source == .codexAppServer)
}
