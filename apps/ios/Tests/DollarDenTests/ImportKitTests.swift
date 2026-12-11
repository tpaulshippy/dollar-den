import Foundation
import XCTest

@testable import DollarDen

/// Plan 02 §5: offline import — CSV/QIF/OFX/CAMT parsers, mapper memory,
/// fuzzy + exact dedupe, batch commit, CSV export. No server, no sync.
final class ImportKitTests: XCTestCase {
  // MARK: - Harness

  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  @MainActor
  private func makeStore() throws -> BudgetStore {
    let dir = try makeTempDir()
    return BudgetStore(monthKey: "2026-12", directory: dir, outbox: OutboxStore(directory: dir))
  }

  // MARK: - CSV

  func testCSVBasicParse() {
    let text = "Date,Payee,Amount\n2026-11-01,Starbucks,4.50\n2026-11-02,Whole Foods,82.10\n"
    let profile = CSVProfile(delimiter: ",", hasHeader: true, dateColumn: 0, payeeColumn: 1, amountColumn: 2)
    let rows = CSVParser.parse(text, profile: profile)
    XCTAssertEqual(rows.count, 2)
    XCTAssertEqual(rows[0].payee, "Starbucks")
    XCTAssertEqual(rows[0].amountCents, 450)
    XCTAssertEqual(rows[1].amountCents, 8210)
  }

  func testCSVQuotedCommasAndParens() {
    let text = "Date,Payee,Amount\n2026-11-01,\"Chipotle, Downtown\",12.00\n2026-11-02,Refund,(25.00)\n"
    let profile = CSVProfile(dateColumn: 0, payeeColumn: 1, amountColumn: 2)
    let rows = CSVParser.parse(text, profile: profile)
    XCTAssertEqual(rows.count, 2)
    XCTAssertEqual(rows[0].payee, "Chipotle, Downtown")
    XCTAssertEqual(rows[1].amountCents, 2500) // parens = money out
  }

  func testCSVSemicolonDebitCreditPair() {
    let text = "Datum;Text;Soll;Haben\n01.11.2026;Miete;850.00;\n02.11.2026;Gehalt;;2500.00\n"
    let profile = CSVProfile(
      delimiter: ";", hasHeader: true, dateColumn: 0, payeeColumn: 1,
      amountColumn: -1, debitColumn: 2, creditColumn: 3,
      dateFormat: "dd.MM.yyyy")
    let rows = CSVParser.parse(text, profile: profile)
    XCTAssertEqual(rows.count, 2)
    XCTAssertEqual(rows[0].amountCents, 85000) // debit = out
    XCTAssertEqual(rows[1].amountCents, -250000) // credit = in
  }

  func testCSVFlipAndSuffixModes() {
    let text = "Date,Payee,Amount\n2026-11-01,A,10.00 CR\n2026-11-02,B,5.00 DR\n"
    var profile = CSVProfile(dateColumn: 0, payeeColumn: 1, amountColumn: 2, splitDebitCreditSuffix: true)
    var rows = CSVParser.parse(text, profile: profile)
    XCTAssertEqual(rows[0].amountCents, -1000)
    XCTAssertEqual(rows[1].amountCents, 500)
    profile.flipSigns = true
    rows = CSVParser.parse(text, profile: profile)
    XCTAssertEqual(rows[0].amountCents, 1000)
  }

  func testCSVSniffFindsColumns() {
    let text = "Posted Date,Description,Amount\n11/01/2026,TRADER JOES,42.17\n11/02/2026,SHELL,30.00\n"
    let (profile, _) = CSVParser.sniff(text)
    XCTAssertTrue(profile.hasHeader)
    XCTAssertEqual(profile.payeeColumn, 1)
    XCTAssertEqual(profile.amountColumn, 2)
    let rows = CSVParser.parse(text, profile: profile)
    XCTAssertEqual(rows.count, 2)
    XCTAssertEqual(rows[0].amountCents, 4217)
  }

  func testCSVSniffHeaderNameOverlay() {
    // Bank spellings in shuffled order seed columns by name.
    let text = "Reference,Notes,Cheque,Value,Memo,Posting Date\nR-1,groceries,101,42.17,TRADER JOES,11/01/2026\n"
    let (profile, _) = CSVParser.sniff(text)
    XCTAssertTrue(profile.hasHeader)
    XCTAssertEqual(profile.dateColumn, 5)
    XCTAssertEqual(profile.payeeColumn, 4)
    XCTAssertEqual(profile.amountColumn, 3)
    XCTAssertEqual(profile.fidColumn, 0)
    XCTAssertEqual(profile.noteColumn, 1)
    XCTAssertEqual(profile.checkColumn, 2)
    let rows = CSVParser.parse(text, profile: profile)
    XCTAssertEqual(rows.count, 1)
    XCTAssertEqual(rows[0].payee, "TRADER JOES")
    XCTAssertEqual(rows[0].amountCents, 4217)
    XCTAssertEqual(rows[0].financialID, "R-1")
  }

  func testCSVSniffDebitCreditPairByName() {
    let text = "Transaction Date,Description,Paid Out,Paid In\n2026-11-01,Rent,1200.00,\n2026-11-02,Refund,,42.50\n"
    let (profile, _) = CSVParser.sniff(text)
    XCTAssertTrue(profile.hasHeader)
    XCTAssertTrue(profile.usesDebitCreditPair)
    let rows = CSVParser.parse(text, profile: profile)
    XCTAssertEqual(rows.count, 2)
    XCTAssertEqual(rows[0].amountCents, 120000) // debit = out
    XCTAssertEqual(rows[1].amountCents, -4250) // credit = in
  }

  func testCSVSkipDiagnosticsReport() {
    let text = "Date,Payee,Amount\n2026-11-01,Good,10.00\nnot-a-date,Bad Date,5.00\n2026-11-02,Bad Amount,abc\n2026-11-03,Zero,0.00\n2026-11-04,,7.00\n"
    let profile = CSVProfile(dateColumn: 0, payeeColumn: 1, amountColumn: 2)
    let report = CSVParser.parseWithReport(text, profile: profile)
    XCTAssertEqual(report.rows.count, 1)
    XCTAssertEqual(report.rows[0].payee, "Good")
    XCTAssertEqual(report.skipped.count, 4)
    // Same leniency as before: parse still returns just the good row.
    XCTAssertEqual(CSVParser.parse(text, profile: profile).count, 1)
    let reasons = report.skipped.map(\.reason)
    XCTAssertTrue(reasons.contains(where: { if case .badDate = $0 { return true }; return false }))
    XCTAssertTrue(reasons.contains(where: { if case .badAmount = $0 { return true }; return false }))
    XCTAssertTrue(reasons.contains(.zeroAmount))
    XCTAssertTrue(reasons.contains(.emptyPayeeOrMemo))
    XCTAssertNotNil(report.summary)
    XCTAssertNil(CSVParser.parseWithReport("Date,Payee,Amount\n2026-11-01,Good,10.00\n", profile: profile).summary)
  }

  func testCSVProfileRoundTripsPerAccount() {
    let id = UUID()
    let profile = CSVProfile(delimiter: ";", dateColumn: 2, payeeColumn: 0, amountColumn: 4, dateFormat: "dd.MM.yyyy", flipSigns: true)
    profile.save(accountID: id)
    XCTAssertEqual(CSVProfile.load(accountID: id), profile)
    XCTAssertNil(CSVProfile.load(accountID: UUID()))
  }

  // MARK: - QIF / OFX / CAMT

  func testQIFParse() {
    // QIF T is credit-positive (Quicken family, like OFX TRNAMT): T-42.17
    // is $42.17 OUT (groceries → outflow-positive), T2500.00 is a deposit
    // (inflow-negative). See `QIFParser` convention note.
    let text = "!Type:Bank\nD11/01/2026\nT-42.17\nPTrader Joes\nMGroceries\n^\nD11/02/26\nT2500.00\nPEmployer\nMPaycheck\n^\n"
    let rows = QIFParser.parse(text)
    XCTAssertEqual(rows.count, 2)
    XCTAssertEqual(rows[0].amountCents, 4217)
    XCTAssertEqual(rows[0].payee, "Trader Joes")
    XCTAssertEqual(rows[1].amountCents, -250000)
    XCTAssertEqual(rows[1].payee, "Employer")
  }

  func testOFXParseNegatesCreditConvention() {
    let text = """
      <OFX><BANKMSGSRSV1><STMTTRNRS><STMTRS>
      <BANKTRANLIST>
      <STMTTRN><TRNTYPE>DEBIT<DTPOSTED>20261101<MEMO>COFFEE SHOP<NAME>Starbucks<TRNAMT>-4.50<FITID>20261101001</STMTTRN>
      <STMTTRN><TRNTYPE>CREDIT<DTPOSTED>20261102<MEMO>PAYCHECK<NAME>Employer<TRNAMT>2500.00<FITID>20261102001</STMTTRN>
      </BANKTRANLIST></STMTRS></STMTTRNRS></BANKMSGSRSV1></OFX>
      """
    let rows = OFXParser.parse(text)
    XCTAssertEqual(rows.count, 2)
    // OFX positive = money IN → ImportedRow outflow-positive negates it.
    XCTAssertEqual(rows[0].amountCents, 450)
    XCTAssertEqual(rows[0].financialID, "20261101001")
    XCTAssertEqual(rows[1].amountCents, -250000)
  }

  func testCAMTParse() {
    let text = """
      <?xml version="1.0"?><Document><BkToCstmrStmt><Stmt><Ntry>
      <Amt Ccy="EUR">42.17</Amt><CdtDbtInd>DBIT</CdtDbtInd>
      <BookgDt><Dt>2026-11-01</Dt></BookgDt>
      <NtryDtls><TxDtls><RmtInf><Ustrd>ALDI SAGT</Ustrd></RmtInf></TxDtls></NtryDtls>
      <AcctSvcrRef>REF-1</AcctSvcrRef></Ntry>
      <Ntry><Amt Ccy="EUR">100.00</Amt><CdtDbtInd>CRDT</CdtDbtInd>
      <BookgDt><Dt>2026-11-02</Dt></BookgDt>
      <AddtlNtryInf>Salary</AddtlNtryInf></Ntry>
      </Stmt></BkToCstmrStmt></Document>
      """
    let rows = CAMTParser.parse(text)
    XCTAssertEqual(rows.count, 2)
    XCTAssertEqual(rows[0].amountCents, 4217)
    XCTAssertEqual(rows[0].financialID, "REF-1")
    XCTAssertEqual(rows[1].amountCents, -10000)
  }

  func testDispatcherRejectsEmptyAndUnknown() {
    XCTAssertThrowsError(try ImportDispatcher.parse(filename: "x.csv", data: Data()))
    XCTAssertThrowsError(try ImportDispatcher.parse(filename: "x.xyz", data: Data("hi".utf8)))
  }

  // MARK: - Dedupe

  @MainActor
  func testExactFIDAndFuzzyDedupe() throws {
    let store = try makeStore()
    let acct = store.addAccount(kind: .banking, nickname: "Checking", startingBalance: 100000)!
    let cal = Calendar(identifier: .gregorian)
    func day(_ y: Int, _ m: Int, _ d: Int) -> Date {
      cal.date(from: DateComponents(year: y, month: m, day: d))!
    }
    // Seed one live transaction with an fid tag.
    var seed = BudgetTransaction(
      date: day(2026, 11, 30), payee: "Starbucks Downtown",
      amountCents: 450, note: ImportDedupe.noteWithFID(memo: "coffee", fid: "FID-1"),
      accountID: acct)
    seed.importedName = "Starbucks Downtown"
    store.addTransaction(seed)

    let rows = [
      ImportedRow(date: day(2026, 11, 29), payee: "New Merchant", amountCents: 999, financialID: "FID-1"), // exact fid
      ImportedRow(date: day(2026, 11, 28), payee: "starbucks", amountCents: 450), // fuzzy (same amt, close date, similar payee)
      ImportedRow(date: day(2026, 11, 5), payee: "Brand New", amountCents: 1234), // fresh
      ImportedRow(date: day(2026, 12, 30), payee: "Starbucks Downtown", amountCents: 450), // far window (30d, same payee+amt): fresh
      ImportedRow(date: day(2026, 11, 30), payee: "Starbucks Downtown", amountCents: 499), // same day+payee, different amount: fresh
    ]
    let decisions = ImportDedupe.classify(rows, existing: store.transactions)
    XCTAssertEqual(decisions.count, 5)
    if case .duplicate = decisions[0] {} else { XCTFail("fid dup should classify duplicate") }
    if case .duplicate = decisions[1] {} else { XCTFail("fuzzy dup should classify duplicate") }
    if case .fresh = decisions[2] {} else { XCTFail("new row should be fresh") }
    if case .fresh = decisions[3] {} else { XCTFail("30-day-out same-payee same-amount must stay fresh") }
    if case .fresh = decisions[4] {} else { XCTFail("same-day same-payee different-amount must stay fresh") }
  }

  func testReimportDeletedOptIn() {
    let rows = [ImportedRow(date: Date(), payee: "Old", amountCents: 100, financialID: "GONE-1")]
    let closed = ImportDedupe.classify(rows, existing: [], deletedFIDs: ["GONE-1"], allowReimportDeleted: false)
    if case .duplicate(_, let reason) = closed[0] {
      XCTAssertTrue(reason.contains("Re-import"))
    } else { XCTFail("deleted fid must be duplicate without opt-in") }
    let open = ImportDedupe.classify(rows, existing: [], deletedFIDs: ["GONE-1"], allowReimportDeleted: true)
    if case .reimportable = open[0] {} else { XCTFail("opt-in must reimport") }
  }

  // MARK: - Commit + export

  @MainActor
  func testBatchCommitSingleEnvelopeBurst() throws {
    let store = try makeStore()
    let acct = store.addAccount(kind: .banking, nickname: "Checking", startingBalance: 0)!
    let base = store.transactions.count
    let rows = (0..<50).map { i in
      ImportedRow(date: Date(), payee: "M\(i)", amountCents: 100 + i, financialID: "B-\(i)")
    }
    let n = store.commitImportedTransactions(rows, accountID: acct)
    XCTAssertEqual(n, 50)
    XCTAssertEqual(store.transactions.count, base + 50)
    // FID tags survive for the next import's exact dedupe.
    XCTAssertEqual(ImportDedupe.fidTag(in: store.transactions.last!), "B-49")
    let again = ImportDedupe.classify(rows, existing: store.transactions)
    XCTAssertTrue(again.allSatisfy {
      if case .duplicate = $0 { return true }
      return false
    })
  }

  @MainActor
  func testThousandRowImportUnderTwoSeconds() throws {
    let store = try makeStore()
    let acct = store.addAccount(kind: .banking, nickname: "Checking", startingBalance: 0)!
    let rows = (0..<1000).map { i in
      ImportedRow(date: Date(timeIntervalSince1970: 1_761_955_200 + Double(i * 86400 % 30)), payee: "Merchant \(i % 97)", amountCents: 100 + (i % 5000), financialID: "P-\(i)")
    }
    let start = Date()
    let n = store.commitImportedTransactions(rows, accountID: acct)
    let elapsed = Date().timeIntervalSince(start)
    XCTAssertEqual(n, 1000)
    XCTAssertLessThan(elapsed, 2.0, "1000-row commit took \(elapsed)s")
    // Dedupe recall ≥95%: re-classify the same 1000 rows.
    let decisions = ImportDedupe.classify(rows, existing: store.transactions)
    let dupes = decisions.filter {
      if case .duplicate = $0 { return true }
      return false
    }.count
    XCTAssertGreaterThanOrEqual(Double(dupes) / 1000.0, 0.95)
  }

  @MainActor
  func testMixedExactFuzzyThousandRowParseClassifyRecall() throws {
    // Modeled on #1's 1000-row test, through this file's `classify` (not
    // just exact-FID): statement 1 commits 800 unique rows as the ledger
    // history, statement 2 plants 200 dupes — 100 exact-fid replays + 100
    // fuzzy variants (same amount, ±3d, payee spelling differs, no fid so
    // only the fuzzy path can catch them). Budget: parse+classify <2s,
    // recall ≥0.95 overall and on the fuzzy subset.
    // (classify fuzzy-matches against the ledger, so the seeds must be
    // committed first — the realistic two-statement flow.)
    let store = try makeStore()
    let acct = store.addAccount(kind: .banking, nickname: "Checking", startingBalance: 0)!
    let day: TimeInterval = 86_400
    let base = Date(timeIntervalSince1970: 1_761_955_200)
    let df = DateFormatter()
    df.locale = Locale(identifier: "en_US_POSIX")
    df.timeZone = TimeZone(secondsFromGMT: 0)
    df.dateFormat = "yyyy-MM-dd"
    func csvDate(_ d: Date) -> String { df.string(from: d) }
    func dollars(_ cents: Int) -> String { String(format: "%.2f", Double(cents) / 100.0) }

    var seedLines = ["Date,Payee,Amount,FID"]
    for n in 0..<800 {
      let date = base.addingTimeInterval(Double(n % 60) * day)
      let cents = 100 + (n * 137) % 5000
      let payee = n % 3 == 0 ? "WHOLE FOODS #\(n % 17)" : "Merchant \(n % 41)"
      seedLines.append("\(csvDate(date)),\(payee),\(dollars(cents)),fid-\(n)")
    }
    let seedProfile = CSVProfile(dateColumn: 0, payeeColumn: 1, amountColumn: 2, fidColumn: 3)
    let seeds = CSVParser.parse(seedLines.joined(separator: "\n"), profile: seedProfile)
    XCTAssertEqual(seeds.count, 800)
    XCTAssertEqual(store.commitImportedTransactions(seeds, accountID: acct), 800)

    var dupeLines = ["Date,Payee,Amount,FID"]
    for n in 0..<100 {
      // Exact replay: same fid.
      let date = base.addingTimeInterval(Double(n % 60) * day)
      let cents = 100 + (n * 137) % 5000
      let payee = n % 3 == 0 ? "WHOLE FOODS #\(n % 17)" : "Merchant \(n % 41)"
      dupeLines.append("\(csvDate(date)),\(payee),\(dollars(cents)),fid-\(n)")
    }
    for n in 100..<200 {
      // Fuzzy variant: same amount, +3d, spelling differs, no fid.
      let date = base.addingTimeInterval(Double(n % 60) * day + 3 * day)
      let cents = 100 + (n * 137) % 5000
      let payee = n % 3 == 0 ? "whole  foods  \(n % 17)!!!" : "MERCHANT \(n % 41) store"
      dupeLines.append("\(csvDate(date)),\(payee),\(dollars(cents)),")
    }
    let start = Date()
    let dupes = CSVParser.parse(dupeLines.joined(separator: "\n"), profile: seedProfile)
    XCTAssertEqual(dupes.count, 200)
    let decisions = ImportDedupe.classify(dupes, existing: store.transactions)
    let elapsed = Date().timeIntervalSince(start)
    XCTAssertLessThan(elapsed, 2.0, "1000-row parse→classify took \(elapsed)s")

    func isDupe(_ d: ImportDecision) -> Bool {
      if case .duplicate = d { return true }
      return false
    }
    let caught = decisions.filter(isDupe).count
    XCTAssertGreaterThanOrEqual(Double(caught) / 200.0, 0.95, "overall recall \(caught)/200")
    let fuzzyCaught = decisions[100...].filter(isDupe).count
    XCTAssertGreaterThanOrEqual(Double(fuzzyCaught) / 100.0, 0.95, "fuzzy recall \(fuzzyCaught)/100")
  }

  @MainActor
  func testTrashedFIDStaysDuplicateUntilRestored() throws {
    // Soft-trash reserves the fid: re-import while trashed classifies
    // duplicate (restore path), not fresh (resurrection).
    let store = try makeStore()
    let acct = store.addAccount(kind: .banking, nickname: "Checking", startingBalance: 0)!
    let rows = [ImportedRow(date: Date(), payee: "Gone", amountCents: 500, financialID: "TRASH-1")]
    XCTAssertEqual(store.commitImportedTransactions(rows, accountID: acct), 1)
    let id = try XCTUnwrap(store.transactions.first(where: { ImportDedupe.fidTag(in: $0) == "TRASH-1" })?.id)
    store.trashTransaction(id: id)
    let whileTrashed = ImportDedupe.classify(rows, existing: store.transactions)
    if case .duplicate(_, let reason) = whileTrashed[0] {
      XCTAssertTrue(reason.lowercased().contains("trash"), "got: \(reason)")
    } else { XCTFail("trashed fid must stay duplicate, not resurrect as fresh") }
    store.restoreTransaction(id: id)
    let afterRestore = ImportDedupe.classify(rows, existing: store.transactions)
    if case .duplicate = afterRestore[0] {} else { XCTFail("restored live fid must stay duplicate") }
  }

  @MainActor
  func testExpungeRecordsDeletedFID() throws {    // P2 hygiene: stash the shared ledger, start clean, restore after.
    let key = "dd.deletedFIDs.default"
    let stash = UserDefaults.standard.stringArray(forKey: key)
    defer {
      if let stash { UserDefaults.standard.set(stash, forKey: key) }
      else { UserDefaults.standard.removeObject(forKey: key) }
    }
    UserDefaults.standard.removeObject(forKey: key)
    let store = try makeStore()
    let acct = store.addAccount(kind: .banking, nickname: "Checking", startingBalance: 0)!
    let rows = [ImportedRow(date: Date(), payee: "Gone", amountCents: 500, financialID: "GONE-9")]
    XCTAssertEqual(store.commitImportedTransactions(rows, accountID: acct), 1)
    let id = store.transactions.first(where: { ImportDedupe.fidTag(in: $0) == "GONE-9" })!.id
    XCTAssertEqual(store.trashTransactions(ids: [id]), 1)
    store.emptyTrash()
    // Recorded under the default household, scoped to this account;
    // re-import stays excluded…
    let closed = ImportDedupe.classify(
      rows, existing: store.transactions,
      deletedFIDs: DeletedFIDStore.load(forAccount: acct), allowReimportDeleted: false)
    if case .duplicate = closed[0] {} else { XCTFail("expunged fid must stay excluded") }
    // …unless the user opts in.
    let open = ImportDedupe.classify(
      rows, existing: store.transactions,
      deletedFIDs: DeletedFIDStore.load(forAccount: acct), allowReimportDeleted: true)
    if case .reimportable = open[0] {} else { XCTFail("opt-in must reimport") }
  }

  func testDeletedFIDIsScopedToItsAccount() throws {
    let key = "dd.deletedFIDs.default"
    let stash = UserDefaults.standard.stringArray(forKey: key)
    defer {
      if let stash { UserDefaults.standard.set(stash, forKey: key) }
      else { UserDefaults.standard.removeObject(forKey: key) }
    }
    UserDefaults.standard.removeObject(forKey: key)
    let cardA = UUID(), cardB = UUID()
    // A synthetic document fid expunged from card A…
    DeletedFIDStore.record(["stmt:2026-11-01:450:r1001"], accountID: cardA)
    // …blocks card A…
    XCTAssertTrue(
      DeletedFIDStore.load(forAccount: cardA).contains("stmt:2026-11-01:450:r1001"))
    // …but not the identically-shaped charge on card B (refs restart).
    XCTAssertFalse(
      DeletedFIDStore.load(forAccount: cardB).contains("stmt:2026-11-01:450:r1001"))
    // Legacy bare entries still apply everywhere.
    DeletedFIDStore.record(["LEGACY-1"])
    XCTAssertTrue(DeletedFIDStore.load(forAccount: cardB).contains("LEGACY-1"))
  }

  func testExportCSVShape() {
    let tx = BudgetTransaction(
      date: Date(timeIntervalSince1970: 1761955200), payee: "Acme, Inc.",
      amountCents: 1234, note: ImportDedupe.noteWithFID(memo: "widgets", fid: "F-9"))
    let csv = ImportExport.csv(transactions: [tx], accountNickname: "Checking")
    let lines = csv.components(separatedBy: "\n").filter { !$0.isEmpty }
    XCTAssertEqual(lines.count, 2)
    XCTAssertTrue(lines[0].hasPrefix("Date,Payee,Amount"))
    XCTAssertTrue(lines[1].contains("\"Acme, Inc.\""))
    XCTAssertTrue(lines[1].hasSuffix(",F-9"))
  }

  // MARK: - P0-2: signed rows survive commit → edit → sync → reload

  @MainActor
  func testNegativeIncomeCommitEditRemoteApplyRoundTrip() throws {
    let store = try makeStore()
    let acct = store.addAccount(kind: .banking, nickname: "Checking", startingBalance: 0)!
    let cal = Calendar(identifier: .gregorian)
    let day = cal.date(from: DateComponents(year: 2026, month: 11, day: 30))!
    let rows = [
      ImportedRow(date: day, payee: "Paycheck", amountCents: -250000, financialID: "PAY-1"),
      ImportedRow(date: day, payee: "Groceries", amountCents: 8210, financialID: "G-1"),
    ]
    XCTAssertEqual(store.commitImportedTransactions(rows, accountID: acct), 2)

    // Local edit of the income row (rename + amount fix) must apply.
    var income = try XCTUnwrap(store.transactions.first(where: { ImportDedupe.fidTag(in: $0) == "PAY-1" }))
    income.payee = "Paycheck ACME"
    income.amountCents = -260000
    store.updateTransaction(income)
    let edited = try XCTUnwrap(store.transactions.first(where: { $0.id == income.id }))
    XCTAssertEqual(edited.payee, "Paycheck ACME")
    XCTAssertEqual(edited.amountCents, -260000)

    // Snapshot reload: both signs survive disk.
    let reloaded = BudgetStore(
      monthKey: "2026-12", directory: store.directoryURL,
      outbox: OutboxStore(directory: store.directoryURL))
    XCTAssertEqual(reloaded.transactions.first(where: { $0.id == income.id })?.amountCents, -260000)
    XCTAssertEqual(reloaded.transactions.first(where: { ImportDedupe.fidTag(in: $0) == "G-1" })?.amountCents, 8210)

    // Remote apply on a peer (the old non-negative guard dropped this row):
    // the edited negative row materializes with its values.
    let peerDir = try makeTempDir()
    let peer = BudgetStore(
      monthKey: "2026-12", directory: peerDir, outbox: OutboxStore(directory: peerDir))
    let applied = try peer.applyRemoteBatch(
      [("2026-12", .transaction(edited))], monthKey: "2026-12")
    XCTAssertEqual(applied, 1)
    XCTAssertEqual(peer.transactions.first(where: { $0.id == income.id })?.amountCents, -260000)
    XCTAssertEqual(peer.transactions.first(where: { $0.id == income.id })?.payee, "Paycheck ACME")

    // Stale re-delivery still loses LWW.
    var stale = edited
    stale.payee = "Stale"
    stale.updatedAt = edited.updatedAt.addingTimeInterval(-10)
    XCTAssertEqual(
      try peer.applyRemoteBatch([("2026-12", .transaction(stale))], monthKey: "2026-12"), 0)
    XCTAssertEqual(peer.transactions.first(where: { $0.id == income.id })?.payee, "Paycheck ACME")
  }

  @MainActor
  func testNegativeIncomeBalanceAndSpentEffects() throws {
    let store = try makeStore()
    let acct = store.addAccount(kind: .banking, nickname: "Checking", startingBalance: 100000)!
    let group = try XCTUnwrap(store.addGroup(name: "Income"))
    let cat = try XCTUnwrap(store.addCategory(groupID: group, name: "Pay"))
    XCTAssertEqual(
      store.commitImportedTransactions(
        [ImportedRow(date: Date(), payee: "Paycheck", amountCents: -250000, financialID: "PAY-2")],
        accountID: acct), 1)
    // Inflow raises the derived balance (baseline 100000 + 250000).
    XCTAssertEqual(store.currentBalance(accountID: acct), 350000)
    // Categorizing the income fans out algebraically to the category.
    var tx = try XCTUnwrap(store.transactions.first(where: { ImportDedupe.fidTag(in: $0) == "PAY-2" }))
    tx.categoryID = cat
    store.updateTransaction(tx)
    let spent = store.month.groups.flatMap(\.categories).first(where: { $0.id == cat })?.spent
    XCTAssertEqual(spent, -250000)
    // …and the Income group stays out of the spending total.
    XCTAssertEqual(EnvelopeMath.totalSpent(store.month), 0)
  }

  @MainActor
  func testSplitLegsCommitIntoTheirOwnAccounts() throws {
    let store = try makeStore()
    let checking = store.addAccount(
      kind: .banking, subtype: .checking, nickname: "Checking",
      startingBalance: 100000)!
    let savings = store.addAccount(
      kind: .banking, subtype: .savings, nickname: "Savings",
      startingBalance: 0)!
    let checkingLeg = ImportedRow(
      date: Date(), payee: "Acme Robotics Inc", amountCents: -450000,
      memo: "Net pay · direct deposit to Checking ****1234",
      financialID: "paystub:2026-11-13:450000:acme robotics inc:checking1234",
      accountHint: "Checking ****1234", accountID: checking)
    let savingsLeg = ImportedRow(
      date: Date(), payee: "Acme Robotics Inc", amountCents: -150000,
      memo: "Net pay · direct deposit to Savings ****5678",
      financialID: "paystub:2026-11-13:150000:acme robotics inc:savings5678",
      accountHint: "Savings ****5678", accountID: savings)
    // The parameter account is Checking; the Savings leg must still
    // land in Savings via its own accountID.
    XCTAssertEqual(
      store.commitImportedTransactions([checkingLeg, savingsLeg], accountID: checking), 2)
    XCTAssertEqual(store.currentBalance(accountID: checking), 550000)
    XCTAssertEqual(store.currentBalance(accountID: savings), 150000)
    let checkingTx = try XCTUnwrap(
      store.transactions.first {
        ImportDedupe.fidTag(in: $0)
          == "paystub:2026-11-13:450000:acme robotics inc:checking1234"
      })
    XCTAssertEqual(checkingTx.accountID, checking)
    let savingsTx = try XCTUnwrap(
      store.transactions.first {
        ImportDedupe.fidTag(in: $0)
          == "paystub:2026-11-13:150000:acme robotics inc:savings5678"
      })
    XCTAssertEqual(savingsTx.accountID, savings)
  }

  @MainActor
  func testSplitLegUnknownAccountFallsBackToParameter() throws {
    let store = try makeStore()
    let checking = store.addAccount(
      kind: .banking, subtype: .checking, nickname: "Checking",
      startingBalance: 1000)!
    let stray = ImportedRow(
      date: Date(), payee: "Acme Robotics Inc", amountCents: -2000,
      financialID: "PAY-STRAY", accountHint: "Savings ****5678",
      accountID: UUID())
    XCTAssertEqual(store.commitImportedTransactions([stray], accountID: checking), 1)
    let tx = try XCTUnwrap(
      store.transactions.first { ImportDedupe.fidTag(in: $0) == "PAY-STRAY" })
    XCTAssertEqual(tx.accountID, checking)
    XCTAssertEqual(store.currentBalance(accountID: checking), 3000)
  }

  @MainActor
  func testResolveAccountByNickname() throws {
    let store = try makeStore()
    let main = store.addAccount(
      kind: .banking, subtype: .other, institutionName: "Acme Bank",
      nickname: "Main Checking")!
    _ = store.addAccount(
      kind: .banking, subtype: .savings, institutionName: "Acme Bank",
      nickname: "Rainy Day")!
    XCTAssertEqual(
      store.resolveAccount(forImportHint: "Main Checking ****1234"), main)
  }

  @MainActor
  func testResolveAccountByUniqueSubtype() throws {
    let store = try makeStore()
    let everyday = store.addAccount(
      kind: .banking, subtype: .checking, institutionName: "Other Bank",
      nickname: "Everyday")!
    let rainy = store.addAccount(
      kind: .banking, subtype: .savings, institutionName: "Other Bank",
      nickname: "Rainy Day")!
    XCTAssertEqual(
      store.resolveAccount(forImportHint: "Checking ****9999"), everyday)
    XCTAssertEqual(
      store.resolveAccount(forImportHint: "Savings ****8888"), rainy)
  }

  @MainActor
  func testResolveAccountAmbiguousSubtypeIsNil() throws {
    let store = try makeStore()
    _ = store.addAccount(
      kind: .banking, subtype: .checking, nickname: "Alpha")!
    _ = store.addAccount(
      kind: .banking, subtype: .checking, nickname: "Beta")!
    XCTAssertNil(store.resolveAccount(forImportHint: "Checking ****1234"))
  }

  @MainActor
  func testResolveAccountByInstitution() throws {
    let store = try makeStore()
    let everyday = store.addAccount(
      kind: .banking, subtype: .other, institutionName: "Acme Bank",
      nickname: "Everyday")!
    _ = store.addAccount(
      kind: .banking, subtype: .other, institutionName: "Other Bank",
      nickname: "Spare")!
    XCTAssertEqual(
      store.resolveAccount(forImportHint: "Acme Bank ****1234"), everyday)
  }

  @MainActor
  func testResolveAccountNoMatchAndBlankAreNil() throws {
    let store = try makeStore()
    _ = store.addAccount(
      kind: .banking, subtype: .other, institutionName: "Acme Bank",
      nickname: "Everyday")!
    XCTAssertNil(store.resolveAccount(forImportHint: "Brokerage ****1234"))
    XCTAssertNil(store.resolveAccount(forImportHint: nil))
    XCTAssertNil(store.resolveAccount(forImportHint: "   "))
    XCTAssertNil(store.resolveAccount(forImportHint: "****1234"))
  }

  @MainActor
  func testResolveAccountNicknamePhraseBeatsSubstringTrap() throws {
    // A checking account nicknamed "Savings goal" must not steal a
    // "Savings" hint by substring — the savings-subtype account wins.
    let store = try makeStore()
    _ = store.addAccount(
      kind: .banking, subtype: .checking, nickname: "Savings goal")!
    let rainy = store.addAccount(
      kind: .banking, subtype: .savings, nickname: "Rainy Day")!
    XCTAssertEqual(
      store.resolveAccount(forImportHint: "Savings ****5678"), rainy)
  }

  @MainActor
  func testResolveAccountAmbiguousNicknameFallsThroughToSubtype() throws {
    // Both nicknames phrase-match "Checking bills"; the nickname tier
    // is ambiguous, so the subtype tier decides instead of nil.
    let store = try makeStore()
    let everyday = store.addAccount(
      kind: .banking, subtype: .checking, nickname: "Checking")!
    _ = store.addAccount(
      kind: .banking, subtype: .savings, nickname: "Checking — bills")!
    XCTAssertEqual(
      store.resolveAccount(forImportHint: "Checking bills ****1234"), everyday)
  }

  func testAllAccountFIDsCollectsLiveAndTrashedAndStripsScoping() {
    let acctA = UUID()
    let acctB = UUID()
    let live = BudgetTransaction(
      payee: "Acme", amountCents: -4500,
      note: "Net pay ⟦fid:PAY-LIVE⟧", accountID: acctA)
    var trashed = BudgetTransaction(
      payee: "Acme", amountCents: -1500,
      note: "Net pay ⟦fid:PAY-TRASH⟧", accountID: acctB)
    trashed.deletedAt = Date()
    let plain = BudgetTransaction(payee: "Shop", amountCents: 500, accountID: acctB)
    let (liveSet, deletedSet) = ImportDedupe.allAccountFIDs(
      in: [live, trashed, plain],
      deletedRaw: ["\(acctA.uuidString)|PAY-OLD", "PAY-BARE", "not-a-uuid|PAY-KEPT"])
    XCTAssertEqual(liveSet, ["PAY-LIVE", "PAY-TRASH"])
    XCTAssertEqual(deletedSet, ["PAY-OLD", "PAY-BARE", "not-a-uuid|PAY-KEPT"])
  }

  @MainActor
  func testNegativeParentSplitsSignConsistent() throws {
    let store = try makeStore()
    let acct = store.addAccount(kind: .banking, nickname: "Checking", startingBalance: 0)!
    XCTAssertEqual(
      store.commitImportedTransactions(
        [ImportedRow(date: Date(), payee: "Refund", amountCents: -1000, financialID: "R-1")],
        accountID: acct), 1)
    let id = try XCTUnwrap(store.transactions.first(where: { ImportDedupe.fidTag(in: $0) == "R-1" })!.id)
    // Non-positive children summing to a negative parent: valid.
    XCTAssertTrue(store.setTransactionSplits(
      id: id, splits: [TransactionSplit(amountCents: -600), TransactionSplit(amountCents: -400)]))
    // Mixed-sign child under a negative parent: refused, row untouched.
    XCTAssertFalse(store.setTransactionSplits(
      id: id, splits: [TransactionSplit(amountCents: -1200), TransactionSplit(amountCents: 200)]))
    XCTAssertEqual(store.transactions.first(where: { $0.id == id })?.splits?.count, 2)
  }

  // MARK: - P1/P2 parser fixes

  func testPlaceholderFIDsNormalizeToNil() {
    for ph in ["NOTPROVIDED", "notprovided", "N/A", "n/a", "NA", "none", "UNKNOWN", "  ", "-", "--", "0", ""] {
      XCTAssertNil(
        ImportedRow(date: Date(), payee: "x", amountCents: 1, financialID: ph).financialID, ph)
    }
    XCTAssertEqual(
      ImportedRow(date: Date(), payee: "x", amountCents: 1, financialID: " F-1 ").financialID, "F-1")
  }

  func testQIFClearedLineNeverBecomesFID() {
    let rows = QIFParser.parse("!Type:Bank\nD11/01/2026\nT-42.17\nPTrader Joes\nC*\n^\n")
    XCTAssertEqual(rows.count, 1)
    XCTAssertNil(rows[0].financialID)
  }

  func testQIFTwoDigitYear() {
    let rows = QIFParser.parse("!Type:Bank\nD11/02/26\nT10.00\nPTest\n^\n")
    XCTAssertEqual(rows.count, 1)
    let comps = Calendar(identifier: .gregorian).dateComponents(
      [.year, .month, .day], from: rows[0].date)
    XCTAssertEqual(comps.year, 2026)
    XCTAssertEqual(comps.month, 11)
    XCTAssertEqual(comps.day, 2)
  }

  func testOFXSignKeysOffTRNTYPE() {
    let text = """
      <OFX><BANKMSGSRSV1><STMTTRNRS><STMTRS><BANKTRANLIST>
      <STMTTRN><TRNTYPE>DEBIT<DTPOSTED>20261101<MEMO>A<NAME>A<TRNAMT>12.00<FITID>1</STMTTRN>
      <STMTTRN><TRNTYPE>CREDIT<DTPOSTED>20261101<MEMO>B<NAME>B<TRNAMT>-34.00<FITID>2</STMTTRN>
      <STMTTRN><TRNTYPE>XFER<DTPOSTED>20261101<MEMO>C<NAME>C<TRNAMT>-56.00<FITID>3</STMTTRN>
      </BANKTRANLIST></STMTRS></STMTTRNRS></BANKMSGSRSV1></OFX>
      """
    let rows = OFXParser.parse(text)
    XCTAssertEqual(rows.map(\.amountCents), [1200, -3400, 5600])
  }

  func testUndatedOFXAndCAMTRowsAreSkipped() {
    // Undated rows carry no statement day: skipped, never stamped as today
    // (same leniency as CSV badDate).
    let ofx = """
      <OFX><BANKMSGSRSV1><STMTTRNRS><STMTRS><BANKTRANLIST>
      <STMTTRN><TRNTYPE>DEBIT<MEMO>A<NAME>A<TRNAMT>12.00<FITID>1</STMTTRN>
      </BANKTRANLIST></STMTRS></STMTTRNRS></BANKMSGSRSV1></OFX>
      """
    XCTAssertTrue(OFXParser.parse(ofx).isEmpty)
    let camt = """
      <?xml version="1.0"?><Document><BkToCstmrStmt><Stmt><Ntry>
      <Amt Ccy="EUR">42.17</Amt><CdtDbtInd>DBIT</CdtDbtInd>
      <AddtlNtryInf>No date here</AddtlNtryInf>
      <AcctSvcrRef>REF-X</AcctSvcrRef></Ntry>
      </Stmt></BkToCstmrStmt></Document>
      """
    XCTAssertTrue(CAMTParser.parse(camt).isEmpty)
  }

  func testMoneyCellDecimalComma() {    XCTAssertEqual(CSVParser.moneyCell("1.234,56"), 123456)
    XCTAssertEqual(CSVParser.moneyCell("1234,56"), 123456)
    XCTAssertEqual(CSVParser.moneyCell("1,234"), 123400) // US thousands preserved
    XCTAssertEqual(CSVParser.moneyCell("1,234.56"), 123456)
    XCTAssertEqual(CSVParser.moneyCell("1'234.56"), 123456)
    XCTAssertEqual(CSVParser.moneyCell("-2.500,00"), -250000)
    XCTAssertEqual(CSVParser.moneyCell("(1.234,56)"), -123456)
    XCTAssertNil(CSVParser.moneyCell("1,2,3,4"))
  }

  func testCSVEmbeddedNewlineInQuotedMemo() {
    let text = "Date,Payee,Amount,Note\n2026-12-01,Shop,10.00,\"line one\nline two\"\n2026-12-02,Other,5.00,plain\n"
    let profile = CSVProfile(dateColumn: 0, payeeColumn: 1, amountColumn: 2, noteColumn: 3)
    let rows = CSVParser.parse(text, profile: profile)
    XCTAssertEqual(rows.count, 2)
    XCTAssertEqual(rows[0].memo, "line one\nline two")
    XCTAssertEqual(rows[1].memo, "plain")
  }

  func testMemoWithoutFIDParsesTag() {
    XCTAssertEqual(ImportDedupe.memoWithoutFID("coffee ⟦fid:F-1⟧"), "coffee")
    XCTAssertEqual(ImportDedupe.memoWithoutFID("⟦fid:F-1⟧"), "")
    XCTAssertEqual(ImportDedupe.memoWithoutFID("a ⟦fid:F-1⟧ b"), "a b")
    XCTAssertEqual(ImportDedupe.memoWithoutFID("plain"), "plain")
    XCTAssertEqual(ImportDedupe.memoWithoutFID("unterminated ⟦fid:F-1"), "unterminated ⟦fid:F-1")
  }
}
