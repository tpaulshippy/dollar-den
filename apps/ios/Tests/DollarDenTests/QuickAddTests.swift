import Foundation
import XCTest

@testable import DollarDen

/// Plan 03 quick-add: keypad state machine, recency-ordered category grid,
/// envelope-win gate, and the "log coffee" amount parser. All pure — no store
/// or UI needed.
final class QuickAddTests: XCTestCase {
  func testKeypadAppendsDigitsAsCents() {
    XCTAssertEqual(quickAddKeypadAppend(current: "0", key: "5"), "5")
    XCTAssertEqual(quickAddKeypadAppend(current: "5", key: "0"), "50")
    XCTAssertEqual(quickAddKeypadAppend(current: "0", key: "00"), "0")
    XCTAssertEqual(quickAddKeypadAppend(current: "12", key: "00"), "1200")
    // Displays as $12.00 through the currency-aware formatter.
    XCTAssertEqual(Money.string(cents: Int(quickAddKeypadAppend(current: "12", key: "00")) ?? -1).contains("12"), true)
  }

  func testKeypadBackspaceAndRejects() {
    XCTAssertEqual(quickAddKeypadAppend(current: "123", key: "<"), "12")
    XCTAssertEqual(quickAddKeypadAppend(current: "1", key: "<"), "0")
    XCTAssertEqual(quickAddKeypadAppend(current: "0", key: "<"), "0")
    XCTAssertEqual(quickAddKeypadAppend(current: "5", key: "x"), "5")
    XCTAssertEqual(quickAddKeypadAppend(current: "5", key: "."), "5")
  }

  func testKeypadCapsAtMaxAmount() {
    let huge = String(maxAmountCents)
    XCTAssertEqual(quickAddKeypadAppend(current: huge, key: "9"), huge)
  }

  func testCategoryOrderPutsRecentFirst() {
    let a = UUID(), b = UUID(), c = UUID()
    let now = Date()
    func tx(cat: UUID?, daysAgo: Int) -> BudgetTransaction {
      BudgetTransaction(
        date: Calendar.current.date(byAdding: .day, value: -daysAgo, to: now) ?? now,
        payee: "P", categoryID: cat, amountCents: 100)
    }
    let ordered = quickAddCategoryOrder(
      categoryIDs: [a, b, c], transactions: [tx(cat: b, daysAgo: 5), tx(cat: c, daysAgo: 1)])
    XCTAssertEqual(ordered, [c, b, a])
  }

  func testCategoryOrderCountsSplitChildren() {
    let a = UUID(), b = UUID()
    let tx = BudgetTransaction(
      date: Date(), payee: "Split", amountCents: 300,
      splits: [
        TransactionSplit(categoryID: a, amountCents: 100),
        TransactionSplit(categoryID: b, amountCents: 200),
      ])
    let ordered = quickAddCategoryOrder(categoryIDs: [a, b], transactions: [tx])
    // Same date: tie-break is deterministic (uuid string order).
    XCTAssertEqual(Set(ordered), [a, b])
    XCTAssertEqual(ordered.count, 2)
  }

  func testEnvelopeWinGate() {
    XCTAssertTrue(quickAddEnvelopeWin(remainingBefore: 5_000, addedCents: 450))
    XCTAssertTrue(quickAddEnvelopeWin(remainingBefore: 450, addedCents: 450))
    XCTAssertFalse(quickAddEnvelopeWin(remainingBefore: 100, addedCents: 450))
  }

  func testParseLogCoffeeAmount() {
    XCTAssertEqual(parseLogCoffeeAmount("4.50"), 450)
    XCTAssertEqual(parseLogCoffeeAmount("$4.50"), 450)
    XCTAssertEqual(parseLogCoffeeAmount("4 dollars"), 400)
    XCTAssertNil(parseLogCoffeeAmount(""))
    XCTAssertNil(parseLogCoffeeAmount("free"))
  }

  func testInboxSingleClaim() {
    QuickAddLaunchInbox.resetForTesting()
    XCTAssertNil(QuickAddLaunchInbox.claim())
    QuickAddLaunchInbox.post(LogCoffeeRequest(payee: "Coffee", cents: 450))
    let first = QuickAddLaunchInbox.claim()
    XCTAssertEqual(first?.payee, "Coffee")
    XCTAssertEqual(first?.cents, 450)
    // Exactly-once: the second claim finds nothing (no fan-out).
    XCTAssertNil(QuickAddLaunchInbox.claim())
    QuickAddLaunchInbox.resetForTesting()
  }

  func testInboxLatestPostWins() {
    QuickAddLaunchInbox.resetForTesting()
    QuickAddLaunchInbox.post(LogCoffeeRequest(payee: "First", cents: 100))
    QuickAddLaunchInbox.post(LogCoffeeRequest(payee: "Second", cents: 200))
    let claimed = QuickAddLaunchInbox.claim()
    XCTAssertEqual(claimed?.payee, "Second")
    XCTAssertEqual(claimed?.cents, 200)
    XCTAssertNil(QuickAddLaunchInbox.claim())
    QuickAddLaunchInbox.resetForTesting()
  }
}
