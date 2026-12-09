import Foundation
import XCTest

@testable import DollarDen

/// Plan 04 §2–§3 validation: debt payoff math (Avalanche vs Snowball +
/// what-if), Milestones / net-worth / retirement, Age-of-Money + Buffer,
/// and the month-scoped `loan` store lane (CRUD + LWW + snapshot).
@MainActor
final class DebtMathTests: XCTestCase {
  // MARK: - Helpers

  private func loan(
    name: String, balance: Int, apr: Double, minPayment: Int, order: Int = 0,
    monthKey: String = "2026-12"
  ) -> Loan {
    Loan(
      monthKey: monthKey, name: name, balance: balance, apr: apr,
      minPayment: minPayment, order: order)
  }

  private func dec(_ day: Int, hour: Int = 12) -> Date {
    var comps = DateComponents()
    comps.year = 2026
    comps.month = 12
    comps.day = day
    comps.hour = hour
    return Calendar.current.date(from: comps) ?? Date()
  }

  private func makeStore() throws -> (BudgetStore, URL) {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let outbox = OutboxStore(directory: dir)
    let store = BudgetStore(monthKey: "2026-12", directory: dir, outbox: outbox)
    return (store, dir)
  }

  // MARK: - PMT + splits

  func testPMTKnownValue() {
    // $10,000 @ 12% over 12 months → $888.49 (standard amortization).
    XCTAssertEqual(DebtMath.pmt(balanceCents: 1_000_000, aprPercent: 12, months: 12), 88_849)
  }

  func testPMTZeroAPREvenSplit() {
    XCTAssertEqual(DebtMath.pmt(balanceCents: 120_000, aprPercent: 0, months: 12), 10_000)
  }

  func testPMTGuards() {
    XCTAssertEqual(DebtMath.pmt(balanceCents: 0, aprPercent: 12, months: 12), 0)
    XCTAssertEqual(DebtMath.pmt(balanceCents: 1_000, aprPercent: 12, months: 0), 0)
  }

  func testMonthlySplit() {
    // $1,000 @ 12%: $10.00 interest, $90 principal of a $100 payment.
    let split = DebtMath.monthlySplit(
      balanceCents: 100_000, aprPercent: 12, paymentCents: 10_000)
    XCTAssertEqual(split.interest, 1_000)
    XCTAssertEqual(split.principal, 9_000)
  }

  func testMonthlySplitFinalPaymentShrinks() {
    let split = DebtMath.monthlySplit(
      balanceCents: 5_000, aprPercent: 0, paymentCents: 10_000)
    XCTAssertEqual(split.principal, 5_000)
  }

  // MARK: - Avalanche vs Snowball

  func testStrategyOrdersDifferently() {
    // A: big balance, high APR. B: small balance, low APR. With a big
    // extra payment the FIRST payoff follows the strategy target: Avalanche
    // aims the extra at A, Snowball at B. (At bare minimums B retires first
    // under both — minimums alone don't express a strategy.)
    let a = loan(name: "A", balance: 500_000, apr: 24, minPayment: 10_000)
    let b = loan(name: "B", balance: 200_000, apr: 10, minPayment: 5_000)
    let avalanche = DebtMath.payoff(
      loans: [a, b], strategy: .avalanche, extraCents: 50_000)
    let snowball = DebtMath.payoff(
      loans: [a, b], strategy: .snowball, extraCents: 50_000)
    XCTAssertEqual(avalanche.loans.first?.loanID, a.id)
    XCTAssertEqual(snowball.loans.first?.loanID, b.id)
    XCTAssertNotNil(avalanche.monthsToDebtFree)
    XCTAssertNotNil(snowball.monthsToDebtFree)
  }

  func testAvalancheCheaperThanSnowball() {
    let a = loan(name: "A", balance: 500_000, apr: 24, minPayment: 10_000)
    let b = loan(name: "B", balance: 200_000, apr: 10, minPayment: 5_000)
    let avalanche = DebtMath.payoff(loans: [a, b], strategy: .avalanche)
    let snowball = DebtMath.payoff(loans: [a, b], strategy: .snowball)
    XCTAssertLessThanOrEqual(avalanche.totalInterest, snowball.totalInterest)
    let saved = DebtMath.interestSaved(preferred: avalanche, baseline: snowball)
    XCTAssertNotNil(saved)
    XCTAssertGreaterThanOrEqual(saved ?? -1, 0)
  }

  func testExtraPaymentReducesTimeAndInterest() {
    let a = loan(name: "A", balance: 500_000, apr: 24, minPayment: 10_000)
    let b = loan(name: "B", balance: 200_000, apr: 10, minPayment: 5_000)
    let base = DebtMath.payoff(loans: [a, b], strategy: .avalanche, extraCents: 0)
    let extra = DebtMath.payoff(loans: [a, b], strategy: .avalanche, extraCents: 50_000)
    let baseMonths = try? XCTUnwrap(base.monthsToDebtFree)
    let extraMonths = try? XCTUnwrap(extra.monthsToDebtFree)
    XCTAssertLessThan(extraMonths ?? Int.max, baseMonths ?? Int.min)
    XCTAssertLessThan(extra.totalInterest, base.totalInterest)
  }

  func testTailMonthFlowsToTarget() {
    // P1-1 regression: B's $8 tail balance sits below its $10 minimum.
    // The unneeded $2 must flow to the target — not vanish. Hand-simulated:
    // m1 accrues $0.50 on A ($50.50), B retires ($8 applied of $10 minimum),
    // A takes $12 ($50.50 − $12 = $38.50); m2 accrues $0.385 ($38.885) and
    // pays $20 → $18.885; m3 accrues $0.18885 ($19.07385) and retires.
    // Interest = 50 + 38.5 + 18.885 = 107.385 → 107; debt-free in 3.
    // (With the `remaining -= pay` leak: A ends m1 at $40.50, retires m4
    // with 113 interest.)
    let a = loan(name: "A", balance: 5_000, apr: 12, minPayment: 1_000)
    let b = loan(name: "B", balance: 800, apr: 0, minPayment: 1_000)
    let plan = DebtMath.payoff(loans: [a, b], strategy: .avalanche, extraCents: 0)
    XCTAssertEqual(plan.monthsToDebtFree, 3)
    XCTAssertEqual(plan.loans.first(where: { $0.loanID == b.id })?.months, 1)
    XCTAssertEqual(plan.loans.first(where: { $0.loanID == a.id })?.interestPaid, 107)
  }

  func testPayoffDateMatchesMonths() {
    let a = loan(name: "A", balance: 120_000, apr: 0, minPayment: 10_000)
    // $1,200 @ 0% with $100/mo minimums → 12 months.
    let plan = DebtMath.payoff(
      loans: [a], strategy: .avalanche, asOf: dec(15))
    XCTAssertEqual(plan.monthsToDebtFree, 12)
    let date = try? XCTUnwrap(plan.debtFreeDate)
    let comps = Calendar.current.dateComponents([.year, .month], from: date!)
    // Dec + 12 months lands next December (day clamped, month/year exact).
    XCTAssertEqual(comps.year, 2027)
    XCTAssertEqual(comps.month, 12)
  }

  func testNeverPayoffWhenMinimumsBelowInterest() {
    // $1,000 @ 24% accrues $20/mo; a $10 minimum never retires it.
    let a = loan(name: "A", balance: 100_000, apr: 24, minPayment: 1_000)
    let plan = DebtMath.payoff(loans: [a], strategy: .avalanche)
    XCTAssertNil(plan.monthsToDebtFree)
    XCTAssertNil(plan.debtFreeDate)
    XCTAssertNil(plan.loans.first?.months)
    XCTAssertNil(
      DebtMath.interestSaved(preferred: plan, baseline: plan))
  }

  func testEmptyPlanIsDebtFree() {
    let plan = DebtMath.payoff(loans: [], strategy: .snowball)
    XCTAssertEqual(plan.monthsToDebtFree, 0)
    XCTAssertEqual(plan.totalInterest, 0)
  }

  // MARK: - Milestones + net worth + retirement

  func testSuggestedStepLadder() {
    XCTAssertEqual(
      MilestoneMath.suggestedStep(
        starterSaved: false, nonMortgageDebtCents: 0, emergencyMonths: 6,
        investing: true, collegeSaving: true, mortgageOwedCents: 0),
      .one)
    XCTAssertEqual(
      MilestoneMath.suggestedStep(
        starterSaved: true, nonMortgageDebtCents: 50_000, emergencyMonths: 6,
        investing: true, collegeSaving: true, mortgageOwedCents: 0),
      .two)
    XCTAssertEqual(
      MilestoneMath.suggestedStep(
        starterSaved: true, nonMortgageDebtCents: 0, emergencyMonths: 1,
        investing: false, collegeSaving: false, mortgageOwedCents: 100_000),
      .three)
    XCTAssertEqual(
      MilestoneMath.suggestedStep(
        starterSaved: true, nonMortgageDebtCents: 0, emergencyMonths: 6,
        investing: false, collegeSaving: false, mortgageOwedCents: 0),
      .four)
    XCTAssertEqual(
      MilestoneMath.suggestedStep(
        starterSaved: true, nonMortgageDebtCents: 0, emergencyMonths: 6,
        investing: true, collegeSaving: false, mortgageOwedCents: 0),
      .five)
    XCTAssertEqual(
      MilestoneMath.suggestedStep(
        starterSaved: true, nonMortgageDebtCents: 0, emergencyMonths: 6,
        investing: true, collegeSaving: true, mortgageOwedCents: 100_000),
      .six)
    XCTAssertEqual(
      MilestoneMath.suggestedStep(
        starterSaved: true, nonMortgageDebtCents: 0, emergencyMonths: 6,
        investing: true, collegeSaving: true, mortgageOwedCents: 0),
      .seven)
  }

  func testNetWorth() {
    XCTAssertEqual(
      MilestoneMath.netWorth(assetsCents: 500_000, debtsCents: 200_000), 300_000)
    XCTAssertEqual(
      MilestoneMath.netWorth(assetsCents: 0, debtsCents: 200_000), -200_000)
  }

  func testRetirementFVZeroReturnIsLinear() {
    // No growth: current + monthly × months, exactly.
    XCTAssertEqual(
      MilestoneMath.retirementFV(
        currentCents: 100_000, monthlyCents: 10_000,
        annualReturnPercent: 0, years: 10),
      100_000 + 10_000 * 120, accuracy: 0.5)
  }

  func testRetirementFVGrowsAboveContributions() {
    let fv = MilestoneMath.retirementFV(
      currentCents: 0, monthlyCents: 100_000,
      annualReturnPercent: 7, years: 30)
    XCTAssertGreaterThan(fv, Double(100_000 * 360))
  }

  // MARK: - Age-of-Money + Buffer

  private func incomeCat() -> (BudgetMonth, UUID) {
    let id = UUID()
    let month = BudgetMonth(
      monthKey: "2026-12",
      groups: [CategoryGroup(name: "Income", categories: [BudgetCategory(id: id, name: "Pay")])])
    return (month, id)
  }

  func testAoMExactAge() {
    let (_, incomeID) = incomeCat()
    let txs = [
      BudgetTransaction(
        date: dec(1), payee: "Employer", categoryID: incomeID,
        amountCents: 300_000, cleared: true),
      BudgetTransaction(
        date: dec(11), payee: "Store", amountCents: 50_000, cleared: true),
    ]
    let age = ageOfMoneyDays(
      transactions: txs, incomeCategoryIDs: [incomeID],
      creditSpendAccountIDs: [], asOf: dec(15))
    XCTAssertEqual(age ?? -1, 10.0, accuracy: 0.01)
  }

  func testAoMNilWithoutInflows() {
    let (_, incomeID) = incomeCat()
    let txs = [
      BudgetTransaction(
        date: dec(11), payee: "Store", amountCents: 50_000, cleared: true)
    ]
    XCTAssertNil(
      ageOfMoneyDays(
        transactions: txs, incomeCategoryIDs: [incomeID],
        creditSpendAccountIDs: [], asOf: dec(15)))
  }

  func testAoMExcludesCCSpendButIncludesPayment() {
    let (_, incomeID) = incomeCat()
    let cc = UUID()
    // Pure card swipe: excluded → nothing to age.
    let swipe = BudgetTransaction(
      date: dec(11), payee: "Swipe", amountCents: 50_000, cleared: true,
      accountID: cc)
    XCTAssertNil(
      ageOfMoneyDays(
        transactions: [
          BudgetTransaction(
            date: dec(1), payee: "Employer", categoryID: incomeID,
            amountCents: 300_000, cleared: true),
          swipe,
        ], incomeCategoryIDs: [incomeID], creditSpendAccountIDs: [cc],
        asOf: dec(15)))
    // Card PAYMENT (transfer leg from the checking account): counts.
    var payment = BudgetTransaction(
      date: dec(11), payee: "Card payment", amountCents: 50_000,
      cleared: true, accountID: cc)
    payment.transferID = UUID()
    let age = ageOfMoneyDays(
      transactions: [
        BudgetTransaction(
          date: dec(1), payee: "Employer", categoryID: incomeID,
          amountCents: 300_000, cleared: true),
        payment,
      ], incomeCategoryIDs: [incomeID], creditSpendAccountIDs: [cc],
      asOf: dec(15))
    XCTAssertEqual(age ?? -1, 10.0, accuracy: 0.01)
  }

  func testAoMIgnoresIncomeReceiptsAsOutflows() {
    let (_, incomeID) = incomeCat()
    let txs = [
      BudgetTransaction(
        date: dec(1), payee: "Employer", categoryID: incomeID,
        amountCents: 300_000, cleared: true)
    ]
    // A receipt alone is not an outflow — nothing to age.
    XCTAssertNil(
      ageOfMoneyDays(
        transactions: txs, incomeCategoryIDs: [incomeID],
        creditSpendAccountIDs: [], asOf: dec(15)))
  }

  func testAoMMixedSplitAgesChildAmountsOnly() {
    // P2 pin: a split with a $600 income share + $400 spend share ages only
    // the $400. With a $1,000 Dec-1 income and a $600 Dec-9 spend:
    // (40_000 × 4d + 60_000 × 8d) / 100_000 = 6.4d.
    // (Parent-total math would age $1,000 @ 4d + $0 matched = 4.0d.)
    let (_, incomeID) = incomeCat()
    let split = BudgetTransaction(
      date: dec(5), payee: "Split", amountCents: 100_000, cleared: true,
      splits: [
        TransactionSplit(categoryID: incomeID, amountCents: 60_000),
        TransactionSplit(amountCents: 40_000),
      ])
    let plain = BudgetTransaction(
      date: dec(9), payee: "Store", amountCents: 60_000, cleared: true)
    let age = ageOfMoneyDays(
      transactions: [
        BudgetTransaction(
          date: dec(1), payee: "Employer", categoryID: incomeID,
          amountCents: 100_000, cleared: true),
        split, plain,
      ], incomeCategoryIDs: [incomeID], creditSpendAccountIDs: [],
      asOf: dec(15))
    XCTAssertEqual(age ?? -1, 6.4, accuracy: 0.01)
  }

  func testBufferPercent() {
    XCTAssertEqual(nextMonthFundedPercent(heldCents: 50_000, needCents: 100_000), 0.5, accuracy: 1e-9)
    XCTAssertEqual(nextMonthFundedPercent(heldCents: 0, needCents: 100_000), 0)
    XCTAssertEqual(nextMonthFundedPercent(heldCents: 200_000, needCents: 100_000), 1.0, accuracy: 1e-9)
    XCTAssertEqual(nextMonthFundedPercent(heldCents: 0, needCents: 0), 0)
    XCTAssertEqual(nextMonthFundedPercent(heldCents: 5, needCents: 0), 1.0, accuracy: 1e-9)
  }

  func testStreakCopy() {
    XCTAssertTrue(streakNudgeBody(streakDays: 0).contains("start your streak"))
    XCTAssertTrue(streakNudgeBody(streakDays: 1).contains("1 day"))
    XCTAssertTrue(streakNudgeBody(streakDays: 12).contains("12 days"))
  }

  func testStreakDays() {
    // Today + yesterday logged → 2. A gap breaks the count.
    let today = Date()
    let cal = Calendar.current
    let yesterday = cal.date(byAdding: .day, value: -1, to: today)!
    let week = cal.date(byAdding: .day, value: -7, to: today)!
    func tx(_ date: Date) -> BudgetTransaction {
      BudgetTransaction(date: date, payee: "x", amountCents: 100, cleared: true)
    }
    XCTAssertEqual(
      DebtStreak.currentStreakDays(
        transactions: [tx(today), tx(yesterday)], now: today, calendar: cal), 2)
    XCTAssertEqual(
      DebtStreak.currentStreakDays(
        transactions: [tx(yesterday), tx(week)], now: today, calendar: cal), 1)
    XCTAssertEqual(DebtStreak.currentStreakDays(transactions: [], now: today), 0)
  }

  // MARK: - Loan store lane

  func testLoanCRUD() throws {
    let (store, dir) = try makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    // Invalid rows are a no-op.
    XCTAssertNil(store.addLoan(name: "  ", balance: 1_000, apr: 5, minPayment: 100))
    XCTAssertNil(store.addLoan(name: "X", balance: 0, apr: 5, minPayment: 100))
    XCTAssertNil(store.addLoan(name: "X", balance: 1_000, apr: 5, minPayment: 0))
    XCTAssertNil(store.addLoan(name: "X", balance: 1_000, apr: .nan, minPayment: 100))
    XCTAssertTrue(store.liveLoans.isEmpty)

    let id = try XCTUnwrap(
      store.addLoan(name: "Card", balance: 100_000, apr: 19.99, minPayment: 5_000, dueDay: 31))
    XCTAssertEqual(store.liveLoans.count, 1)
    // dueDay clamps to the February-safe range.
    XCTAssertEqual(store.liveLoans.first?.dueDay, 28)
    XCTAssertEqual(store.totalDebtCents, 100_000)

    var edited = try XCTUnwrap(store.liveLoans.first)
    _ = id
    edited.balance = 90_000
    store.updateLoan(edited)
    XCTAssertEqual(store.totalDebtCents, 90_000)

    store.deleteLoan(id: edited.id)
    XCTAssertTrue(store.liveLoans.isEmpty)
    // The tombstone rides in-row (converges, suppresses re-synthesis).
    XCTAssertEqual(store.loans.count, 1)
    XCTAssertTrue(store.loans.first?.tombstone == true)
  }

  func testLoanRemoteApplyLWW() throws {
    let (store, dir) = try makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    let id = try XCTUnwrap(
      store.addLoan(name: "Card", balance: 100_000, apr: 10, minPayment: 5_000))
    let newer = Loan(
      id: id, monthKey: "2026-12", name: "Card", balance: 80_000, apr: 10,
      minPayment: 5_000, updatedAt: Date().addingTimeInterval(60))
    let stale = Loan(
      id: id, monthKey: "2026-12", name: "Card", balance: 70_000, apr: 10,
      minPayment: 5_000, updatedAt: .distantPast)
    // Stale loses…
    store.applyRemoteChange(monthKey: "2026-12", change: .loan(stale))
    XCTAssertEqual(store.totalDebtCents, 100_000)
    // …newer wins.
    store.applyRemoteChange(monthKey: "2026-12", change: .loan(newer))
    XCTAssertEqual(store.totalDebtCents, 80_000)
    // Wrong month + malformed rows never materialize.
    let foreign = Loan(
      monthKey: "2027-01", name: "Foreign", balance: 1, apr: 1,
      minPayment: 1, updatedAt: Date())
    let bad = Loan(
      monthKey: "2026-12", name: "", balance: 1, apr: 1, minPayment: 1,
      updatedAt: Date())
    store.applyRemoteChange(monthKey: "2027-01", change: .loan(foreign))
    store.applyRemoteChange(monthKey: "2026-12", change: .loan(bad))
    XCTAssertEqual(store.liveLoans.count, 1)
  }

  func testLoanSnapshotRoundTrip() throws {
    let (store, dir) = try makeStore()
    _ = store.addLoan(name: "Card", balance: 100_000, apr: 19.99, minPayment: 5_000)
    let outbox = OutboxStore(directory: dir)
    let reopened = BudgetStore(monthKey: "2026-12", directory: dir, outbox: outbox)
    XCTAssertEqual(reopened.liveLoans.count, 1)
    XCTAssertEqual(reopened.totalDebtCents, 100_000)
    XCTAssertEqual(reopened.liveLoans.first?.apr ?? -1, 19.99, accuracy: 1e-9)
    try? FileManager.default.removeItem(at: dir)
  }

  func testLoanCodableAndClamp() throws {
    XCTAssertEqual(
      Loan(monthKey: "2026-12", name: "x", balance: 1, apr: 1, minPayment: 1, dueDay: 0).dueDay, 1)
    // The decoder routes through `init`, so hostile payloads normalize.
    let raw = """
      {"id":"\(UUID().uuidString)","monthKey":"2026-12","name":"x","balance":1,"apr":1,"minPayment":1,"dueDay":99}
      """.data(using: .utf8)!
    let decoded = try JSONDecoder().decode(Loan.self, from: raw)
    XCTAssertEqual(decoded.dueDay, 28)
    XCTAssertTrue(decoded.isAlive)
  }

  // MARK: - Review pins (PR 21: P1-1 tie, P1-3 savings transfer, P1-4 closed, P1-5 future)

  func testInterestSavedTieIsZeroHidden() {
    // A single loan costs the same under both strategies — the delta is
    // exactly $0 and the card hides the tie (no "saves $0.00" copy).
    let a = loan(name: "A", balance: 120_000, apr: 12, minPayment: 10_000)
    let avalanche = DebtMath.payoff(loans: [a], strategy: .avalanche)
    let snowball = DebtMath.payoff(loans: [a], strategy: .snowball)
    XCTAssertEqual(DebtMath.interestSaved(preferred: avalanche, baseline: snowball), 0)
  }

  func testInterestSavedNegativeWhenPreferredExpensive() {
    // Avalanche is cheaper here, so preferring Snowball yields a negative
    // delta — the card must hide it (never "saves -$…").
    let a = loan(name: "A", balance: 500_000, apr: 24, minPayment: 10_000)
    let b = loan(name: "B", balance: 200_000, apr: 10, minPayment: 5_000)
    let avalanche = DebtMath.payoff(loans: [a, b], strategy: .avalanche)
    let snowball = DebtMath.payoff(loans: [a, b], strategy: .snowball)
    XCTAssertGreaterThan(snowball.totalInterest, avalanche.totalInterest)
    let saved = DebtMath.interestSaved(preferred: snowball, baseline: avalanche)
    XCTAssertNotNil(saved)
    XCTAssertLessThan(saved ?? 0, 0)
  }

  func testAoMSavingsTransferDoesNotAge() {
    // A $500 checking → savings transfer (neither side a card) is movement,
    // never spend: income + transfer alone ages nothing.
    let (_, incomeID) = incomeCat()
    let checking = UUID(), savings = UUID()
    let outLeg = BudgetTransaction(
      date: dec(11), payee: "Move", amountCents: 50_000, cleared: true,
      accountID: checking, transferID: UUID(), transferAccountID: savings)
    let inLeg = BudgetTransaction(
      date: dec(11), payee: "Move", amountCents: -50_000, cleared: true,
      accountID: savings, transferID: outLeg.transferID,
      transferAccountID: checking)
    XCTAssertNil(
      ageOfMoneyDays(
        transactions: [
          BudgetTransaction(
            date: dec(1), payee: "Employer", categoryID: incomeID,
            amountCents: 300_000, cleared: true),
          outLeg, inLeg,
        ], incomeCategoryIDs: [incomeID], creditSpendAccountIDs: [],
        asOf: dec(15)))
    // Adding a real $100 cash spend ages 10d — the transfer adds nothing.
    let age = ageOfMoneyDays(
      transactions: [
        BudgetTransaction(
          date: dec(1), payee: "Employer", categoryID: incomeID,
          amountCents: 300_000, cleared: true),
        BudgetTransaction(
          date: dec(11), payee: "Store", amountCents: 10_000, cleared: true),
        outLeg, inLeg,
      ], incomeCategoryIDs: [incomeID], creditSpendAccountIDs: [],
      asOf: dec(15))
    XCTAssertEqual(age ?? -1, 10.0, accuracy: 0.01)
  }

  func testClosedMonthRefusesLoanMutations() throws {
    let (store, dir) = try makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    _ = store.addLoan(name: "Card", balance: 100_000, apr: 10, minPayment: 5_000)
    // Reopen from the snapshot, then close: all three loan mutators no-op.
    let reopened = BudgetStore(
      monthKey: "2026-12", directory: dir, outbox: OutboxStore(directory: dir))
    XCTAssertEqual(reopened.liveLoans.count, 1)
    reopened.setClosedFlag(true)
    XCTAssertNil(
      reopened.addLoan(name: "Late", balance: 1_000, apr: 5, minPayment: 100))
    var edited = try XCTUnwrap(reopened.liveLoans.first)
    edited.balance = 1
    reopened.updateLoan(edited)
    XCTAssertEqual(reopened.totalDebtCents, 100_000)
    reopened.deleteLoan(id: edited.id)
    XCTAssertEqual(reopened.liveLoans.count, 1)
    XCTAssertEqual(reopened.totalDebtCents, 100_000)
  }

  func testFutureDatedTransactionsExcluded() {
    // Dec-20 outflow is in the future as of Dec-15 — nothing to age yet;
    // as of Dec-25 it ages 19d against the Dec-1 income.
    let (_, incomeID) = incomeCat()
    let txs = [
      BudgetTransaction(
        date: dec(1), payee: "Employer", categoryID: incomeID,
        amountCents: 300_000, cleared: true),
      BudgetTransaction(
        date: dec(20), payee: "Store", amountCents: 50_000, cleared: true),
    ]
    XCTAssertNil(
      ageOfMoneyDays(
        transactions: txs, incomeCategoryIDs: [incomeID],
        creditSpendAccountIDs: [], asOf: dec(15)))
    XCTAssertEqual(
      ageOfMoneyDays(
        transactions: txs, incomeCategoryIDs: [incomeID],
        creditSpendAccountIDs: [], asOf: dec(25)) ?? -1, 19.0, accuracy: 0.01)
  }
}
