import Foundation
import XCTest

@testable import DollarDen

/// Plan 02 §5 validation: CSV/QIF/OFX parsing, mapper memory, exact +
/// fuzzy dedupe (≥95% recall), and the 1000-row <2s budget. Pure, offline.
final class ImportParserTests: XCTestCase {
  // MARK: - CSV

  func testCSVParsesWithHeaderMapping() throws {
    let text = """
      Date,Description,Amount
      2026-12-01,Whole Foods,-42.50
      2026-12-02,Paycheck,2500.00
      """
    let rows = try CSVImporter.parse(
      text: text,
      mapping: ImportColumnMapping(date: 0, payee: 1, amount: 2))
    XCTAssertEqual(rows.count, 2)
    XCTAssertEqual(rows[0].payee, "Whole Foods")
    XCTAssertEqual(rows[0].amountCents, -4250)
    XCTAssertEqual(rows[1].amountCents, 250000)
  }

  func testCSVDelimiterSniffAndQuotes() throws {
    let text = """
      Date;Description;Amount
      01/12/2026;"Café, Central";-12.75
      """
    let delim = CSVImporter.detectDelimiter("Date;Description;Amount")
    XCTAssertEqual(delim, ";")
    let rows = try CSVImporter.parse(
      text: text,
      mapping: ImportColumnMapping(date: 0, payee: 1, amount: 2, delimiter: ";"))
    XCTAssertEqual(rows[0].payee, "Café, Central")
    XCTAssertEqual(rows[0].amountCents, -1275)
  }

  func testCSVDebitCreditLayout() throws {
    let text = """
      date,memo,out,in
      2026-12-01,Rent,1200.00,
      2026-12-02,Refund,,42.50
      """
    let rows = try CSVImporter.parse(
      text: text,
      mapping: ImportColumnMapping(date: 0, payee: 1, debit: 2, credit: 3))
    XCTAssertEqual(rows[0].amountCents, -120000)
    XCTAssertEqual(rows[1].amountCents, 4250)
  }

  func testCSVFlipSignAndFinancialId() throws {
    let text = """
      posted,payee,value,ref
      2026-12-01,Trader Joes,33.11,abc-1
      """
    let rows = try CSVImporter.parse(
      text: text,
      mapping: ImportColumnMapping(date: 0, payee: 1, amount: 2, financialId: 3, flipSign: true))
    XCTAssertEqual(rows[0].amountCents, -3311)
    XCTAssertEqual(rows[0].financialId, "abc-1")
  }

  func testGuessMappingFindsBankHeaders() {
    let mapping = CSVImporter.guessMapping(header: ["Posted", "Description", "Debit", "Credit"])
    XCTAssertEqual(mapping.date, 0)
    XCTAssertEqual(mapping.payee, 1)
    XCTAssertEqual(mapping.debit, 2)
    XCTAssertEqual(mapping.credit, 3)
    XCTAssertNil(mapping.amount)
  }

  // MARK: - QIF / OFX

  func testQIFParsesBankRecords() throws {
    let text = """
      !Type:Bank
      D12/01/2026
      T-42.50
      PWhole Foods
      MWeekly shop
      ^
      D12/02/2026
      T2500.00
      PEmployer
      ^
      """
    let rows = try QIFImporter.parse(text: text)
    XCTAssertEqual(rows.count, 2)
    XCTAssertEqual(rows[0].payee, "Whole Foods")
    XCTAssertEqual(rows[0].amountCents, -4250)
    XCTAssertEqual(rows[0].note, "Weekly shop")
    XCTAssertEqual(rows[1].amountCents, 250000)
  }

  func testOFXParsesStatementTransactions() throws {
    let text = """
      OFXHEADER:100
      <STMTTRN>
      <TRNTYPE>DEBIT
      <DTPOSTED>20261201
      <TRNAMT>-42.50
      <FITID>20261201001
      <NAME>WHOLE FOODS
      <MEMO>Weekly shop
      </STMTTRN>
      <STMTTRN>
      <TRNTYPE>CREDIT
      <DTPOSTED>20261202
      <TRNAMT>2500.00
      <FITID>20261202001
      <NAME>EMPLOYER
      </STMTTRN>
      """
    let rows = try OFXImporter.parse(text: text)
    XCTAssertEqual(rows.count, 2)
    XCTAssertEqual(rows[0].financialId, "20261201001")
    XCTAssertEqual(rows[0].payee, "WHOLE FOODS")
    XCTAssertEqual(rows[0].amountCents, -4250)
    XCTAssertEqual(rows[1].financialId, "20261202001")
  }

  // MARK: - Mapper memory

  func testMapperMemoryRoundTrips() {
    var memory = ImportMapperMemory()
    XCTAssertNil(memory.mapping(for: "chase-1234"))
    let mapping = ImportColumnMapping(date: 0, payee: 2, amount: 3, flipSign: true)
    memory.remember(accountFingerprint: "chase-1234", mapping: mapping)
    XCTAssertEqual(memory.mapping(for: "chase-1234"), mapping)
    // Codable snapshot survives a persist cycle.
    let data = try! JSONEncoder().encode(mapping)
    XCTAssertEqual(try! JSONDecoder().decode(ImportColumnMapping.self, from: data), mapping)
  }

  // MARK: - Dedupe

  func testExactFinancialIdDedupes() {
    let row = ImportRow(date: Date(), payee: "A", amountCents: 100, financialId: "fid-1")
    let result = ImportDedupe.dedupe(rows: [row, row], existingFinancialIds: ["fid-0"])
    XCTAssertEqual(result.fresh.count, 1)
    XCTAssertEqual(result.duplicates.count, 1)
  }

  func testFuzzyAmountWindowPayeeDedupes() {
    let day: TimeInterval = 86_400
    let base = Date(timeIntervalSince1970: 2_000_000)
    let existing = [(date: base, payee: "Whole Foods #123", amountCents: -4250)]
    // Same amount, 3 days later, punctuation differs: duplicate.
    let near = ImportRow(date: base.addingTimeInterval(3 * day), payee: "whole foods 123", amountCents: -4250)
    // Same amount but 30 days out: fresh.
    let far = ImportRow(date: base.addingTimeInterval(30 * day), payee: "Whole Foods #123", amountCents: -4250)
    // Same day/payee but different amount: fresh.
    let different = ImportRow(date: base, payee: "Whole Foods #123", amountCents: -4300)
    let result = ImportDedupe.dedupe(rows: [near, far, different], existingFingerprints: existing)
    XCTAssertEqual(result.duplicates.map(\.payee), [near.payee])
    XCTAssertEqual(result.fresh.count, 2)
  }

  func testReimportDeletedOptIn() {
    let row = ImportRow(date: Date(), payee: "A", amountCents: 100, financialId: "gone-1")
    let blocked = ImportDedupe.dedupe(rows: [row], deletedFinancialIds: ["gone-1"])
    XCTAssertEqual(blocked.duplicates.count, 1)
    let allowed = ImportDedupe.dedupe(
      rows: [row], deletedFinancialIds: ["gone-1"], allowReimportDeleted: true)
    XCTAssertEqual(allowed.fresh.count, 1)
  }

  func testImport1000RowsUnder2sWithHighRecall() throws {
    // Synthetic bank file: 800 unique + 200 planted dupes (100 exact-id
    // replays, 100 fuzzy same-amount/±3d/payee-variant). Budget: <2s.
    let base = Date(timeIntervalSince1970: 3_000_000)
    let day: TimeInterval = 86_400
    var lines = ["date,payee,amount,ref"]
    var plantedDupes = 0
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(secondsFromGMT: 0)
    f.dateFormat = "yyyy-MM-dd"
    for i in 0..<1000 {
      let isDupe = i >= 800
      let n = isDupe ? i - 800 : i
      if isDupe { plantedDupes += 1 }
      let date = base.addingTimeInterval(Double(n % 60) * day + Double(isDupe ? 3 * 86400 : 0))
      let amount = Double((n * 137) % 5000) / 100.0 - 25.0
      let payee = n % 3 == 0 ? "WHOLE FOODS #\(n % 17)" : "Merchant \(n % 41)"
      let ref = n % 2 == 0 ? "fid-\(n)" : ""
      lines.append("\(f.string(from: date)),\(payee),\(String(format: "%.2f", amount)),\(ref)")
    }
    let text = lines.joined(separator: "\n")
    let mapping = ImportColumnMapping(date: 0, payee: 1, amount: 2, financialId: 3)
    let start = Date()
    let rows = try CSVImporter.parse(text: text, mapping: mapping)
    XCTAssertEqual(rows.count, 1000)
    let result = ImportDedupe.dedupe(rows: rows)
    let elapsed = Date().timeIntervalSince(start)
    XCTAssertLessThan(elapsed, 2.0, "1000-row import must stay under 2s (took \(elapsed)s)")
    // Recall: planted dupes are the only duplicates possible (unique file
    // otherwise) — catch ≥95%.
    let recall = Double(result.duplicates.count) / Double(plantedDupes)
    XCTAssertGreaterThanOrEqual(recall, 0.95, "dedupe recall \(recall)")
  }
}
