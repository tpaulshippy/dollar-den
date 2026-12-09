import Foundation
import XCTest

@testable import DollarDen

/// Plan 04 §1 (Reflect Lite) validation: every new selector pins to its
/// Budget/Track-tab counterpart, forecast/goal math is exact, and the
/// report engine agrees with the register. No persistence, no UI.
@MainActor
final class ReflectLiteTests: XCTestCase {
  // MARK: - Fixture

  private var rng: UInt64 = 0xCAFE_F00D_DEAD_BEEF

  private func next(_ n: Int) -> Int {
    rng = rng &* 6364136223846793005 &+ 1442695040888963407
    return Int((rng >> 33) % UInt64(max(n, 1)))
  }

  private func dec(_ day: Int, month: Int = 12) -> Date {
    var comps = DateComponents()
    comps.year = 2026
    comps.month = month
    comps.day = day
    comps.hour = 12
    return Calendar.current.date(from: comps) ?? Date()
  }

  /// A month with a stable shape: income group + two expense groups, mixed
  /// register (ordinary, split, unassigned, income, transfer, opening).
  private func shapedMonth(key: String = "2026-12") -> (
    month: BudgetMonth, transactions: [BudgetTransaction], incomeIDs: Set<UUID>, groceryID: UUID
  ) {
    let salaryID = UUID(), groceryID = UUID(), funID = UUID()
    let month = BudgetMonth(
      monthKey: key, plannedIncome: 300_000,
      groups: [
        CategoryGroup(
          name: "Income",
          categories: [BudgetCategory(id: salaryID, name: "Salary", spent: 250_000)]),
        CategoryGroup(
          name: "Everyday",
          categories: [
            BudgetCategory(id: groceryID, name: "Groceries", planned: 60_000, spent: 45_000),
            BudgetCategory(id: funID, name: "Fun", planned: 20_000, spent: 25_000),
          ]),
      ])
    var txs: [BudgetTransaction] = [
      BudgetTransaction(
        date: dec(3), payee: "Store", categoryID: groceryID, amountCents: 10_000,
        cleared: true),
      BudgetTransaction(
        date: dec(5), payee: "Arcade", categoryID: funID, amountCents: 5_000,
        cleared: true),
      // Split: groceries + unassigned.
      BudgetTransaction(
        date: dec(8), payee: "Split", amountCents: 9_000, cleared: true,
        splits: [
          TransactionSplit(categoryID: groceryID, amountCents: 6_000),
          TransactionSplit(amountCents: 3_000),
        ]),
      // Income received.
      BudgetTransaction(
        date: dec(1), payee: "Employer", categoryID: salaryID, amountCents: 250_000,
        cleared: true),
      // Unassigned ordinary.
      BudgetTransaction(
        date: dec(10), payee: "Nomad", amountCents: 2_000, cleared: true),
    ]
    // Transfer + opening: never spend, never reportable.
    let t1 = UUID(), t2 = UUID()
    txs.append(BudgetTransaction(
      date: dec(11), payee: "Move", amountCents: 7_000, cleared: true,
      accountID: UUID(), transferID: t2))
    txs.append(BudgetTransaction(
      date: dec(11), payee: "Move", amountCents: -7_000, cleared: true,
      accountID: UUID(), transferID: t1))
    txs.append(BudgetTransaction(
      payee: "Opening", amountCents: 50_000, isOpeningBalance: true))
    return (month, txs, [salaryID], groceryID)
  }

  private func trendRows(keys: [String]) -> [(
    monthKey: String, month: BudgetMonth, transactions: [BudgetTransaction], expunged: Int
  )] {
    keys.map { key in
      let (month, txs, _, _) = shapedMonth(key: key)
      let m = BudgetMonth(monthKey: key, plannedIncome: month.plannedIncome, groups: month.groups)
      return (key, m, txs, next(3) * 100)
    }
  }

  // MARK: - Donut parity

  func testDonutParityWithBudgetTab() throws {
    let (month, _, _, _) = shapedMonth()
    let prev = BudgetMonth(
      monthKey: "2026-11",
      groups: [
        CategoryGroup(name: "Income", categories: [BudgetCategory(name: "Salary", spent: 250_000)]),
        CategoryGroup(
          name: "Everyday",
          categories: [
            BudgetCategory(name: "Groceries", planned: 60_000, spent: 50_000),
            BudgetCategory(name: "  FUN  ", planned: 20_000, spent: 1_000),
          ]),
      ])
    let history = [prev, month]
    let rows = spendingDonutComparison(
      current: month, previous: prev,
      averages: averageCategorySpend(months: history))
    // Parity: Σ spent == Budget-tab expense total; shares sum to 1.
    XCTAssertEqual(rows.reduce(0) { $0 + $1.spent }, EnvelopeMath.totalSpent(month))
    XCTAssertEqual(rows.reduce(0.0) { $0 + $1.share }, 1.0, accuracy: 1e-9)
    XCTAssertEqual(rows.map(\.spent), rows.map(\.spent).sorted(by: >))
    // Name-key join survives case/whitespace drift.
    let fun = try XCTUnwrap(rows.first(where: { $0.name == "Fun" }))
    XCTAssertEqual(fun.spent, 25_000)
    XCTAssertEqual(fun.planned, 20_000)
    XCTAssertEqual(fun.prevSpent, 1_000)
    XCTAssertEqual(fun.avgSpent, (1_000 + 25_000) / 2)
    // Income never donuts.
    XCTAssertTrue(rows.allSatisfy { $0.name != "Salary" })
  }

  func testDonutEmptyIsSane() {
    let month = BudgetMonth(monthKey: "2026-12", groups: [])
    XCTAssertEqual(spendingDonutComparison(current: month, previous: nil), [])
    XCTAssertEqual(averageCategorySpend(months: []), [:])
  }

  // MARK: - Income vs spend parity

  func testIncomeVsSpendPinsTrendAndBreakdown() {
    let keys = ["2026-07", "2026-08", "2026-09", "2026-10", "2026-11", "2026-12"]
    let rows = trendRows(keys: keys)
    let points = incomeVsSpend(months: rows)
    let trend = trendPoints(months: rows)
    XCTAssertEqual(points.map(\.monthKey), trend.map(\.monthKey))
    for (point, trendPoint, row) in zip3(points, trend, rows.sorted(by: { $0.monthKey < $1.monthKey })) {
      XCTAssertEqual(point.spend, trendPoint.spent)
      // Income pins to the "Income in" breakdown total.
      let (income, _) = categoryBreakdown(month: row.month)
      XCTAssertEqual(point.income, income.reduce(0) { $0 + $1.spent })
      XCTAssertEqual(point.income, monthIncomeReceived(month: row.month))
    }
  }

  private func zip3<A, B, C>(_ a: [A], _ b: [B], _ c: [C]) -> [(A, B, C)] {
    zip(zip(a, b), c).map { ($0.0, $0.1, $1) }
  }

  // MARK: - Cash flow parity

  func testCashFlowParityWithRegister() {
    let (_, txs, incomeIDs, _) = shapedMonth()
    // No off-budget accounts: outflow == dated register expense (+ expunged),
    // inflow == income received.
    let (inflow, outflow) = monthCashFlow(
      transactions: txs, incomeCategoryIDs: incomeIDs, offBudgetAccountIDs: [])
    // Dated register expense: 10k + 5k + 6k split + 3k unassigned child +
    // 2k unassigned = 26k. Income: 250k.
    XCTAssertEqual(outflow, 26_000)
    XCTAssertEqual(inflow, 250_000)
    // Expunged rides the outflow (undated, on-budget by construction).
    let expunged = monthCashFlow(
      transactions: txs, incomeCategoryIDs: incomeIDs, offBudgetAccountIDs: [],
      expunged: 500)
    XCTAssertEqual(expunged.outflow, 26_500)
    // Off-budget account rows drop out wholesale.
    let offID = UUID()
    var offTx = BudgetTransaction(
      date: dec(12), payee: "Broker", amountCents: 9_000, cleared: true,
      accountID: offID)
    _ = offTx
    var moved = txs
    moved.append(BudgetTransaction(
      date: dec(12), payee: "Broker", amountCents: 9_000, cleared: true,
      accountID: offID))
    let filtered = monthCashFlow(
      transactions: moved, incomeCategoryIDs: incomeIDs,
      offBudgetAccountIDs: [offID])
    XCTAssertEqual(filtered.outflow, 26_000)
    XCTAssertEqual(filtered.inflow, 250_000)
  }

  func testCashFlowTrendSortsAndNets() {
    let (_, txs, incomeIDs, _) = shapedMonth()
    let rows = ["2026-12", "2026-10"].map { key in
      (monthKey: key, transactions: txs, incomeCategoryIDs: incomeIDs,
       offBudgetAccountIDs: Set<UUID>(), expunged: 0)
    }
    let points = cashFlowTrend(months: rows)
    XCTAssertEqual(points.map(\.monthKey), ["2026-10", "2026-12"])
    XCTAssertEqual(points.first?.net, 250_000 - 26_000)
  }

  // MARK: - Net worth

  func testNetWorthSplitAndToggle() {
    let points = netWorthTrend(months: [
      (monthKey: "2026-11", holdings: [
        NetWorthHolding(isOffBudget: false, balance: 100_000),
        NetWorthHolding(isOffBudget: true, balance: 40_000),
      ]),
      (monthKey: "2026-12", holdings: [
        NetWorthHolding(isOffBudget: false, balance: 120_000),
        NetWorthHolding(isOffBudget: true, balance: -5_000),
      ]),
    ])
    XCTAssertEqual(points.map(\.monthKey), ["2026-11", "2026-12"])
    XCTAssertEqual(points[0].onBudget, 100_000)
    XCTAssertEqual(points[0].offBudget, 40_000)
    XCTAssertEqual(points[0].combined, 140_000)
    XCTAssertEqual(points[1].combined, 115_000)
  }

  // MARK: - Burn-rate forecast math

  func testBurnRateOverByDay() {
    // 500 of 1000 by day 10 of 30: daily 50, projected 1500, over 500,
    // crosses planned on day ceil(1000/50) = 20.
    let nudge = burnRateNudge(
      spentToDate: 50_000, plannedTotal: 100_000,
      elapsedDays: 10, daysInMonth: 30)
    XCTAssertEqual(nudge.projectedTotal, 150_000)
    XCTAssertEqual(nudge.overBy, 50_000)
    XCTAssertEqual(nudge.burnDaily, 5_000, accuracy: 1e-9)
    XCTAssertTrue(nudge.overspendRisk)
    XCTAssertEqual(nudge.overByDay, 20)
    // Under pace: no crossing.
    let calm = burnRateNudge(
      spentToDate: 10_000, plannedTotal: 100_000,
      elapsedDays: 10, daysInMonth: 30)
    XCTAssertFalse(calm.overspendRisk)
    XCTAssertNil(calm.overByDay)
    XCTAssertLessThan(calm.overBy, 0)
  }

  func testBurnRateVarianceVsAverage() {
    let hot = burnRateNudge(
      spentToDate: 60_000, plannedTotal: 100_000,
      elapsedDays: 10, daysInMonth: 30, averageDaily: 4_000)
    XCTAssertEqual(hot.varianceVsAverage, 2_000, accuracy: 1e-9)
    let unknown = burnRateNudge(
      spentToDate: 60_000, plannedTotal: 100_000,
      elapsedDays: 10, daysInMonth: 30)
    XCTAssertEqual(unknown.varianceVsAverage, 0, accuracy: 1e-9)
  }

  func testBurnRateEdgeCases() {
    // Zero elapsed clamps to 1 (no divide-by-zero); zero planned never crosses.
    let z = burnRateNudge(spentToDate: 0, plannedTotal: 0, elapsedDays: 0, daysInMonth: 30)
    XCTAssertEqual(z.projectedTotal, 0)
    XCTAssertFalse(z.overspendRisk)
    XCTAssertNil(z.overByDay)
    // Exact-pace: projected == planned, no risk, crosses on the last day.
    let exact = burnRateNudge(
      spentToDate: 10_000, plannedTotal: 30_000, elapsedDays: 10, daysInMonth: 30)
    XCTAssertEqual(exact.projectedTotal, 30_000)
    XCTAssertFalse(exact.overspendRisk)
    XCTAssertEqual(exact.overByDay, 30)
  }

  func testGoalProjectionMath() {
    let funded = projectGoal(targetCents: 100_000, savedCents: 100_000, monthlyCents: 5_000)
    XCTAssertTrue(funded.isFunded)
    XCTAssertEqual(funded.monthsToGoal, 0)
    let over = projectGoal(targetCents: 100_000, savedCents: 120_000, monthlyCents: 5_000)
    XCTAssertTrue(over.isFunded)
    let paced = projectGoal(targetCents: 100_000, savedCents: 10_000, monthlyCents: 30_000)
    XCTAssertEqual(paced.monthsToGoal, 3)
    XCTAssertEqual(paced.remaining, 90_000)
    let stalled = projectGoal(targetCents: 100_000, savedCents: 10_000, monthlyCents: 0)
    XCTAssertNil(stalled.monthsToGoal)
    XCTAssertFalse(stalled.isFunded)
  }

  // MARK: - Custom reports parity

  private func reportContext(
    incomeIDs: Set<UUID>, month: BudgetMonth, txs: [BudgetTransaction]
  ) -> ReportContext {
    var names: [UUID: String] = [:]
    var groups: [UUID: String] = [:]
    for group in month.groups {
      for cat in group.categories {
        names[cat.id] = cat.name
        groups[cat.id] = group.name
      }
    }
    return ReportContext(
      incomeCategoryIDs: incomeIDs, categoryNames: names, categoryGroups: groups,
      payeeNames: [:], accountNames: [:])
  }

  func testReportCategoryPaymentsParity() {
    let (month, txs, incomeIDs, groceryID) = shapedMonth()
    let ctx = reportContext(incomeIDs: incomeIDs, month: month, txs: txs)
    let rows = runReport(
      transactions: txs,
      spec: ReportSpec(mode: .total, split: .category, flow: .payments),
      context: ctx)
    // Expense slices only: groceries 10k + 6k split = 16k; fun 5k;
    // unassigned 3k child + 2k = 5k. Income + transfer + opening excluded.
    let byLabel = Dictionary(uniqueKeysWithValues: rows.map { ($0.label, $0.total) })
    XCTAssertEqual(byLabel["Groceries"], 16_000)
    XCTAssertEqual(byLabel["Fun"], 5_000)
    XCTAssertEqual(byLabel["Unassigned"], 5_000)
    XCTAssertNil(byLabel["Salary"])
    XCTAssertEqual(rows.reduce(0) { $0 + $1.total }, 26_000)
    // Category drill keeps the category id for deep-linking.
    XCTAssertEqual(
      rows.first(where: { $0.label == "Groceries" })?.key, groceryID.uuidString)
  }

  func testReportDepositsAndNet() {
    let (month, txs, incomeIDs, _) = shapedMonth()
    let ctx = reportContext(incomeIDs: incomeIDs, month: month, txs: txs)
    let deposits = runReport(
      transactions: txs,
      spec: ReportSpec(mode: .total, split: .category, flow: .deposits),
      context: ctx)
    XCTAssertEqual(deposits.map(\.label), ["Salary"])
    XCTAssertEqual(deposits.first?.total, 250_000)
    let net = runReport(
      transactions: txs,
      spec: ReportSpec(mode: .total, split: .group, flow: .net),
      context: ctx)
    let byLabel = Dictionary(uniqueKeysWithValues: net.map { ($0.label, $0.total) })
    XCTAssertEqual(byLabel["Income"], 250_000)
    XCTAssertEqual(byLabel["Everyday"], -(16_000 + 5_000))
  }

  func testReportOverTimeSeriesSumsToTotal() {
    let (month, txs, incomeIDs, _) = shapedMonth()
    let ctx = reportContext(incomeIDs: incomeIDs, month: month, txs: txs)
    let rows = runReport(
      transactions: txs,
      spec: ReportSpec(mode: .overTime, split: .payee, flow: .payments),
      context: ctx)
    for row in rows {
      XCTAssertEqual(row.total, row.monthly.reduce(0) { $0 + $1.total })
      XCTAssertFalse(row.monthly.isEmpty)
    }
    let totalRows = runReport(
      transactions: txs,
      spec: ReportSpec(mode: .total, split: .payee, flow: .payments),
      context: ctx)
    XCTAssertEqual(
      rows.reduce(0) { $0 + $1.total }, totalRows.reduce(0) { $0 + $1.total })
  }

  func testReportMonthSplitAndCSV() {
    let (month, txs, incomeIDs, _) = shapedMonth()
    let ctx = reportContext(incomeIDs: incomeIDs, month: month, txs: txs)
    let spec = ReportSpec(mode: .total, split: .month, flow: .net)
    let rows = runReport(transactions: txs, spec: spec, context: ctx)
    XCTAssertEqual(rows.count, 1)
    XCTAssertEqual(rows.first?.total, 250_000 - 26_000)
    let csv = reportCSV(title: "Net", spec: spec, rows: rows)
    XCTAssertTrue(csv.contains("Label,Total (cents),Transactions"))
    XCTAssertTrue(csv.contains("224000"))
    // Quoting: embedded quotes and commas survive the round trip.
    let tricky = ReportRow(key: "k", label: "Eat, \"Drink\"", total: 1, count: 1)
    let trickyCSV = reportCSV(
      title: "T", spec: ReportSpec(mode: .total, split: .category, flow: .payments),
      rows: [tricky])
    XCTAssertTrue(trickyCSV.contains("\"Eat, \"\"Drink\"\"\""))
  }

  func testSavedReportRoundTrip() throws {
    let saved = SavedReport(
      name: "Dining out", spec: ReportSpec(mode: .overTime, split: .payee, flow: .payments))
    let data = try JSONEncoder().encode(saved)
    let decoded = try JSONDecoder().decode(SavedReport.self, from: data)
    XCTAssertEqual(decoded, saved)
  }

  // MARK: - Year in Review

  func testYearInReviewMath() {
    let months = [
      IncomeSpendPoint(monthKey: "2026-10", income: 300_000, spend: 200_000),
      IncomeSpendPoint(monthKey: "2026-11", income: 300_000, spend: 100_000),
      IncomeSpendPoint(monthKey: "2026-12", income: 0, spend: 0), // inactive
      IncomeSpendPoint(monthKey: "2025-12", income: 999_999, spend: 999_999), // other year
    ]
    let review = yearInReview(
      year: 2026, months: months,
      categoryTotals: [(name: "Groceries", total: 90_000), (name: "Fun", total: 30_000)],
      payeeTotals: [(name: "Store", total: 90_000)])
    XCTAssertEqual(review.monthsActive, 2)
    XCTAssertEqual(review.totalSpent, 300_000)
    XCTAssertEqual(review.totalIncome, 600_000)
    XCTAssertEqual(review.savingsRate ?? -1, 0.5, accuracy: 1e-9)
    XCTAssertEqual(review.averageMonthlySpend, 150_000)
    XCTAssertEqual(review.topCategory?.name, "Groceries")
    XCTAssertEqual(review.calmestMonthKey, "2026-11")
    // No income → no rate (never divide by zero).
    let broke = yearInReview(
      year: 2026,
      months: [IncomeSpendPoint(monthKey: "2026-01", income: 0, spend: 5_000)],
      categoryTotals: [], payeeTotals: [])
    XCTAssertNil(broke.savingsRate)
    XCTAssertNil(broke.topCategory)
    // Empty year is zeros, not NaN.
    let empty = yearInReview(year: 2027, months: months, categoryTotals: [], payeeTotals: [])
    XCTAssertEqual(empty.monthsActive, 0)
    XCTAssertEqual(empty.averageMonthlySpend, 0)
  }

  // MARK: - Dashboard assembly

  func testAssembleDashboardParity() {
    let (month, txs, incomeIDs, _) = shapedMonth()
    let checking = Account(kind: .banking, nickname: "Checking", startingBalance: 100_000)
    let savings = Account(
      kind: .banking, nickname: "Vault", startingBalance: 40_000, offBudget: true)
    let accounts = [checking, savings]
    let dashboard = assembleReflectDashboard(
      rows: [
        ReflectMonthRow(
          monthKey: "2026-11", month: month, transactions: txs, expunged: 0,
          balances: [checking.id: 100_000, savings.id: 40_000], accounts: accounts),
      ],
      liveKey: "2026-11")
    // Income/spend pins to the trend inputs.
    XCTAssertEqual(dashboard.incomeSpend.count, 1)
    XCTAssertEqual(dashboard.incomeSpend.first?.spend, 75_000)
    XCTAssertEqual(dashboard.incomeSpend.first?.income, 250_000)
    // Net worth splits the legs; combined is the sum.
    XCTAssertEqual(dashboard.netWorth.first?.onBudget, 100_000)
    XCTAssertEqual(dashboard.netWorth.first?.offBudget, 40_000)
    XCTAssertEqual(dashboard.netWorth.first?.combined, 140_000)
    // Single live month: no trailing average, one active month, no fund.
    XCTAssertEqual(dashboard.averageDaily, 0)
    XCTAssertEqual(dashboard.yearReview?.monthsActive, 1)
    XCTAssertNil(dashboard.fundGoal)
    _ = incomeIDs
  }

  func testAssembleDashboardTrailingAverageAndFund() {
    let prior = BudgetMonth(
      monthKey: "2026-11", plannedIncome: 300_000,
      groups: [
        CategoryGroup(name: "Income", categories: [BudgetCategory(name: "Salary", spent: 300_000)]),
        CategoryGroup(
          name: "Everyday",
          categories: [
            BudgetCategory(name: "Groceries", planned: 60_000, spent: 60_000),
            BudgetCategory(
              name: "Emergency", planned: 100_000, spent: 20_000, carryover: true),
          ]),
      ])
    let (live, liveTxs, _, _) = shapedMonth(key: "2026-12")
    // The live month gains the same fund (larger target wins).
    var liveGroups = live.groups
    liveGroups.append(CategoryGroup(
      name: "Funds",
      categories: [BudgetCategory(name: "Emergency", planned: 100_000, spent: 20_000, carryover: true)]))
    let liveMonth = BudgetMonth(
      monthKey: live.monthKey, plannedIncome: live.plannedIncome, groups: liveGroups)
    let dashboard = assembleReflectDashboard(
      rows: [
        ReflectMonthRow(monthKey: "2026-11", month: prior, transactions: [], expunged: 0),
        ReflectMonthRow(monthKey: "2026-12", month: liveMonth, transactions: liveTxs, expunged: 0),
      ],
      liveKey: "2026-12")
    // Trailing average over November only: spend 80k / 30d.
    XCTAssertEqual(
      dashboard.averageDaily, Double(80_000) / 30.0, accuracy: 1e-9)
    // Fund: target 100k, saved 80k, monthly pace 100k average planned.
    XCTAssertEqual(dashboard.fundGoal?.name, "Emergency")
    XCTAssertEqual(dashboard.fundGoal?.target, 100_000)
    XCTAssertEqual(dashboard.fundGoal?.saved, 80_000)
    XCTAssertEqual(dashboard.fundGoal?.monthly, 100_000)
    // History feeds the donut averages.
    let avg = averageCategorySpend(months: dashboard.historyMonths)
    XCTAssertEqual(avg[reflectNameKey("Groceries")], (60_000 + 45_000) / 2)
  }

  // MARK: - Category variances

  /// Ported from envelope-math's InsightsForecastTests: Σ variance pins to
  /// the Budget summary (totalPlanned − totalSpent). Fixture is
  /// self-contained (A under plan, B over plan) plus an income-group
  /// category proving the Budget-list exclusion rule (Insights.swift:1420).
  func testVarianceSumsToPlannedMinusSpent() {
    var m = BudgetMonth(
      monthKey: "2026-12",
      groups: [
        CategoryGroup(
          name: "Income",
          categories: [BudgetCategory(name: "Salary", planned: 0, spent: 250_000)]),
        CategoryGroup(name: "G", categories: [
          BudgetCategory(name: "A", planned: 60_000, spent: 20_000),
          BudgetCategory(name: "B", planned: 40_000, spent: 50_000),
        ]),
      ])
    m.plannedIncome = 100_000
    let rows = categoryVariances(month: m)
    XCTAssertEqual(rows.count, 2)
    // Most over plan first.
    XCTAssertEqual(rows.first?.name, "B")
    // Income group excluded (same rule as the Budget list).
    XCTAssertNil(rows.first(where: { $0.name == "Salary" }))
    // Direct: Σ(planned − spent) == totalPlanned − totalSpent.
    let totalVariance = rows.reduce(0) { $0 + $1.variance }
    XCTAssertEqual(
      totalVariance, EnvelopeMath.totalPlanned(m) - EnvelopeMath.totalSpent(m))
  }

  // MARK: - Register helpers

  func testRegisterSliceAmounts() {
    let incomeID = UUID(), expenseID = UUID()
    let incomeIDs: Set<UUID> = [incomeID]
    let ordinary = BudgetTransaction(
      date: dec(1), payee: "E", categoryID: expenseID, amountCents: 1_000, cleared: true)
    XCTAssertEqual(registerSliceAmounts(ordinary, incomeCategoryIDs: incomeIDs).expense, 1_000)
    let mixed = BudgetTransaction(
      date: dec(1), payee: "S", amountCents: 3_000, cleared: true,
      splits: [
        TransactionSplit(categoryID: incomeID, amountCents: 1_000),
        TransactionSplit(categoryID: expenseID, amountCents: 1_500),
        TransactionSplit(amountCents: 500),
      ])
    let (income, expense) = registerSliceAmounts(mixed, incomeCategoryIDs: incomeIDs)
    XCTAssertEqual(income, 1_000)
    XCTAssertEqual(expense, 2_000)
    // Transfers/opening/trashed never slice.
    let transfer = BudgetTransaction(
      date: dec(1), payee: "T", categoryID: expenseID, amountCents: 9_000,
      cleared: true, transferID: UUID())
    let sliced = registerSliceAmounts(transfer, incomeCategoryIDs: incomeIDs)
    XCTAssertEqual(sliced.income, 0)
    XCTAssertEqual(sliced.expense, 0)
  }

  // MARK: - Age-of-Money credit-card splits + per-bucket counts

  func testAoMSplitOnCreditCardExcluded() {
    let incomeID = UUID(), expenseID = UUID()
    let cc = UUID()
    let children = [
      TransactionSplit(categoryID: expenseID, amountCents: 6_000),
      TransactionSplit(amountCents: 3_000),
    ]
    // Split parent on a credit-card account: excluded like ordinary swipes.
    let cardSplit = BudgetTransaction(
      date: dec(11), payee: "Split", amountCents: 9_000, cleared: true,
      accountID: cc, splits: children)
    XCTAssertTrue(
      cashOutflowsForAoM(
        transactions: [cardSplit], incomeCategoryIDs: [incomeID],
        creditSpendAccountIDs: [cc]
      ).isEmpty)
    // Same split on a cash account: counts.
    let cashSplit = BudgetTransaction(
      date: dec(11), payee: "Split", amountCents: 9_000, cleared: true,
      splits: children)
    XCTAssertEqual(
      cashOutflowsForAoM(
        transactions: [cashSplit], incomeCategoryIDs: [incomeID],
        creditSpendAccountIDs: [cc]
      ).count, 1)
    // Transfer leg on the card: still counts (a payment, not a swipe).
    var payment = cardSplit
    payment.transferID = UUID()
    XCTAssertEqual(
      cashOutflowsForAoM(
        transactions: [payment], incomeCategoryIDs: [incomeID],
        creditSpendAccountIDs: [cc]
      ).count, 1)
  }

  func testOverTimePerBucketCounts() throws {
    let (month, txs, incomeIDs, groceryID) = shapedMonth()
    // Same payee across two months: the row total is 2, but each month
    // line carries its own bucket count (1).
    var all = txs
    all.append(BudgetTransaction(
      date: dec(20, month: 11), payee: "Store", categoryID: groceryID,
      amountCents: 7_000, cleared: true))
    let ctx = reportContext(incomeIDs: incomeIDs, month: month, txs: all)
    let rows = runReport(
      transactions: all,
      spec: ReportSpec(mode: .overTime, split: .payee, flow: .payments),
      context: ctx)
    let store = try XCTUnwrap(rows.first(where: { $0.label == "Store" }))
    XCTAssertEqual(store.count, 2)
    XCTAssertEqual(store.monthly.count, 2)
    for bucket in store.monthly { XCTAssertEqual(bucket.count, 1) }
    let csv = reportCSV(
      title: "T",
      spec: ReportSpec(mode: .overTime, split: .payee, flow: .payments),
      rows: [store])
    XCTAssertTrue(csv.contains("\"Store\",2026-11,7000,1"))
    XCTAssertTrue(csv.contains("\"Store\",2026-12,10000,1"))
  }
}
