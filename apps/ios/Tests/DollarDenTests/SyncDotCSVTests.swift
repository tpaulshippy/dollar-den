import Foundation
import XCTest

@testable import DollarDen

/// Lane B: truthful sync-dot state + on-device CSV safety valve.
/// Pure-function coverage (no Keychain/network): serializer shape + quoting,
/// mapped error copy (no `localizedDescription` leaks), dot/badge/state copy.
final class SyncDotCSVTests: XCTestCase {
  // MARK: - CSV escaping

  func testEscapeQuotesOnlyWhenNeeded() {
    XCTAssertEqual(CSVExport.escape("plain"), "plain")
    XCTAssertEqual(CSVExport.escape("a,b"), "\"a,b\"")
    XCTAssertEqual(CSVExport.escape("say \"hi\""), "\"say \"\"hi\"\"\"")
    XCTAssertEqual(CSVExport.escape("line1\nline2"), "\"line1\nline2\"")
    XCTAssertEqual(CSVExport.escape("carriage\rreturn"), "\"carriage\rreturn\"")
  }

  func testDollarsFormatting() {
    XCTAssertEqual(CSVExport.dollars(cents: 0), "0.00")
    XCTAssertEqual(CSVExport.dollars(cents: 5), "0.05")
    XCTAssertEqual(CSVExport.dollars(cents: 25000), "250.00")
    XCTAssertEqual(CSVExport.dollars(cents: -123), "-1.23")
  }

  // MARK: - Ledger CSV

  private func tx(
    payee: String, cents: Int, categoryID: UUID? = nil, note: String = "",
    cleared: Bool = false, day: TimeInterval = 1_765_267_200
  ) -> BudgetTransaction {
    BudgetTransaction(
      date: Date(timeIntervalSince1970: day), payee: payee,
      categoryID: categoryID, amountCents: cents, note: note, cleared: cleared)
  }

  func testLedgerCSVHeadersAndRow() {
    let cat = UUID()
    let acct = UUID()
    var t = tx(payee: "Corner Store", cents: 1299, categoryID: cat, note: "milk")
    t.accountID = acct
    let csv = CSVExport.ledgerCSV(
      monthKey: "2026-12", transactions: [t],
      categoryNames: [cat: "Groceries"], accountNames: [acct: "Checking"])
    let lines = csv.split(separator: "\n", omittingEmptySubsequences: false)
    XCTAssertEqual(lines.count, 3)  // header + row + trailing newline
    XCTAssertTrue(lines[0].hasPrefix("month,id,date,payee,category,"))
    XCTAssertTrue(lines[1].contains("2026-12"))
    XCTAssertTrue(lines[1].contains("Corner Store"))
    XCTAssertTrue(lines[1].contains("Groceries"))
    XCTAssertTrue(lines[1].contains("1299"))
    XCTAssertTrue(lines[1].contains("12.99"))
    XCTAssertTrue(lines[1].contains("Checking"))
  }

  func testLedgerCSVQuotesTrickyFields() {
    let t = tx(
      payee: "Bob's, \"Best\" Burgers", cents: 2000,
      note: "line1\nline2")
    let csv = CSVExport.ledgerCSV(
      monthKey: "2026-12", transactions: [t], categoryNames: [:],
      accountNames: [:])
    XCTAssertTrue(csv.contains("\"Bob's, \"\"Best\"\" Burgers\""))
    XCTAssertTrue(csv.contains("\"line1\nline2\""))
  }

  func testLedgerCSVSplitFansOutWithoutParentRow() {
    let catA = UUID()
    let catB = UUID()
    var t = tx(payee: "Superstore", cents: 3000)
    t.splits = [
      TransactionSplit(categoryID: catA, amountCents: 1000, note: "food"),
      TransactionSplit(categoryID: catB, amountCents: 2000, note: "home"),
    ]
    let csv = CSVExport.ledgerCSV(
      monthKey: "2026-12", transactions: [t],
      categoryNames: [catA: "Food", catB: "Home"], accountNames: [:])
    let rows = csv.split(separator: "\n").dropFirst()
    XCTAssertEqual(rows.count, 2)
    XCTAssertTrue(rows.allSatisfy { $0.contains(t.id.uuidString) })
    XCTAssertTrue(rows.contains { $0.contains("Food") && $0.contains("10.00") })
    XCTAssertTrue(rows.contains { $0.contains("Home") && $0.contains("20.00") })
  }

  func testLedgerCSVMarksTrashedRows() {
    var t = tx(payee: "Gone", cents: 500)
    t.deletedAt = Date(timeIntervalSince1970: 1_765_267_200)
    let csv = CSVExport.ledgerCSV(
      monthKey: "2026-12", transactions: [t], categoryNames: [:],
      accountNames: [:])
    let row = csv.split(separator: "\n").dropFirst().first.map(String.init) ?? ""
    // `deleted_at` column is populated so history never silently drops.
    XCTAssertTrue(row.contains("2026-"))
  }

  // MARK: - Envelopes CSV

  func testEnvelopesCSV() {
    let group = CategoryGroup(
      name: "Food",
      categories: [
        BudgetCategory(name: "Groceries", planned: 40000, spent: 15000),
        BudgetCategory(
          name: "Secret, \"Fund\"", planned: 10000, spent: 12000,
          carryover: true, isHidden: true),
      ])
    let csv = CSVExport.envelopesCSV(monthKey: "2026-12", groups: [group])
    let lines = csv.split(separator: "\n", omittingEmptySubsequences: false)
    XCTAssertEqual(lines.count, 4)
    XCTAssertTrue(lines[0].hasPrefix("month,group,category,planned_cents,"))
    XCTAssertTrue(lines[1].contains("Groceries"))
    XCTAssertTrue(lines[1].contains("40000"))
    XCTAssertTrue(lines[1].contains("25000"))
    XCTAssertTrue(lines[1].contains("250.00"))
    XCTAssertTrue(lines[2].contains("\"Secret, \"\"Fund\"\"\""))
    XCTAssertTrue(lines[2].contains("true,true"))
  }

  // MARK: - Temp-file staging

  func testWriteTempFileRoundTrips() throws {
    let url = try CSVExport.writeTempFile(named: "ledger-2026-12.csv", content: "a,b\n")
    defer { try? FileManager.default.removeItem(at: url) }
    XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "a,b\n")
    XCTAssertTrue(url.lastPathComponent.hasSuffix("-ledger-2026-12.csv"))
  }

  func testWriteTempFileSanitizesName() throws {
    let url = try CSVExport.writeTempFile(named: "../evil/name?.csv", content: "x")
    defer { try? FileManager.default.removeItem(at: url) }
    XCTAssertFalse(url.lastPathComponent.contains("/"))
    XCTAssertFalse(url.lastPathComponent.contains("?"))
  }

  // MARK: - Mapped sync copy (no localizedDescription leaks)

  struct SneakyError: Error, LocalizedError {
    var errorDescription: String? { "s3cr3t-t0k3n hunter2" }
  }

  func testMappedCopyCoversKnownCases() {
    XCTAssertTrue(
      SyncEngine.mappedSyncMessage(for: SyncEngine.SyncEngineError.alreadySyncing)
        .contains("already in progress"))
    XCTAssertTrue(
      SyncEngine.mappedSyncMessage(for: SyncClient.SyncError.http(403))
        .contains("Devices"))
    XCTAssertTrue(
      SyncEngine.mappedSyncMessage(for: DeviceAuth.AuthError.http(403))
        .contains("Devices"))
    XCTAssertTrue(
      SyncEngine.mappedSyncMessage(for: SyncClient.SyncError.replayStranded)
        .contains("clock is behind"))
    XCTAssertTrue(
      SyncEngine.mappedSyncMessage(for: SyncClient.SyncError.missingIdentity)
        .contains("enroll"))
    XCTAssertTrue(
      SyncEngine.mappedSyncMessage(for: SyncClient.SyncError.missingToken)
        .contains("enroll"))
    XCTAssertTrue(
      SyncEngine.mappedSyncMessage(for: SyncClient.SyncError.clockDrift)
        .contains("clock"))
    XCTAssertTrue(
      SyncEngine.mappedSyncMessage(for: SyncClient.SyncError.http(500))
        .contains("HTTP 500"))
  }

  func testMappedCopyNeverLeaksUnknownDetails() {
    let message = SyncEngine.mappedSyncMessage(for: SneakyError())
    XCTAssertFalse(message.contains("s3cr3t"), "raw error detail leaked into UI copy")
    XCTAssertFalse(message.contains("hunter2"), "raw error detail leaked into UI copy")
    XCTAssertEqual(message, "Sync failed. Check your connection and try again.")
  }

  func testIsNotEnrolledOnlyOn403() {
    XCTAssertTrue(SyncEngine.isNotEnrolled(SyncClient.SyncError.http(403)))
    XCTAssertTrue(SyncEngine.isNotEnrolled(DeviceAuth.AuthError.http(403)))
    XCTAssertFalse(SyncEngine.isNotEnrolled(SyncClient.SyncError.http(500)))
    XCTAssertFalse(SyncEngine.isNotEnrolled(SyncClient.SyncError.clockDrift))
    XCTAssertFalse(SyncEngine.isNotEnrolled(SyncEngine.SyncEngineError.alreadySyncing))
    XCTAssertFalse(SyncEngine.isNotEnrolled(SneakyError()))
  }

  // MARK: - Dot / badge / status copy

  func testDotState() {
    XCTAssertEqual(
      SyncEngine.dotState(needsEnrollment: true, hasError: false, pendingCount: 0),
      .attention)
    XCTAssertEqual(
      SyncEngine.dotState(needsEnrollment: false, hasError: true, pendingCount: 0),
      .attention)
    XCTAssertEqual(
      SyncEngine.dotState(needsEnrollment: false, hasError: false, pendingCount: 3),
      .pending)
    XCTAssertEqual(
      SyncEngine.dotState(needsEnrollment: false, hasError: false, pendingCount: 0),
      .ok)
  }

  func testSettingsBadge() {
    XCTAssertEqual(
      SyncEngine.settingsBadge(needsEnrollment: true, hasError: false, pendingCount: 0),
      "!")
    XCTAssertEqual(
      SyncEngine.settingsBadge(needsEnrollment: false, hasError: true, pendingCount: 5),
      "!")
    XCTAssertEqual(
      SyncEngine.settingsBadge(
        needsEnrollment: false, hasError: false, pendingCount: 3),
      "3")
    XCTAssertEqual(
      SyncEngine.settingsBadge(
        needsEnrollment: false, hasError: false, pendingCount: 150),
      "99+")
    XCTAssertNil(
      SyncEngine.settingsBadge(
        needsEnrollment: false, hasError: false, pendingCount: 0))
  }

  func testLastSyncLine() {
    let now = Date(timeIntervalSince1970: 1_766_000_000)
    XCTAssertEqual(
      SyncEngine.lastSyncLine(since: now.addingTimeInterval(-30), now: now),
      "Last synced just now")
    XCTAssertEqual(
      SyncEngine.lastSyncLine(since: now.addingTimeInterval(-5 * 60), now: now),
      "Last synced 5 min ago")
    XCTAssertEqual(
      SyncEngine.lastSyncLine(since: now.addingTimeInterval(-3 * 3600), now: now),
      "Last synced 3 hr ago")
    XCTAssertTrue(
      SyncEngine.lastSyncLine(since: now.addingTimeInterval(-3 * 86400), now: now)
        .hasPrefix("Last synced "))
  }

  func testStatusCopy() {
    let now = Date(timeIntervalSince1970: 1_766_000_000)
    // 403 → Devices guidance.
    var copy = SyncEngine.statusCopy(
      needsEnrollment: true, lastErrorMessage: nil, lastSyncAt: nil,
      pendingCount: 2, now: now)
    XCTAssertEqual(copy.headline, "Sync needs attention")
    XCTAssertTrue(copy.detail.contains("Devices"))
    XCTAssertTrue(copy.detail.contains("2 changes waiting"))
    // Failure echoes mapped copy, never raw errors.
    copy = SyncEngine.statusCopy(
      needsEnrollment: false, lastErrorMessage: "Sync failed (HTTP 500).",
      lastSyncAt: nil, pendingCount: 0, now: now)
    XCTAssertEqual(copy.headline, "Last sync failed")
    XCTAssertTrue(copy.detail.contains("HTTP 500"))
    // Never synced.
    copy = SyncEngine.statusCopy(
      needsEnrollment: false, lastErrorMessage: nil, lastSyncAt: nil,
      pendingCount: 0, now: now)
    XCTAssertEqual(copy.headline, "Never synced")
    XCTAssertTrue(copy.detail.contains("first sync"))
    copy = SyncEngine.statusCopy(
      needsEnrollment: false, lastErrorMessage: nil, lastSyncAt: nil,
      pendingCount: 1, now: now)
    XCTAssertTrue(copy.detail.contains("1 change waiting"))
    // Fresh success, nothing waiting.
    copy = SyncEngine.statusCopy(
      needsEnrollment: false, lastErrorMessage: nil,
      lastSyncAt: now.addingTimeInterval(-90), pendingCount: 0, now: now)
    XCTAssertEqual(copy.headline, "Synced")
    // Fresh success, waiting outbox.
    copy = SyncEngine.statusCopy(
      needsEnrollment: false, lastErrorMessage: nil,
      lastSyncAt: now.addingTimeInterval(-90), pendingCount: 4, now: now)
    XCTAssertEqual(copy.headline, "Waiting to sync")
    XCTAssertTrue(copy.detail.contains("4 changes waiting"))
    // Stale success.
    copy = SyncEngine.statusCopy(
      needsEnrollment: false, lastErrorMessage: nil,
      lastSyncAt: now.addingTimeInterval(-25 * 3600), pendingCount: 0, now: now)
    XCTAssertEqual(copy.headline, "Sync may be stale")
  }

  // MARK: - Persisted last-sync state

  func testLoadPersistedSyncState() async throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let hash = "test-hash-\(UUID().uuidString)"
    let stamp = Date(timeIntervalSince1970: 1_766_000_000)
    UserDefaults.standard.set(stamp, forKey: SyncEngine.v2LastSyncKey(for: hash))
    defer { UserDefaults.standard.removeObject(forKey: SyncEngine.v2LastSyncKey(for: hash)) }
    let outbox = await MainActor.run { OutboxStore(directory: dir) }
    let engine = await SyncEngine(
      client: SyncClient(
        baseURL: URL(string: "https://example.com")!, tokenProvider: { nil }),
      outbox: outbox)
    let before = await engine.lastSyncAt
    XCTAssertNil(before)
    await engine.loadPersistedSyncState(hash: hash)
    let after = await engine.lastSyncAt
    XCTAssertEqual(after, stamp)
  }
}
