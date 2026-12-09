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

  func testEscapeHardensFormulaInjection() {
    // Leading formula characters (after trimming spaces/tabs) get a `'`
    // prefix so spreadsheets never execute cell content — payees/notes
    // flow in from imports and other household devices.
    XCTAssertEqual(CSVExport.escape("=SUM(A1:A2)"), "'=SUM(A1:A2)")
    XCTAssertEqual(CSVExport.escape(" =cmd"), "' =cmd")
    XCTAssertEqual(CSVExport.escape("+2+2"), "'+2+2")
    XCTAssertEqual(CSVExport.escape("@handle"), "'@handle")
    XCTAssertEqual(CSVExport.escape("-notanumber"), "'-notanumber")
    // Plain numbers stay numeric: a leading `-` on a value is not a formula.
    XCTAssertEqual(CSVExport.escape("-123"), "-123")
    XCTAssertEqual(CSVExport.escape("-1.23"), "-1.23")
    XCTAssertEqual(CSVExport.escape("42"), "42")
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

  func testLedgerCSVSplitFallsBackToParentNote() {
    let catA = UUID()
    var t = tx(payee: "Superstore", cents: 1000, note: "parent note")
    t.splits = [
      TransactionSplit(categoryID: catA, amountCents: 600, note: ""),
      TransactionSplit(categoryID: catA, amountCents: 400, note: "own note"),
    ]
    let csv = CSVExport.ledgerCSV(
      monthKey: "2026-12", transactions: [t], categoryNames: [:], accountNames: [:])
    let rows = csv.split(separator: "\n").dropFirst().map(String.init)
    XCTAssertEqual(rows.count, 2)
    // A split with no note of its own keeps the parent row's note.
    XCTAssertTrue(rows[0].contains("parent note"))
    XCTAssertTrue(rows[1].contains("own note"))
  }

  func testLedgerCSVMarksTrashedRows() {
    var t = tx(payee: "Gone", cents: 500)
    // Distinct from `tx.date` (2025-12-01-ish): a different day entirely,
    // so the assertion can only pass via the `deleted_at` column.
    t.deletedAt = Date(timeIntervalSince1970: 1_800_000_000)  // 2027-01-15 UTC
    let csv = CSVExport.ledgerCSV(
      monthKey: "2026-12", transactions: [t], categoryNames: [:],
      accountNames: [:])
    let row = csv.split(separator: "\n").dropFirst().first.map(String.init) ?? ""
    let fields = row.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
    XCTAssertEqual(fields.count, 16)
    XCTAssertTrue(fields[2].hasPrefix("2025-"), "date column: \(fields[2])")
    XCTAssertTrue(
      fields[13].hasPrefix("2027-01-15T"), "deleted_at column: \(fields[13])")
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

  func testWriteStagedFileIsStableAndOverwrites() throws {
    let first = try CSVExport.writeStagedFile(named: "ledger-2099-01.csv", content: "one\n")
    defer { try? FileManager.default.removeItem(at: first) }
    // Same name = same path, content replaced in place: refreshes never
    // delete the file a presented ShareLink still references.
    let second = try CSVExport.writeStagedFile(named: "ledger-2099-01.csv", content: "two\n")
    XCTAssertEqual(first, second)
    XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "two\n")
    XCTAssertEqual(first.lastPathComponent, "ledger-2099-01.csv")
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
    // Enroll-side HTTP statuses keep their code (403 routes to Devices
    // above), except 401: the remedy is re-enrollment, not a retry.
    XCTAssertTrue(
      SyncEngine.mappedSyncMessage(for: DeviceAuth.AuthError.http(503))
        .contains("HTTP 503"))
    let auth401 = SyncEngine.mappedSyncMessage(for: DeviceAuth.AuthError.http(401))
    XCTAssertTrue(auth401.contains("Devices"))
    XCTAssertTrue(auth401.contains("sign in again"))
    XCTAssertFalse(auth401.contains("HTTP 401"))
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
    // Attention carries NO badge: the red dot is its sole tab signal, so
    // the two never collide in the same corner.
    XCTAssertNil(
      SyncEngine.settingsBadge(needsEnrollment: true, hasError: false, pendingCount: 0))
    XCTAssertNil(
      SyncEngine.settingsBadge(needsEnrollment: false, hasError: true, pendingCount: 5))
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

  func testMoreTabAccessibilityLabel() {
    XCTAssertEqual(
      SyncEngine.moreTabAccessibilityLabel(
        needsEnrollment: true, hasError: false, pendingCount: 0),
      "More, sync needs attention")
    XCTAssertEqual(
      SyncEngine.moreTabAccessibilityLabel(
        needsEnrollment: false, hasError: true, pendingCount: 2),
      "More, sync needs attention")
    XCTAssertEqual(
      SyncEngine.moreTabAccessibilityLabel(
        needsEnrollment: false, hasError: false, pendingCount: 1),
      "More, 1 change waiting to sync")
    XCTAssertEqual(
      SyncEngine.moreTabAccessibilityLabel(
        needsEnrollment: false, hasError: false, pendingCount: 4),
      "More, 4 changes waiting to sync")
    XCTAssertEqual(
      SyncEngine.moreTabAccessibilityLabel(
        needsEnrollment: false, hasError: false, pendingCount: 0),
      "More")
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
    // Boundary: exactly `staleAfter` old is still fresh; one second past
    // is stale.
    copy = SyncEngine.statusCopy(
      needsEnrollment: false, lastErrorMessage: nil,
      lastSyncAt: now.addingTimeInterval(-SyncEngine.staleAfter), pendingCount: 0, now: now)
    XCTAssertEqual(copy.headline, "Synced")
    copy = SyncEngine.statusCopy(
      needsEnrollment: false, lastErrorMessage: nil,
      lastSyncAt: now.addingTimeInterval(-SyncEngine.staleAfter - 1), pendingCount: 0,
      now: now)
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
    // Household switch: loading a hash with no stored success clears the
    // previous household's value instead of leaving it on screen.
    await engine.loadPersistedSyncState(hash: "never-synced-\(UUID().uuidString)")
    let cleared = await engine.lastSyncAt
    XCTAssertNil(cleared)
  }
}
