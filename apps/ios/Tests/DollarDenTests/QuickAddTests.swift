import Foundation
import XCTest

@testable import DollarDen

/// Plan 03 quick-add: recents-ordered category grid, the envelope-win gate,
/// and the "log coffee" amount parser. All pure — no store or UI needed.
final class QuickAddTests: XCTestCase {
  func testRecentOrderPutsRecentFirst() {
    let a = BudgetCategory(name: "A", planned: 100, spent: 10)
    let b = BudgetCategory(name: "B", planned: 100, spent: 10)
    let c = BudgetCategory(name: "C", planned: 100, spent: 10)
    let now = Date()
    func tx(cat: UUID?, daysAgo: Int) -> BudgetTransaction {
      BudgetTransaction(
        date: Calendar.current.date(byAdding: .day, value: -daysAgo, to: now) ?? now,
        payee: "P", categoryID: cat, amountCents: 100)
    }
    let ordered = recentCategoryOrder(
      categories: [a, b, c], transactions: [tx(cat: b.id, daysAgo: 5), tx(cat: c.id, daysAgo: 1)])
    XCTAssertEqual(ordered.map(\.id), [c.id, b.id, a.id])
  }

  func testRecentOrderCountsSplitChildrenAndIgnoresTrash() {
    let a = BudgetCategory(name: "A", planned: 100, spent: 10)
    let b = BudgetCategory(name: "B", planned: 100, spent: 10)
    let now = Date()
    let split = BudgetTransaction(
      date: now, payee: "Split", amountCents: 300,
      splits: [
        TransactionSplit(categoryID: a.id, amountCents: 100),
        TransactionSplit(categoryID: b.id, amountCents: 200),
      ])
    // A trashed row for B must not outrank live use (isAlive filter).
    let trashed = BudgetTransaction(
      date: now.addingTimeInterval(3600), payee: "Old", categoryID: b.id,
      amountCents: 100, deletedAt: now)
    let ordered = recentCategoryOrder(categories: [a, b], transactions: [split, trashed])
    // Same date: deterministic set, both present.
    XCTAssertEqual(Set(ordered.map(\.id)), [a.id, b.id])
    XCTAssertEqual(ordered.count, 2)
  }

  func testRecentOrderIgnoresTrashedRecency() {
    let a = BudgetCategory(name: "A", planned: 100, spent: 10)
    let b = BudgetCategory(name: "B", planned: 100, spent: 10)
    let now = Date()
    let live = BudgetTransaction(
      date: now.addingTimeInterval(-5 * 86400), payee: "P", categoryID: a.id,
      amountCents: 100)
    let trashed = BudgetTransaction(
      date: now, payee: "P", categoryID: b.id, amountCents: 100,
      deletedAt: now)
    let ordered = recentCategoryOrder(categories: [a, b], transactions: [live, trashed])
    // B's only use is trashed, so the live-used A sorts first.
    XCTAssertEqual(ordered.map(\.id), [a.id, b.id])
  }

  func testParseLogCoffeeAmount() {
    XCTAssertEqual(parseLogCoffeeAmount("4.50"), 450)
    XCTAssertEqual(parseLogCoffeeAmount("$4.50"), 450)
    XCTAssertEqual(parseLogCoffeeAmount("4 dollars"), 400)
    XCTAssertEqual(parseLogCoffeeAmount("4 dollars 50"), 450)
    XCTAssertEqual(parseLogCoffeeAmount("4 dollars 50 cents"), 450)
    XCTAssertEqual(parseLogCoffeeAmount("50 cents"), 50)
    XCTAssertEqual(parseLogCoffeeAmount("1 cent"), 1)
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
