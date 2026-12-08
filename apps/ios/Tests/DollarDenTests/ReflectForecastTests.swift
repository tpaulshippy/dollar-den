import Foundation
import XCTest

@testable import DollarDen

/// Plan 04 validation: forecast math, dual debt engine (toggle changes
/// payoff), Baby Steps, Age-of-Money. All pure — no persistence, no sync.
final class ReflectForecastTests: XCTestCase {
  // MARK: - Forecast

  func testForecastOnPace() {
    // 1500 spent at day 15/30, 3000 planned: projects exactly to plan.
    let f = forecastSpend(spentToDate: 1500_00, plannedTotal: 3000_00, elapsedDays: 15, daysInMonth: 30)
    XCTAssertEqual(f.projectedTotal, 3000_00)
    XCTAssertEqual(f.overBy, 0)
    XCTAssertFalse(f.overspendRisk)
    XCTAssertEqual(f.dailyBurnRate, 100_00, accuracy: 0.01)
  }

  func testForecastOverBudgetNudge() {
    // 2000 spent at day 15/30: projects 4000, $1000 over by month-end.
    let f = forecastSpend(
      spentToDate: 2000_00, plannedTotal: 3000_00, elapsedDays: 15, daysInMonth: 30,
      averageDaily: 90_00)
    XCTAssertEqual(f.projectedTotal, 4000_00)
    XCTAssertEqual(f.overBy, 1000_00)
    XCTAssertTrue(f.overspendRisk)
    XCTAssertGreaterThan(f.varianceVsAverage, 0, "hotter than trailing average")
  }

  func testForecastUnderBudgetNoRisk() {
    let f = forecastSpend(spentToDate: 500_00, plannedTotal: 3000_00, elapsedDays: 15, daysInMonth: 30)
    XCTAssertFalse(f.overspendRisk)
    XCTAssertLessThan(f.overBy, 0)
  }

  func testGoalProjection() {
    // 2000 saved of 12000 at 1000/mo: 10 months out.
    let f = forecastSpend(
      spentToDate: 0, plannedTotal: 1, elapsedDays: 1, daysInMonth: 30,
      goalTarget: 12000_00, goalSaved: 2000_00, monthlyContribution: 1000_00)
    XCTAssertEqual(f.goalMonths, 10)
    // Already there: 0. No contribution: nil (no projection).
    let done = forecastSpend(
      spentToDate: 0, plannedTotal: 1, elapsedDays: 1, daysInMonth: 30,
      goalTarget: 12000_00, goalSaved: 12000_00, monthlyContribution: 1000_00)
    XCTAssertEqual(done.goalMonths, 0)
    let unknown = forecastSpend(spentToDate: 0, plannedTotal: 1, elapsedDays: 1, daysInMonth: 30)
    XCTAssertNil(unknown.goalMonths)
  }

  // MARK: - Debt math

  func testMonthsToPayoffLinearAtZeroAPR() {
    XCTAssertEqual(monthsToPayoff(balanceCents: 1200_00, aprPercent: 0, paymentCents: 100_00), 12)
    XCTAssertEqual(interestToPayoff(balanceCents: 1200_00, aprPercent: 0, paymentCents: 100_00), 0)
  }

  func testMonthsToPayoffNilWhenPaymentMissesInterest() {
    // $10k at 24%: monthly interest $200. $100/mo never clears.
    XCTAssertNil(monthsToPayoff(balanceCents: 10000_00, aprPercent: 24, paymentCents: 100_00))
    XCTAssertNil(interestToPayoff(balanceCents: 10000_00, aprPercent: 24, paymentCents: 100_00))
  }

  func testZeroBalancePaysOffImmediately() {
    XCTAssertEqual(monthsToPayoff(balanceCents: 0, aprPercent: 19.99, paymentCents: 50_00), 0)
  }

  private func fixtureLoans() -> [ReflectLoan] {
    // Smallest balance (Visa) is NOT the priciest rate (Store card), so the
    // strategy toggle must reorder the waterfall.
    [
      ReflectLoan(name: "Store card", balanceCents: 800_00, aprPercent: 24.99, minPaymentCents: 25_00),
      ReflectLoan(name: "Visa", balanceCents: 500_00, aprPercent: 19.99, minPaymentCents: 25_00),
      ReflectLoan(name: "Student", balanceCents: 12000_00, aprPercent: 5.5, minPaymentCents: 200_00),
    ]
  }

  func testStrategyToggleChangesOrder() {
    let loans = fixtureLoans()
    let avalanche = orderDebts(loans, strategy: .avalanche).map(\.name)
    let snowball = orderDebts(loans, strategy: .snowball).map(\.name)
    // Avalanche attacks the priciest rate; snowball the smallest balance.
    XCTAssertEqual(avalanche, ["Store card", "Visa", "Student"])
    XCTAssertEqual(snowball, ["Visa", "Store card", "Student"])
    XCTAssertNotEqual(avalanche, snowball, "toggle must change the payoff order")
  }

  func testExtraPaymentLowersMonthsAndInterest() {
    let loans = fixtureLoans()
    let minimums = simulatePayoff(loans: loans, strategy: .avalanche, extraCentsPerMonth: 0)
    let withExtra = simulatePayoff(loans: loans, strategy: .avalanche, extraCentsPerMonth: 300_00)
    XCTAssertNotNil(minimums.monthsToDebtFree)
    XCTAssertNotNil(withExtra.monthsToDebtFree)
    XCTAssertLessThan(withExtra.monthsToDebtFree!, minimums.monthsToDebtFree!)
    XCTAssertLessThan(withExtra.totalInterestCents, minimums.totalInterestCents)
    XCTAssertGreaterThan(withExtra.interestSavedCents, 0)
  }

  func testSnowballVsAvalancheInterestDelta() {
    // Avalanche must never cost MORE interest than snowball on the fixture
    // (highest-APR-first is interest-optimal for fixed minimums + extra).
    let loans = fixtureLoans()
    let a = simulatePayoff(loans: loans, strategy: .avalanche, extraCentsPerMonth: 300_00)
    let s = simulatePayoff(loans: loans, strategy: .snowball, extraCentsPerMonth: 300_00)
    XCTAssertLessThanOrEqual(a.totalInterestCents, s.totalInterestCents)
  }

  func testNoDebtsIsDebtFree() {
    let r = simulatePayoff(loans: [], strategy: .avalanche, extraCentsPerMonth: 100_00)
    XCTAssertEqual(r.monthsToDebtFree, 0)
    XCTAssertEqual(r.totalInterestCents, 0)
  }

  // MARK: - Baby Steps

  func testBabyStepsFreshUser() {
    let (current, done) = evaluateBabySteps(BabyStepInputs())
    XCTAssertEqual(current, .starterEmergency)
    XCTAssertEqual(done[.starterEmergency], false)
  }

  func testBabyStepsProgressesInOrder() {
    // $1000 saved, no non-mortgage debt: steps 1–2 done, working on 3.
    let (current, done) = evaluateBabySteps(BabyStepInputs(
      starterEmergencyCents: 1000_00, nonMortgageDebtCents: 0,
      fullEmergencyCents: 500_00, monthlyExpensesCents: 3000_00))
    XCTAssertEqual(done[.starterEmergency], true)
    XCTAssertEqual(done[.debtSnowball], true)
    XCTAssertEqual(current, .fullEmergency)
    // 3 months buffered + 15% retirement + no college need + no mortgage:
    // everything done.
    let (final, allDone) = evaluateBabySteps(BabyStepInputs(
      starterEmergencyCents: 1000_00, nonMortgageDebtCents: 0,
      fullEmergencyCents: 9000_00, monthlyExpensesCents: 3000_00,
      retirementPercent: 15))
    XCTAssertNil(final)
    XCTAssertEqual(allDone[.buildWealth], true)
  }

  // MARK: - Age-of-Money + buffer

  func testAgeOfMoneyFifo() {
    let inflow = Date(timeIntervalSince1970: 1_000_000)
    let outflow = inflow.addingTimeInterval(30 * 86_400)
    let age = ageOfMoney(
      outflows: [(outflow, 100_00)],
      inflows: [(inflow, 100_00)])
    XCTAssertNotNil(age)
    XCTAssertEqual(age!, 30, accuracy: 0.5)
  }

  func testAgeOfMoneyNilWithoutCoverage() {
    XCTAssertNil(ageOfMoney(outflows: [], inflows: [(Date(), 100_00)]))
    XCTAssertNil(ageOfMoney(outflows: [(Date(), 100_00)], inflows: []))
  }

  func testNextMonthFunded() {
    XCTAssertEqual(nextMonthFundedPercent(heldForNextMonthCents: 500_00, nextMonthNeedCents: 1000_00), 0.5)
    XCTAssertEqual(nextMonthFundedPercent(heldForNextMonthCents: 1, nextMonthNeedCents: 0), 1)
    XCTAssertEqual(nextMonthFundedPercent(heldForNextMonthCents: 0, nextMonthNeedCents: 0), 0)
  }
}
