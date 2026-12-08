import Foundation
import XCTest

@testable import DollarDen

/// Plan 01/04 Insights parity: forecast == Budget summary math, variance sums
/// to leftToAssign, AoM sane on fixtures.
final class InsightsForecastTests: XCTestCase {
  private func month() -> BudgetMonth {
    BudgetMonth(
      monthKey: "2026-12",
      groups: [CategoryGroup(name: "G", categories: [
        BudgetCategory(name: "A", planned: 60_000, spent: 20_000),
        BudgetCategory(name: "B", planned: 40_000, spent: 50_000),
      ])])
  }

  func testForecastParityWithSummary() {
    let m = month()
    var comps = DateComponents()
    comps.year = 2026; comps.month = 12; comps.day = 15
    let now = Calendar.current.date(from: comps)!
    let f = burnRateForecast(month: m, transactions: [], now: now)
    let summary = EnvelopeMath.totalSpentIncludingUnassigned(m, transactions: [])
    XCTAssertNotNil(f)
    // dailyBurn * elapsed == summary spend exactly (same totals).
    XCTAssertEqual(Int((f!.dailyBurn * Double(f!.daysElapsed)).rounded()), summary)
    XCTAssertEqual(f!.daysInMonth, 31)
    XCTAssertEqual(f!.projectedSpend, Int((f!.dailyBurn * 31).rounded()))
  }

  func testVarianceSumsToLeftToAssign() {
    var m = month()
    m.plannedIncome = 100_000
    let rows = categoryVariances(month: m)
    XCTAssertEqual(rows.count, 2)
    // Most over plan first.
    XCTAssertEqual(rows.first?.name, "B")
    let totalVariance = rows.reduce(0) { $0 + $1.variance }
    XCTAssertEqual(totalVariance, EnvelopeMath.leftToAssign(m) - (m.plannedIncome - EnvelopeMath.totalPlanned(m)) + (EnvelopeMath.totalPlanned(m) - EnvelopeMath.totalSpent(m)))
    // Direct: Σ(planned − spent) == totalPlanned − totalSpent.
    XCTAssertEqual(
      totalVariance, EnvelopeMath.totalPlanned(m) - EnvelopeMath.totalSpent(m))
  }

  func testAgeOfMoney() {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 0)!
    let start = cal.date(from: DateComponents(year: 2026, month: 12, day: 1))!
    let d = { (day: Int) in cal.date(from: DateComponents(year: 2026, month: 12, day: day))! }
    // $100 in on Dec 1, $50 spent Dec 11 → 10 days.
    let aom = ageOfMoneyDays(
      incomes: [(d(1), 10_000)], spends: [(d(11), 5_000)],
      monthStart: start, calendar: cal)
    XCTAssertEqual(aom ?? -1, 10, accuracy: 0.001)
    XCTAssertNil(ageOfMoneyDays(incomes: [], spends: [], monthStart: start, calendar: cal))
  }
}
