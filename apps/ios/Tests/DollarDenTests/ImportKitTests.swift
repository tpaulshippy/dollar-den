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

  func testCSVProfileRoundTripsPerAccount() {
    let id = UUID()
    let profile = CSVProfile(delimiter: ";", dateColumn: 2, payeeColumn: 0, amountColumn: 4, dateFormat: "dd.MM.yyyy", flipSigns: true)
    profile.save(accountID: id)
    XCTAssertEqual(CSVProfile.load(accountID: id), profile)
    XCTAssertNil(CSVProfile.load(accountID: UUID()))
  }

  // MARK: - QIF / OFX / CAMT

  func testQIFParse() {
    let text = "!Type:Bank\nD11/01/2026\nT-42.17\nPTrader Joes\nMGroceries\n^\nD11/02/26\nT25.00\nPShell\n^\n"
    let rows = QIFParser.parse(text)
    XCTAssertEqual(rows.count, 2)
    XCTAssertEqual(rows[0].amountCents, -4217)
    XCTAssertEqual(rows[0].payee, "Trader Joes")
    XCTAssertEqual(rows[1].amountCents, 2500)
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
    ]
    let decisions = ImportDedupe.classify(rows, existing: store.transactions)
    XCTAssertEqual(decisions.count, 3)
    if case .duplicate = decisions[0] {} else { XCTFail("fid dup should classify duplicate") }
    if case .duplicate = decisions[1] {} else { XCTFail("fuzzy dup should classify duplicate") }
    if case .fresh = decisions[2] {} else { XCTFail("new row should be fresh") }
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
  func testExpungeRecordsDeletedFID() throws {
    let store = try makeStore()
    let acct = store.addAccount(kind: .banking, nickname: "Checking", startingBalance: 0)!
    let rows = [ImportedRow(date: Date(), payee: "Gone", amountCents: 500, financialID: "GONE-9")]
    XCTAssertEqual(store.commitImportedTransactions(rows, accountID: acct), 1)
    let id = store.transactions.first(where: { ImportDedupe.fidTag(in: $0) == "GONE-9" })!.id
    XCTAssertEqual(store.trashTransactions(ids: [id]), 1)
    store.emptyTrash()
    // Recorded under the default household; re-import stays excluded…
    let closed = ImportDedupe.classify(
      rows, existing: store.transactions,
      deletedFIDs: DeletedFIDStore.load(), allowReimportDeleted: false)
    if case .duplicate = closed[0] {} else { XCTFail("expunged fid must stay excluded") }
    // …unless the user opts in.
    let open = ImportDedupe.classify(
      rows, existing: store.transactions,
      deletedFIDs: DeletedFIDStore.load(), allowReimportDeleted: true)
    if case .reimportable = open[0] {} else { XCTFail("opt-in must reimport") }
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
}
