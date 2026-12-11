import Foundation
import XCTest

@testable import DollarDen

/// PDF/screenshot import: layout-text parsing, reconciliation, paystubs,
/// card-app activity lists, and dedupe ids. Fixtures are synthetic copies of
/// the real layouts (same geometry, invented merchants and amounts).
final class StatementKitTests: XCTestCase {
  private func day(_ y: Int, _ m: Int, _ d: Int) -> Date {
    Calendar.current.date(from: DateComponents(year: y, month: m, day: d))!
  }

  private func ymd(_ date: Date) -> (Int, Int, Int) {
    let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
    return (c.year!, c.month!, c.day!)
  }

  // MARK: - Fixtures

  /// Mirrors a two-column page-1 summary over a `Post/Trans/Ref#/Desc/Amount`
  /// table with a payments section (total only), fees, purchases, credits.
  private let statementLines = [
    "November 2026 Statement   10/15/2026 - 11/13/2026   Page 1 of 5",
    "Account ending in: 0000",
    "New Balance $534.56   Activity Summary",
    "Minimum Payment Due $25.00   Previous Balance + $1,000.00",
    "Payment Due Date 12/10/2026   Payments - $500.00 CR",
    "Other Credits - $10.00 CR",
    "Purchases + $44.56",
    "New Balance = $534.56",
    "Transactions",
    "Account Payments and Credits",
    "TOTAL THIS PERIOD $500.00 CR",
    "Account Fees",
    "TOTAL FEES THIS PERIOD $0.00",
    "ACME CARD: Purchases and Other Debits",
    "Post   Trans",
    "Date   Date Ref # Transaction Description   Amount",
    "10/15 10/13 1001 COFFEE SHOP MAIN ST   $4.50",
    "10/16 10/15 1002 BOOK STORE   $25.00",
    "11/01 10/31 1003 ONLINE SVC   $15.06",
    "TOTAL THIS PERIOD $44.56",
    "ACME CARD: Other Credits",
    "11/02 11/01 1004 STORE RETURN   $10.00CR",
    "MERCHANDISE/SERVICE RETURN",
    "TOTAL THIS PERIOD $10.00CR",
  ]

  /// Rippling-style stub: labels mid-line, values on the following line.
  private let paystubLines = [
    "EARNINGS STATEMENT",
    "EMPLOYER:   ADVICE OF DEPOSIT",
    "Acme Robotics Inc",
    "(Legal Address)   PAY PERIOD:",
    "1 Main St   11/1/2026 - 11/15/2026",
    "Suite 200",
    "(Work Address)   PAY DATE:",
    "2 Elm St   11/13/2026",
    "GROSS PAY:",
    "$8,000.00",
    "PAID TO:",
    "Jane Doe   NET PAY:",
    "2 Elm St   $6,000.00",
    "Net Pay $6,000.00 $100,000.00",
  ]

  /// Vision output for a card-app activity screenshot, chevrons and all.
  private let activityLines = [
    "• Carrier    (VPN)    9:22 PM    • 58%",
    "Activity",
    "All transactions",
    "Corner Market    $8.12",
    "Riverton, OR    +32pts",
    "November 29",
    "Corner Market    $64.00 >",
    "Riverton, OR    +311 pts",
    "November 29",
    "Payment    +$1,250.00 >",
    "November 13",
  ]

  private func parseStatement() -> DocumentImportResult {
    DocumentImporter.parse(DocumentText(pages: [LayoutPage(lines: statementLines)]))
  }

  // MARK: - Statement rows

  func testStatementParsesRowsSignsAndDates() {
    let result = parseStatement()
    XCTAssertEqual(result.kind, .statement)
    XCTAssertEqual(result.rows.count, 4)

    XCTAssertEqual(result.rows[0].payee, "COFFEE SHOP MAIN ST")
    XCTAssertEqual(result.rows[0].amountCents, 450)
    XCTAssertEqual(ymd(result.rows[0].date).0, 2026)
    XCTAssertEqual(ymd(result.rows[0].date).1, 10)
    XCTAssertEqual(ymd(result.rows[0].date).2, 15)
    XCTAssertEqual(result.rows[0].memo, "Ref 1001")

    XCTAssertEqual(result.rows[2].amountCents, 1506)  // 11/01, still 2026
    XCTAssertEqual(ymd(result.rows[2].date).1, 11)

    // CR suffix = money in (negative), matches ImportedRow's convention.
    XCTAssertEqual(result.rows[3].amountCents, -1000)
    XCTAssertEqual(result.rows[3].payee, "STORE RETURN")
  }

  func testContinuationLineBecomesMemo() {
    let result = parseStatement()
    XCTAssertTrue(result.rows[3].memo.contains("MERCHANDISE/SERVICE RETURN"))
    XCTAssertTrue(result.rows[3].memo.contains("Ref 1004"))
  }

  func testChromeNeverBecomesRows() {
    let result = parseStatement()
    let payees = result.rows.map { $0.payee.uppercased() }
    XCTAssertFalse(payees.contains { $0.contains("POST") || $0.contains("TRANSACTION") })
    XCTAssertFalse(payees.contains { $0.contains("PAGE") })
    // Amounts always carry two decimals; nothing token-like sneaks in.
    XCTAssertTrue(result.rows.allSatisfy { $0.amountCents != 0 })
  }

  // MARK: - Reconciliation

  func testSectionTotalsReconcile() {
    let result = parseStatement()
    let byLabel = Dictionary(uniqueKeysWithValues: result.checks.map { ($0.label, $0) })

    XCTAssertEqual(byLabel["Purchases and Other Debits total"]?.printedCents, 4456)
    XCTAssertEqual(byLabel["Purchases and Other Debits total"]?.parsedCents, 4456)
    XCTAssertEqual(byLabel["Purchases and Other Debits total"]?.matches, true)

    XCTAssertEqual(byLabel["Other Credits total"]?.printedCents, -1000)
    XCTAssertEqual(byLabel["Other Credits total"]?.matches, true)
  }

  func testHeaderMathCrossCheck() {
    let result = parseStatement()
    XCTAssertEqual(result.header.newBalanceCents, 53456)
    XCTAssertEqual(result.header.previousBalanceCents, 100000)
    XCTAssertEqual(result.header.purchasesCents, 4456)
    XCTAssertEqual(result.header.paymentsCents, -50000)
    XCTAssertEqual(result.header.creditsCents, -1000)
    XCTAssertEqual(result.header.computedBalanceCents, 53456)
    XCTAssertEqual(result.checks.first?.label, "Statement math (previous + purchases − payments − credits)")
    XCTAssertEqual(result.checks.first?.matches, true)
    XCTAssertFalse(result.hasMismatch)
  }

  func testUnitemizedPaymentsProduceNoteNotMismatch() {
    let result = parseStatement()
    XCTAssertTrue(result.notes.contains { $0.contains("not itemized") })
    // A section with rows would be a check; the payments section has none.
    XCTAssertFalse(result.checks.contains { $0.label.contains("Payments") })
  }

  func testMismatchIsSurfacedNotHidden() {
    var lines = statementLines
    // Corrupt one amount so purchases no longer sum to the printed total.
    lines[16] = "10/15 10/13 1001 COFFEE SHOP MAIN ST   $9.50"
    let result = DocumentImporter.parse(DocumentText(pages: [LayoutPage(lines: lines)]))
    XCTAssertTrue(result.hasMismatch)
    let check = result.checks.first { $0.label == "Purchases and Other Debits total" }
    XCTAssertEqual(check?.parsedCents, 4956)
    XCTAssertEqual(check?.printedCents, 4456)
  }

  // MARK: - Year inference

  func testYearRolloverInsideStatementWindow() {
    let period = StatementPeriod(open: day(2025, 12, 15), close: day(2026, 1, 13))
    XCTAssertEqual(ymd(period.resolve(month: 12, day: 28, year: nil)!).0, 2025)
    XCTAssertEqual(ymd(period.resolve(month: 1, day: 5, year: nil)!).0, 2026)
  }

  func testExplicitYearWins() {
    let period = StatementPeriod(open: day(2025, 12, 15), close: day(2026, 1, 13))
    XCTAssertEqual(ymd(period.resolve(month: 12, day: 28, year: 2024)!).0, 2024)
  }

  func testNoPrintedWindowNeverResolvesToAFutureDay() {
    // A December statement imported in January must not stamp next December.
    let period = StatementPeriod()
    let resolved = period.resolve(month: 12, day: 31, year: nil)
    XCTAssertNotNil(resolved)
    XCTAssertLessThanOrEqual(resolved!, Date().addingTimeInterval(86_400))
  }

  // MARK: - Paystub

  func testPaystubBecomesOneIncomeRow() {
    let result = DocumentImporter.parse(DocumentText(pages: [LayoutPage(lines: paystubLines)]))
    XCTAssertEqual(result.kind, .paystub)
    XCTAssertEqual(result.rows.count, 1)
    let row = result.rows[0]
    XCTAssertEqual(row.payee, "Acme Robotics Inc")
    XCTAssertEqual(row.amountCents, -600_000)  // net pay is income
    XCTAssertEqual(ymd(row.date).0, 2026)
    XCTAssertEqual(ymd(row.date).1, 11)
    XCTAssertEqual(ymd(row.date).2, 13)
    XCTAssertTrue(row.memo.contains("Net pay"))
    XCTAssertTrue(row.memo.contains("11/1/2026 - 11/15/2026"))
    XCTAssertTrue(row.memo.contains("gross $8,000.00"))
    XCTAssertEqual(row.financialID, "paystub:2026-11-13:600000:acme robotics inc")
  }

  func testPaystubSanityCheck() {
    let result = DocumentImporter.parse(DocumentText(pages: [LayoutPage(lines: paystubLines)]))
    XCTAssertEqual(result.checks.count, 1)
    XCTAssertEqual(result.checks[0].matches, true)
  }

  func testPaystubNeverLeaksSensitiveLines() {
    var lines = paystubLines
    lines.append("SSN: ...0201")
    let result = DocumentImporter.parse(DocumentText(pages: [LayoutPage(lines: lines)]))
    XCTAssertFalse(result.rows[0].payee.contains("0201"))
    XCTAssertFalse(result.rows[0].memo.contains("0201"))
  }

  private func splitPaystub(_ distribution: [String]) -> DocumentImportResult {
    DocumentImporter.parse(
      DocumentText(pages: [LayoutPage(lines: paystubLines + distribution)]))
  }

  func testPaystubSameLineDistributionSplitsIntoLegs() {
    let result = splitPaystub([
      "DIRECT DEPOSIT",
      "Checking ****1234  $4,500.00",
      "Savings ****5678  $1,500.00",
    ])
    XCTAssertEqual(result.kind, .paystub)
    XCTAssertEqual(result.rows.count, 2)
    XCTAssertEqual(result.rows.map(\.amountCents), [-450_000, -150_000])
    XCTAssertEqual(result.rows.map(\.accountHint), ["Checking ****1234", "Savings ****5678"])
    XCTAssertEqual(
      result.rows[0].financialID,
      "paystub:2026-11-13:450000:acme robotics inc:checking1234")
    XCTAssertEqual(
      result.rows[1].financialID,
      "paystub:2026-11-13:150000:acme robotics inc:savings5678")
    XCTAssertNotEqual(result.rows[0].financialID, result.rows[1].financialID)
    XCTAssertTrue(result.rows[0].memo.contains("direct deposit to Checking ****1234"))
    XCTAssertTrue(result.rows[1].memo.contains("direct deposit to Savings ****5678"))
    let dist = result.checks.first { $0.label == "Deposits add up to net pay" }
    XCTAssertEqual(dist?.printedCents, 600_000)
    XCTAssertEqual(dist?.parsedCents, 600_000)
    XCTAssertEqual(dist?.matches, true)
    XCTAssertTrue(result.checks.contains { $0.label == "Net pay is not more than gross pay" })
    XCTAssertTrue(result.notes.contains { $0.contains("splits net pay across 2 deposits") })
    XCTAssertTrue(result.notes.contains { $0.contains("each deposit amount") })
  }

  func testPaystubLabelThenAmountDistributionSplitsIntoLegs() {
    let result = splitPaystub([
      "DIRECT DEPOSIT",
      "Checking ****1234",
      "$4,500.00",
      "Savings ****5678",
      "$1,500.00",
    ])
    XCTAssertEqual(result.rows.count, 2)
    XCTAssertEqual(result.rows.map(\.amountCents), [-450_000, -150_000])
    XCTAssertEqual(result.rows.map(\.accountHint), ["Checking ****1234", "Savings ****5678"])
  }

  func testPaystubRepeatedPrefixDistributionSplitsIntoLegs() {
    let result = splitPaystub([
      "DIRECT DEPOSIT - CHECKING ****1234 $4,500.00",
      "DIRECT DEPOSIT - SAVINGS ****5678 $1,500.00",
    ])
    XCTAssertEqual(result.rows.count, 2)
    XCTAssertEqual(result.rows.map(\.amountCents), [-450_000, -150_000])
    XCTAssertEqual(result.rows.map(\.accountHint), ["CHECKING ****1234", "SAVINGS ****5678"])
  }

  func testPaystubFullAccountNumberIsMaskedInHintMemoAndFID() {
    let full = "123456789012"
    let result = splitPaystub([
      "DIRECT DEPOSIT",
      "Checking \(full)  $4,500.00",
      "Savings ****5678  $1,500.00",
    ])
    XCTAssertEqual(result.rows.count, 2)
    let leg = result.rows[0]
    XCTAssertEqual(leg.accountHint, "Checking ****9012")
    XCTAssertTrue(leg.memo.contains("****9012"))
    XCTAssertTrue(leg.financialID?.contains("9012") ?? false)
    for row in result.rows {
      XCTAssertFalse(row.accountHint?.contains(full) ?? false)
      XCTAssertFalse(row.memo.contains(full))
      XCTAssertFalse(row.financialID?.contains(full) ?? false)
    }
  }

  func testPaystubGroupedAccountNumbersAreMaskedEverywhere() {
    // Grouped digits (space- or dash-separated) have no contiguous 5+
    // run — the mask must still fire, or the full number syncs in the
    // committed memo/fid.
    let result = splitPaystub([
      "DIRECT DEPOSIT",
      "Checking 1234 5678 9012  $4,500.00",
      "Savings 2222-3333-4444  $1,500.00",
    ])
    XCTAssertEqual(result.rows.count, 2)
    XCTAssertEqual(
      result.rows.map(\.accountHint), ["Checking ****9012", "Savings ****4444"])
    for row in result.rows {
      for leak in [
        "1234 5678", "5678 9012", "123456789012", "2222-3333", "222233334444",
      ] {
        XCTAssertFalse(row.accountHint?.contains(leak) ?? false, leak)
        XCTAssertFalse(row.memo.contains(leak), leak)
        XCTAssertFalse(row.financialID?.contains(leak) ?? false, leak)
      }
    }
  }

  func testPaystubTotalDirectDepositLineIsNotALeg() {
    let result = splitPaystub([
      "DIRECT DEPOSIT",
      "Checking ****1234  $4,500.00",
      "Savings ****5678  $1,500.00",
      "Total direct deposit $6,000.00",
    ])
    XCTAssertEqual(result.rows.count, 2)
    XCTAssertEqual(result.rows.map(\.amountCents), [-450_000, -150_000])
  }

  func testPaystubDistributionMismatchFallsBackToSingleRow() {
    let result = splitPaystub([
      "DIRECT DEPOSIT",
      "Checking ****1234  $4,000.00",
      "Savings ****5678  $1,500.00",
    ])
    XCTAssertEqual(result.rows.count, 1)
    XCTAssertEqual(result.rows[0].amountCents, -600_000)
    XCTAssertNil(result.rows[0].accountHint)
    XCTAssertEqual(
      result.rows[0].financialID, "paystub:2026-11-13:600000:acme robotics inc")
    XCTAssertTrue(result.notes.contains {
      $0.contains("totaling $5,500.00")
        && $0.contains("doesn't match net pay $6,000.00")
        && $0.contains("imported as one paycheck")
    })
    XCTAssertFalse(result.checks.contains { $0.label == "Deposits add up to net pay" })
  }

  func testRegeneratedFIDKeepsHintSegmentForEditedLeg() {
    let result = splitPaystub([
      "DIRECT DEPOSIT",
      "Checking ****1234  $4,500.00",
      "Savings ****5678  $1,500.00",
    ])
    var edited = result.rows[0]
    edited.amountCents = -460_000
    XCTAssertEqual(
      DocumentImporter.regeneratedFID(
        for: edited, kind: .paystub, existing: edited.financialID),
      "paystub:2026-11-13:460000:acme robotics inc:checking1234")
  }

  // MARK: - Activity list (screenshot)

  func testActivityListRowsFromScreenshot() {
    let result = ActivityListParser.parse(
      lines: activityLines, today: day(2026, 12, 9))
    XCTAssertEqual(result.rows.count, 3)
    XCTAssertEqual(result.rows[0].payee, "Corner Market")
    XCTAssertEqual(result.rows[0].amountCents, 812)
    XCTAssertEqual(result.rows[0].memo, "Riverton, OR")
    XCTAssertEqual(result.rows[1].amountCents, 6_400)  // ">" survives as a chevron
    XCTAssertEqual(result.rows[2].payee, "Payment")
    XCTAssertEqual(result.rows[2].amountCents, -125_000)  // "+" = payment in
    XCTAssertEqual(ymd(result.rows[2].date).0, 2026)
    XCTAssertEqual(ymd(result.rows[2].date).1, 11)
    XCTAssertEqual(ymd(result.rows[2].date).2, 13)
  }

  func testActivityListIsClassifiedByDispatcher() {
    let result = DocumentImporter.parse(DocumentText(pages: [LayoutPage(lines: activityLines)]))
    XCTAssertEqual(result.kind, .activityList)
    XCTAssertEqual(result.rows.count, 3)
  }

  func testActivityListIgnoresRewardsAndChrome() {
    let result = ActivityListParser.parse(lines: activityLines, today: day(2026, 12, 9))
    XCTAssertFalse(result.rows.contains { $0.payee.contains("Carrier") })
    XCTAssertFalse(result.rows.contains { $0.payee.contains("Activity") })
  }

  func testActivityItemWithoutDateIsSkippedNotStampedToday() {
    let lines = [
      "Corner Market    $8.12",
      "November 29",
      "Shop    $5.00",
    ]
    let result = ActivityListParser.parse(lines: lines, today: day(2026, 12, 9))
    XCTAssertEqual(result.rows.count, 1)
    XCTAssertEqual(result.rows[0].payee, "Corner Market")
    XCTAssertTrue(result.notes.contains { $0.contains("no date") })
  }

  // MARK: - Dedupe ids

  func testReimportOfSameStatementIsDuplicate() {
    let result = parseStatement()
    let account = UUID()
    let existing = result.rows.map { row in
      BudgetTransaction(
        date: row.date, payee: row.payee, amountCents: row.amountCents,
        note: ImportDedupe.noteWithFID(memo: row.memo, fid: row.financialID),
        accountID: account)
    }
    let decisions = ImportDedupe.classify(result.rows, existing: existing)
    XCTAssertEqual(decisions.count, existing.count)
    for decision in decisions {
      if case .duplicate = decision {} else { XCTFail("re-import must dedupe on synthetic fid") }
    }
  }

  func testSyntheticFIDIsStableAndUnique() {
    let first = parseStatement()
    let second = parseStatement()
    XCTAssertEqual(first.rows.map(\.financialID), second.rows.map(\.financialID))
    XCTAssertEqual(Set(first.rows.compactMap(\.financialID)).count, first.rows.count)
  }

  // MARK: - Unknown documents

  func testUnknownDocumentExplainsItself() {
    let result = DocumentImporter.parse(
      DocumentText(pages: [LayoutPage(lines: ["Hello world", "Nothing financial here"])]))
    XCTAssertEqual(result.kind, .unknown)
    XCTAssertTrue(result.rows.isEmpty)
    XCTAssertTrue(result.notes.contains { $0.contains("Couldn't find transactions") })
  }

  func testOCRFlagSurvivesIntoResult() {
    let result = DocumentImporter.parse(
      DocumentText(pages: [LayoutPage(lines: statementLines)], usedOCR: true))
    XCTAssertTrue(result.usedOCR)
    XCTAssertTrue(result.notes.contains { $0.contains("on-device OCR") })
  }

  // MARK: - Bank statements (balance column, account perspective)

  func testBankStatementWithBalanceColumnAndNegativeWithdrawals() {
    let lines = [
      "Checking Statement   11/1/2026 - 11/30/2026",
      "Beginning Balance $1,000.00",
      "Ending Balance $1,200.00",
      "Deposits and Other Additions",
      "11/05 11/05 PAYROLL DEPOSIT   $500.00   $1,500.00",
      "Withdrawals",
      "11/07 11/07 GROCERY STORE   -$100.00   $1,400.00",
      "11/08 11/08 COFFEE SHOP   -$25.00   $1,375.00",
      "11/09 11/09 REFUND   +$25.00   $1,400.00",
    ]
    let result = DocumentImporter.parse(DocumentText(pages: [LayoutPage(lines: lines)]))
    XCTAssertEqual(result.kind, .statement)
    XCTAssertEqual(result.rows.count, 4)
    // Deposit with no sign in a deposits section = money in.
    XCTAssertEqual(result.rows[0].amountCents, -50_000)
    // Bank perspective: a minus is a withdrawal (money out), not a credit.
    XCTAssertEqual(result.rows[1].amountCents, 10_000)
    XCTAssertEqual(result.rows[2].amountCents, 2_500)
    // Explicit plus in a deposits/refund row = money in.
    XCTAssertEqual(result.rows[3].amountCents, -2_500)
    // The running-balance column is ignored, not imported as the amount.
    XCTAssertEqual(result.rows[1].payee, "GROCERY STORE")
    XCTAssertTrue(result.notes.contains { $0.contains("Bank layout") })
  }

  func testBareAmountInPaymentsSectionImportsAsInflow() {
    let lines = [
      "November 2026 Statement   10/15/2026 - 11/13/2026",
      "Purchases",
      "10/15 10/13 1001 STORE   $10.00",
      "Payments and Credits",
      "11/01 11/01 1002 PAYMENT   $50.00",
    ]
    let result = DocumentImporter.parse(DocumentText(pages: [LayoutPage(lines: lines)]))
    XCTAssertEqual(result.rows.count, 2)
    XCTAssertEqual(result.rows[0].amountCents, 1_000)
    // No CR on the row: the section supplies the direction.
    XCTAssertEqual(result.rows[1].amountCents, -5_000)
  }

  // MARK: - Identity collisions and restated sections

  func testIdenticalReflessRowsKeepDistinctIDs() {
    let lines = [
      "November 2026 Statement   10/15/2026 - 11/13/2026",
      "Purchases",
      "10/15 10/15 COFFEE SHOP   $4.50",
      "10/15 10/15 COFFEE SHOP   $4.50",
    ]
    let first = DocumentImporter.parse(DocumentText(pages: [LayoutPage(lines: lines)]))
    let second = DocumentImporter.parse(DocumentText(pages: [LayoutPage(lines: lines)]))
    XCTAssertEqual(first.rows.count, 2)
    XCTAssertEqual(Set(first.rows.compactMap(\.financialID)).count, 2)
    XCTAssertEqual(first.rows.map(\.financialID), second.rows.map(\.financialID))
    let decisions = ImportDedupe.classify(first.rows, existing: [])
    for decision in decisions {
      if case .fresh = decision {} else { XCTFail("both identical charges are real") }
    }
  }

  func testRestatedSectionWithContinuedSuffixMerges() {
    let lines = [
      "November 2026 Statement   10/15/2026 - 11/13/2026",
      "Purchases and Other Debits",
      "10/15 10/13 1001 A SHOP   $10.00",
      "Purchases and Other Debits (continued)",
      "10/16 10/15 1002 B SHOP   $20.00",
      "TOTAL THIS PERIOD $30.00",
    ]
    let result = DocumentImporter.parse(DocumentText(pages: [LayoutPage(lines: lines)]))
    XCTAssertEqual(result.rows.count, 2)
    let check = result.checks.first { $0.label.contains("Purchases") }
    XCTAssertEqual(check?.printedCents, 3_000)
    XCTAssertEqual(check?.parsedCents, 3_000)
    XCTAssertEqual(check?.matches, true)
  }

  // MARK: - Header arithmetic

  func testFeesAndInterestAreIncludedInHeaderMath() {
    let lines = [
      "Revolving Statement   10/15/2026 - 11/13/2026",
      "Previous Balance + $1,000.00",
      "Purchases + $100.00",
      "Payments - $50.00",
      "Fees Charged + $10.00",
      "Interest Charged + $5.00",
      "New Balance = $1,065.00",
      "Purchases",
      "10/15 10/13 1001 SHOP   $100.00",
      "TOTAL THIS PERIOD $100.00",
    ]
    let result = DocumentImporter.parse(DocumentText(pages: [LayoutPage(lines: lines)]))
    XCTAssertEqual(result.header.feesCents, 1_000)
    XCTAssertEqual(result.header.interestCents, 500)
    XCTAssertEqual(result.header.computedBalanceCents, 106_500)
    XCTAssertEqual(result.checks.first?.matches, true)
  }

  func testTwoSummaryItemsOnOneVisualLineBothRead() {
    let lines = [
      "November 2026 Statement   10/15/2026 - 11/13/2026",
      "Minimum Payment Due $40.00   Previous Balance + $1,000.00",
      "Payment Due Date 12/10/2026   Payments - $500.00 CR",
      "Purchases + $100.00",
      "New Balance $600.00",
      "Purchases",
      "10/15 10/13 1001 SHOP   $100.00",
      "TOTAL THIS PERIOD $100.00",
    ]
    let result = DocumentImporter.parse(DocumentText(pages: [LayoutPage(lines: lines)]))
    XCTAssertEqual(result.header.previousBalanceCents, 100_000)
    XCTAssertEqual(result.header.paymentsCents, -50_000)
    XCTAssertEqual(result.header.purchasesCents, 10_000)
    XCTAssertEqual(result.header.computedBalanceCents, 60_000)
  }

  // MARK: - Small statements and period detection

  func testOneRowStatementSurvives() {
    let lines = [
      "November 2026 Statement   10/15/2026 - 11/13/2026",
      "Purchases",
      "10/15 10/13 1001 STORE   $10.00",
      "TOTAL THIS PERIOD $10.00",
    ]
    let result = DocumentImporter.parse(DocumentText(pages: [LayoutPage(lines: lines)]))
    XCTAssertEqual(result.kind, .statement)
    XCTAssertEqual(result.rows.count, 1)
  }

  func testPeriodEndingIsDetected() {
    let period = StatementPeriod.detect(in: ["Checking Statement   Period Ending 11/13/2026"])
    XCTAssertNotNil(period.close)
    XCTAssertEqual(ymd(period.close!).1, 11)
    XCTAssertEqual(ymd(period.close!).2, 13)
  }

  func testSectionWithoutPrintedTotalIsUnverifiedNotInvisible() {
    let lines = [
      "November 2026 Statement   10/15/2026 - 11/13/2026",
      "Purchases",
      "10/15 10/13 1001 STORE   $10.00",
      "11/01 10/31 1002 SHOP   $20.00",
      "11/02 11/01 1003 MART   $30.00",
    ]
    let result = DocumentImporter.parse(DocumentText(pages: [LayoutPage(lines: lines)]))
    XCTAssertEqual(result.rows.count, 3)
    let check = result.checks.first { $0.label.contains("Purchases") }
    XCTAssertNotNil(check)
    XCTAssertNil(check?.printedCents)
    XCTAssertEqual(check?.parsedCents, 6_000)
    XCTAssertFalse(result.hasMismatch)  // unverified, not a mismatch
  }

  // MARK: - Money token shapes

  func testMoneyTokenShapes() {
    func tail(_ line: String) -> LineScan.MoneyTail? { LineScan.moneyTail(line) }
    XCTAssertEqual(tail("STORE ($10.00)")?.cents, 1_000)
    XCTAssertEqual(tail("STORE ($10.00)")?.negative, true)
    XCTAssertEqual(tail("STORE $10.00-")?.cents, 1_000)
    XCTAssertEqual(tail("STORE $10.00-")?.negative, true)
    XCTAssertEqual(tail("STORE $-10.00")?.cents, 1_000)
    XCTAssertEqual(tail("STORE $-10.00")?.negative, true)
    XCTAssertEqual(tail("STORE $25")?.cents, 2_500)
    XCTAssertEqual(tail("STORE 25.00")?.cents, 2_500)
    // A bare reference number is not money.
    XCTAssertNil(tail("STORE 1234"))
  }

  func testLargeTotalIsNotTruncated() {
    XCTAssertEqual(
      StatementParser.totalLine("TOTAL THIS PERIOD $1,860.10")?.magnitude, 186_010)
  }

  // MARK: - Edited rows

  func testRegeneratedFIDTracksEditedFields() {
    let row = ImportedRow(
      date: day(2026, 11, 1), payee: "A SHOP", amountCents: 100,
      financialID: "stmt:2026-11-01:100:r1001")
    var fixed = row
    fixed.payee = "B SHOP"
    fixed.amountCents = 250
    XCTAssertEqual(
      DocumentImporter.regeneratedFID(
        for: fixed, kind: .statement, existing: row.financialID),
      "stmt:2026-11-01:250:r1001")
    XCTAssertEqual(
      DocumentImporter.regeneratedFID(
        for: fixed, kind: .activityList, existing: "app:2026-11-01:100:nx"),
      "app:2026-11-01:250:nb shop")
    XCTAssertNil(
      DocumentImporter.regeneratedFID(for: fixed, kind: .statement, existing: nil))
  }

  // MARK: - Review regressions (PR #35)

  func testGenericTransactionsHeaderKeepsTotalCheck() {
    // "Transactions" is chrome, not a section: rows accumulate label-empty.
    // The printed total must still reconcile instead of vanishing green.
    let lines = [
      "Statement   10/15/2026 - 11/13/2026",
      "Transactions",
      "10/15 10/13 1001 COFFEE SHOP   $4.50",
      "10/16 10/15 1002 BOOK STORE   $25.00",
      "10/17 10/16 1003 MART   $10.00",
      "TOTAL THIS PERIOD $39.50",
    ]
    let result = DocumentImporter.parse(DocumentText(pages: [LayoutPage(lines: lines)]))
    XCTAssertEqual(result.kind, .statement)
    XCTAssertEqual(result.rows.count, 3)
    let check = result.checks.first { $0.label.contains("total") }
    XCTAssertEqual(check?.printedCents, 3_950)
    XCTAssertEqual(check?.parsedCents, 3_950)
    XCTAssertEqual(check?.matches, true)
  }

  func testOneRowStatementUnderGenericHeaderSurvives() {
    let lines = [
      "Statement   10/15/2026 - 11/13/2026",
      "Transactions",
      "10/15 10/13 1001 STORE   $10.00",
      "TOTAL THIS PERIOD $10.00",
    ]
    let result = DocumentImporter.parse(DocumentText(pages: [LayoutPage(lines: lines)]))
    XCTAssertEqual(result.kind, .statement)
    XCTAssertEqual(result.rows.count, 1)
  }

  func testSectionWithPrintedTotalButAllRowsDroppedIsMismatch() {
    // 11/31 never resolves (November has 30 days) — every row drops.
    let lines = [
      "Statement   10/15/2026 - 11/13/2026",
      "Purchases",
      "11/31 STORE   $10.00",
      "11/31 STORE   $10.00",
      "11/31 STORE   $10.00",
      "TOTAL THIS PERIOD $30.00",
    ]
    let result = DocumentImporter.parse(DocumentText(pages: [LayoutPage(lines: lines)]))
    XCTAssertTrue(result.hasMismatch)
    let check = result.checks.first { $0.label.contains("total") }
    XCTAssertEqual(check?.printedCents, 3_000)
    XCTAssertEqual(check?.parsedCents, 0)
    XCTAssertEqual(check?.matches, false)
  }

  func testYearInferenceInsideLongWindowAndAnchorOnly() {
    let annual = StatementPeriod(open: day(2026, 1, 1), close: day(2026, 12, 31))
    XCTAssertEqual(ymd(annual.resolve(month: 6, day: 15, year: nil)!).0, 2026)
    XCTAssertEqual(ymd(annual.resolve(month: 1, day: 15, year: nil)!).0, 2026)
    // Anchor-only (screenshot seen 2026-12-09): January is this year.
    let anchorOnly = StatementPeriod(close: day(2026, 12, 9))
    let jan = anchorOnly.resolve(month: 1, day: 5, year: nil)!
    XCTAssertEqual(ymd(jan).0, 2026)
    XCTAssertLessThanOrEqual(jan, day(2026, 12, 11))
  }

  func testFeb29ResolvesWithoutWindow() {
    let resolved = StatementPeriod().resolve(month: 2, day: 29, year: nil)
    XCTAssertNotNil(resolved)
    let c = ymd(resolved!)
    XCTAssertEqual(c.1, 2)
    XCTAssertEqual(c.2, 29)
    XCTAssertEqual(c.0 % 4, 0)
  }

  func testRegeneratedFIDPreservesOccurrenceSuffix() {
    let row = ImportedRow(
      date: day(2026, 10, 15), payee: "COFFEE SHOP", amountCents: 450,
      financialID: "stmt:2026-10-15:450:ncoffee shop#2")
    var fixed = row
    fixed.payee = "Coffee Shop"
    XCTAssertEqual(
      DocumentImporter.regeneratedFID(for: fixed, kind: .statement, existing: row.financialID),
      "stmt:2026-10-15:450:ncoffee shop#2")
    XCTAssertEqual(
      DocumentImporter.regeneratedFID(
        for: fixed, kind: .activityList, existing: "app:2026-10-15:450:ncoffee shop#3"),
      "app:2026-10-15:450:ncoffee shop#3")
  }

  func testPaystubSameLineEmployer() {
    let lines = [
      "EARNINGS STATEMENT",
      "EMPLOYER: Acme Robotics Inc",
      "1 Main St",
      "PAY DATE: 11/13/2026",
      "GROSS PAY $8,000.00",
      "NET PAY $6,000.00",
    ]
    let result = DocumentImporter.parse(DocumentText(pages: [LayoutPage(lines: lines)]))
    XCTAssertEqual(result.kind, .paystub)
    XCTAssertEqual(result.rows.first?.payee, "Acme Robotics Inc")
  }

  func testMonthNameAndISOStatementRows() {
    let lines = [
      "Statement   10/15/2026 - 11/13/2026",
      "Purchases",
      "Nov 13 STORE   $10.00",
      "2026-11-14 SHOP   $20.00",
      "TOTAL THIS PERIOD $30.00",
    ]
    let result = DocumentImporter.parse(DocumentText(pages: [LayoutPage(lines: lines)]))
    XCTAssertEqual(result.rows.count, 2)
    XCTAssertEqual(result.rows[0].amountCents, 1_000)
    XCTAssertEqual(result.rows[1].amountCents, 2_000)
    let check = result.checks.first { $0.label.contains("total") }
    XCTAssertEqual(check?.matches, true)
  }

  func testProseLineDoesNotSplitSection() {
    XCTAssertNil(StatementParser.sectionSign("Interest charges accrue on your balance"))
    XCTAssertNil(StatementParser.sectionSign("Automatic Payments"))
    XCTAssertEqual(StatementParser.sectionSign("Withdrawals and Deposits"), 0)
    let lines = [
      "Statement   10/15/2026 - 11/13/2026",
      "Purchases",
      "10/15 10/13 1001 A SHOP   $10.00",
      "Interest charges accrue on your balance",
      "10/16 10/15 1002 B SHOP   $20.00",
      "11/01 10/31 1003 C SHOP   $30.00",
      "TOTAL THIS PERIOD $60.00",
    ]
    let result = DocumentImporter.parse(DocumentText(pages: [LayoutPage(lines: lines)]))
    XCTAssertEqual(result.rows.count, 3)
    let check = result.checks.first { $0.label.contains("total") }
    XCTAssertEqual(check?.matches, true)
    XCTAssertFalse(result.hasMismatch)
  }

  func testPerspectiveIgnoresProseBalanceMention() {
    let lines = [
      "Statement   10/15/2026 - 11/13/2026",
      "Your ending balance may include fees",
      "Payments and Credits",
      "11/01 11/01 PAYMENT   -$500.00",
      "Purchases",
      "10/15 10/13 1001 STORE   $10.00",
      "10/16 10/15 1002 SHOP   $20.00",
      "10/17 10/16 1003 MART   $30.00",
    ]
    let result = DocumentImporter.parse(DocumentText(pages: [LayoutPage(lines: lines)]))
    // Card perspective: bare minus = money in. Bank would flip it to +.
    XCTAssertEqual(result.rows.first?.amountCents, -50_000)
  }

  func testActivityGroupDateHeadersApplyToFollowingItems() {
    let lines = [
      "November 29",
      "Corner Market    $8.12",
      "Shop    $5.00",
      "November 28",
      "Cafe    $4.00",
    ]
    let result = ActivityListParser.parse(lines: lines, today: day(2026, 12, 9))
    XCTAssertEqual(result.rows.count, 3)
    XCTAssertEqual(ymd(result.rows[0].date).2, 29)
    XCTAssertEqual(ymd(result.rows[1].date).2, 29)
    XCTAssertEqual(ymd(result.rows[2].date).2, 28)
  }

  func testTotalLineShapesAndSigns() {
    XCTAssertEqual(
      StatementParser.totalLine("TOTAL THIS PERIOD ($10.00)")?.magnitude, 1_000)
    XCTAssertEqual(
      StatementParser.totalLine("TOTAL THIS PERIOD ($10.00)")?.explicitSign, -1)
    XCTAssertEqual(
      StatementParser.totalLine("TOTAL THIS PERIOD $500")?.magnitude, 50_000)
    XCTAssertEqual(
      StatementParser.totalLine("TOTAL THIS PERIOD $10.00-")?.explicitSign, -1)
  }

  func testMoneyTokenDoubleNegativeStaysNegative() {
    XCTAssertEqual(LineScan.moneyTail("STORE (-$10.00)")?.negative, true)
    XCTAssertEqual(LineScan.moneyTail("STORE (-$10.00)")?.cents, 1_000)
  }

  func testHeaderCreditBalanceAndShortFeesLabels() {
    let lines = [
      "Statement   10/15/2026 - 11/13/2026",
      "Previous Balance $100.00 CR",
      "Purchases + $105.00",
      "Payments $0.00",
      "Fees $5.00",
      "Interest $0.00",
      "New Balance $10.00",
    ]
    let header = StatementParser.parseHeader(lines)
    XCTAssertEqual(header.previousBalanceCents, -10_000)
    XCTAssertEqual(header.feesCents, 500)
    XCTAssertEqual(header.computedBalanceCents, 1_000)
  }

  func testCardQuantityRowKeepsTailAmountAndBankBareIntegerAmount() {
    let card = [
      "Statement   10/15/2026 - 11/13/2026",
      "Purchases",
      "11/01 STORE 2 @ 5.00   $10.00",
    ]
    let cardResult = DocumentImporter.parse(DocumentText(pages: [LayoutPage(lines: card)]))
    XCTAssertEqual(cardResult.rows.first?.amountCents, 1_000)

    let bank = [
      "Checking Statement   11/1/2026 - 11/30/2026",
      "Beginning Balance $1,000.00",
      "Ending Balance $1,400.00",
      "Withdrawals",
      "11/07 GROCERY   -25   $1,400.00",
    ]
    let bankResult = DocumentImporter.parse(DocumentText(pages: [LayoutPage(lines: bank)]))
    XCTAssertEqual(bankResult.rows.first?.amountCents, 2_500)
  }

  func testOversizedMoneyTokenIsRejected() {
    XCTAssertNil(LineScan.moneyTail("STORE $99999999999999999999.00"))
  }
}
