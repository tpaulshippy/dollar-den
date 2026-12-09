import Foundation

// MARK: - Today digest + spending insights (plan 14)
//
// Glanceable, all-free, on-device: pure derived selectors over the existing
// snapshot — no persistence, no envelopes, no analytics, no export. Every
// number here must equal its Budget/Transactions tab counterpart (parity is
// property-tested in `InsightsTests`); these helpers share the same envelope
// math rather than re-deriving it.

/// One attention row in the Today digest. Deep links (not dead cards): the
/// UI routes each case to its backing tab.
public enum AttentionItem: Equatable {
  /// Categories spending past planned (Budget → overspent card).
  case overspent(categoryIDs: [UUID])
  /// Funds with no account home (Accounts → balancer).
  case unassignedFunds(names: [String])
  /// Uncleared rows awaiting confirmation (Track → pending).
  case pending(count: Int)
  /// Rollover draft waiting for review (Budget → preview card).
  case rolloverDraft(monthKey: String)
}

/// The Today digest: greeting inputs + month summary + top categories +
/// attention + recents. Built from one store read; equatable for tests.
public struct MonthDigest: Equatable {
  public var plannedIncome: Int
  public var assigned: Int
  public var spent: Int
  public var leftToAssign: Int
  public var topCategories: [TopCategory]
  public var attention: [AttentionItem]
  public var recents: [BudgetTransaction]

  public struct TopCategory: Equatable {
    public var id: UUID
    public var name: String
    public var spent: Int
    /// Share of total expense spend (0 when nothing spent).
    public var share: Double
  }

  public init(
    plannedIncome: Int, assigned: Int, spent: Int, leftToAssign: Int,
    topCategories: [TopCategory] = [], attention: [AttentionItem] = [],
    recents: [BudgetTransaction] = []
  ) {
    self.plannedIncome = plannedIncome
    self.assigned = assigned
    self.spent = spent
    self.leftToAssign = leftToAssign
    self.topCategories = topCategories
    self.attention = attention
    self.recents = recents
  }
}

/// Time-aware greeting (plan 14 §2): morning / afternoon / evening off the
/// device clock. Pure for testing.
public func dayGreeting(now: Date = Date(), calendar: Calendar = .current) -> String {
  let hour = calendar.component(.hour, from: now)
  switch hour {
  case 5..<12: return "Good morning"
  case 12..<18: return "Good afternoon"
  default: return "Good evening"
  }
}

/// Build the Today digest from one store read (plan 14 §4.1). Totals reuse
/// envelope semantics: assigned = totalPlanned, spent = assigned spend +
/// unassigned rows + expunged ledger (exactly the Budget summary number),
/// leftToAssign = plannedIncome − assigned. Top categories are expense
/// spend only (income groups excluded, like the Budget list). Recents are
/// the 5 latest alive, non-opening rows.
public func makeMonthDigest(
  month: BudgetMonth,
  transactions: [BudgetTransaction],
  expungedUnassignedCents: Int,
  unassignedFundNames: [String],
  rolloverDraftKey: String?
) -> MonthDigest {
  let assigned = EnvelopeMath.totalPlanned(month)
  let spent =
    EnvelopeMath.totalSpentIncludingUnassigned(month, transactions: transactions)
    + expungedUnassignedCents
  let left = month.plannedIncome - assigned
  let expenseCats = month.groups.filter { !$0.isIncomeGroup }.flatMap(\.categories)
  let totalExpense = expenseCats.reduce(0) { $0 + $1.spent }
  let top = expenseCats
    .sorted(by: { $0.spent > $1.spent })
    .prefix(5)
    .map { cat in
      MonthDigest.TopCategory(
        id: cat.id, name: cat.name, spent: cat.spent,
        share: totalExpense > 0 ? Double(cat.spent) / Double(totalExpense) : 0)
    }
  var attention: [AttentionItem] = []
  let overspent = EnvelopeMath.overspentCategories(month)
  if !overspent.isEmpty {
    attention.append(.overspent(categoryIDs: overspent.map(\.id)))
  }
  if !unassignedFundNames.isEmpty {
    attention.append(.unassignedFunds(names: unassignedFundNames))
  }
  let pendingCount = transactions.filter(\.isPending).count
  if pendingCount > 0 {
    attention.append(.pending(count: pendingCount))
  }
  if let draft = rolloverDraftKey {
    attention.append(.rolloverDraft(monthKey: draft))
  }
  let recents = transactions
    .filter { $0.isAlive && !$0.isOpeningBalance }
    .sorted(by: { $0.date > $1.date })
    .prefix(5)
    .map { $0 }
  return MonthDigest(
    plannedIncome: month.plannedIncome, assigned: assigned, spent: spent,
    leftToAssign: left, topCategories: Array(top), attention: attention,
    recents: Array(recents))
}

/// One day of the spend-down-vs-pace curve (plan 14 §4.2): cumulative actual
/// spend vs the prorated share of planned spend for that day. Pure.
public struct PacePoint: Equatable {
  public var day: Int  // 1-based day of month
  public var spentCumulative: Int
  public var paceCumulative: Int
  public var daysInMonth: Int
}

/// Cumulative spend curve for the month. `spent` fans out like the Budget
/// summary (assigned + unassigned rows; opening/transfer rows excluded).
/// The pace line prorates `plannedTotal` evenly across the month. Pure.
public func paceCurve(
  month: BudgetMonth,
  transactions: [BudgetTransaction],
  calendar: Calendar = .current
) -> [PacePoint] {
  let parts = month.monthKey.split(separator: "-").compactMap { Int($0) }
  guard parts.count == 2,
    let start = calendar.date(
      from: DateComponents(year: parts[0], month: parts[1], day: 1)),
    let range = calendar.range(of: .day, in: .month, for: start)
  else { return [] }
  let daysInMonth = range.count
  let planned = EnvelopeMath.totalPlanned(month)
  // Income-group categories (plan 05): their activity is money IN, never
  // spending — the curve matches the Budget summary, which excludes them.
  var incomeCategoryIDs = Set<UUID>()
  for group in month.groups where group.isIncomeGroup {
    incomeCategoryIDs.formUnion(group.categories.map(\.id))
  }
  // Spend per day (event-sourced, same exclusions as the summary).
  var perDay = Array(repeating: 0, count: daysInMonth + 1)
  // Spend per day, dated directly from the register (same exclusions as
  // the summary: transfers are movement, opening markers are baselines).
  // Ordinary rows count whole; split parents fan out per child (exactly
  // the store's `bumpSpent` rule). Three intentional divergences from the
  // Budget summary number: deleted categories take their folded spent
  // with them (the register still dates it), the expunge ledger is
  // undated by construction, and trashed rows are excluded (only alive
  // rows date) while the summary keeps their folded spend — the curve is
  // a pace guide, the summary stays authoritative. Pinned by
  // `testPaceTrashDivergencePinsFormula`:
  // `curve.last + trashedSpend == summarySpent`.
  for tx in transactions where tx.isAlive {
    let comps = calendar.dateComponents([.year, .month, .day], from: tx.date)
    guard comps.year == parts[0], comps.month == parts[1],
      let day = comps.day, (1...daysInMonth).contains(day)
    else { continue }
    if tx.isSplit {
      guard tx.transferID == nil, !tx.isOpeningBalance else { continue }
      perDay[day] += (tx.splits ?? []).reduce(0) { sum, child in
        guard let cid = child.categoryID else { return sum + child.amountCents }
        return incomeCategoryIDs.contains(cid) ? sum : sum + child.amountCents
      }
      continue
    }
    guard !tx.isOpeningBalance, tx.transferID == nil else { continue }
    if let cid = tx.categoryID, incomeCategoryIDs.contains(cid) { continue }
    perDay[day] += tx.amountCents
  }
  var running = 0
  return (1...daysInMonth).map { day in
    running += perDay[day]
    let pace = planned * day / daysInMonth
    return PacePoint(
      day: day, spentCumulative: running, paceCumulative: pace,
      daysInMonth: daysInMonth)
  }
}

/// Category breakdown row (plan 14 §4.2): spent + share, income vs expense
/// split. Pure.
public struct BreakdownRow: Equatable {
  public var id: UUID?
  public var name: String
  public var spent: Int
  public var share: Double
  public var isIncome: Bool
}

/// Category breakdown over expense + income groups. Income rows show money
/// IN (received wording upstream); expense rows show spend. Pure.
public func categoryBreakdown(month: BudgetMonth) -> (income: [BreakdownRow], expense: [BreakdownRow]) {
  var income: [BreakdownRow] = []
  var expense: [BreakdownRow] = []
  for group in month.groups {
    if group.isIncomeGroup {
      for cat in group.categories {
        income.append(
          BreakdownRow(id: cat.id, name: cat.name, spent: cat.spent, share: 0, isIncome: true))
      }
    } else {
      for cat in group.categories {
        expense.append(
          BreakdownRow(id: cat.id, name: cat.name, spent: cat.spent, share: 0, isIncome: false))
      }
    }
  }
  let incomeTotal = income.reduce(0) { $0 + $1.spent }
  let expenseTotal = expense.reduce(0) { $0 + $1.spent }
  income = income.map { row in
    BreakdownRow(
      id: row.id, name: row.name, spent: row.spent,
      share: incomeTotal > 0 ? Double(row.spent) / Double(incomeTotal) : 0,
      isIncome: true)
  }
  .sorted(by: { $0.spent > $1.spent })
  expense = expense.map { row in
    BreakdownRow(
      id: row.id, name: row.name, spent: row.spent,
      share: expenseTotal > 0 ? Double(row.spent) / Double(expenseTotal) : 0,
      isIncome: false)
  }
  .sorted(by: { $0.spent > $1.spent })
  return (income, expense)
}

/// Payee leaderboard row (plan 14 §4.3): top merchants with
/// default-category chips. Income-group activity is excluded (money in,
/// never spend — the breakdown's "Income in" section owns those rows).
/// Pure.
public struct PayeeLeaderRow: Equatable {
  public var payeeID: UUID
  public var name: String
  public var spent: Int
  public var transactionCount: Int
  public var defaultCategoryName: String?
}

/// Top payees by alive, non-opening, non-transfer, non-income spend. Pure.
public func payeeLeaderboard(
  transactions: [BudgetTransaction],
  payees: [Payee],
  incomeCategoryIDs: Set<UUID>,
  categoryName: (UUID?) -> String?,
  limit: Int = 8
) -> [PayeeLeaderRow] {
  var totals: [UUID: (spent: Int, count: Int)] = [:]
  var names: [UUID: String] = [:]
  for tx in transactions {
    guard tx.isAlive, !tx.isOpeningBalance, tx.transferID == nil,
      let pid = tx.payeeID
    else { continue }
    // Count signed spend as the register shows it. Income-group rows and
    // children never rank (see above).
    let amount: Int
    if let splits = tx.splits, !splits.isEmpty {
      amount = splits.reduce(0) { sum, child in
        guard let cid = child.categoryID else { return sum + child.amountCents }
        return incomeCategoryIDs.contains(cid) ? sum : sum + child.amountCents
      }
      if amount == 0 { continue }
    } else {
      if let cid = tx.categoryID, incomeCategoryIDs.contains(cid) { continue }
      amount = tx.amountCents
    }
    totals[pid, default: (0, 0)].spent += amount
    totals[pid, default: (0, 0)].count += 1
    names[pid] = tx.payee
  }
  let byID = Dictionary(uniqueKeysWithValues: payees.map { ($0.id, $0) })
  return totals
    .sorted(by: { $0.value.spent > $1.value.spent })
    .prefix(limit)
    .map { pid, agg in
      let row = byID[pid]
      return PayeeLeaderRow(
        payeeID: pid,
        name: row?.name ?? names[pid] ?? "Unknown",
        spent: agg.spent,
        transactionCount: agg.count,
        defaultCategoryName: row?.defaultCategoryID.flatMap(categoryName))
    }
}

/// Trend/spark load plan (plan 14 review P0-1): the live month key and the
/// reload (dedupe) key are different values — the reload key is
/// `"monthKey#indexVersion"` (composite, never a valid month) while rows,
/// snapshot opens, and trend points are keyed by the REAL month key.
/// Pure for testing: every returned key must satisfy
/// `SyncEngine.isValidMonthKey`, and the live month appears exactly once.
public func insightsTrendKeys(sortedKeys: [String], liveKey: String) -> [String] {
  var keys = Array(sortedKeys.suffix(6))
  if !keys.contains(liveKey) { keys.append(liveKey) }
  return keys.sorted()
}

// MARK: - Age-of-Money + Buffer Score (plan 04 §3)
//
// Gamified Rule-4 health: FIFO age of the last-10 *cash* outflows
// (credit-card spend excluded, card PAYMENTS included) plus the
// Next-Month Funded % (held-for-next-month ÷ next month need). Pure
// selectors — no persistence, no envelopes.

/// Cash outflows eligible for Age-of-Money (plan 04 §3): alive,
/// non-opening, non-transfer rows with positive amounts, outside income
/// categories (money IN never ages), and outside credit-card spend accounts
/// (swiping plastic is not cash leaving; the later card PAYMENT — a
/// transfer leg — counts, because cash really left). Transfer legs count
/// ONLY when the leg or its counterparty is a credit-card account
/// (`accountID`/`transferAccountID` in `creditSpendAccountIDs`): a card
/// payment (checking → card) ages as cash spent, while a savings transfer
/// (checking → savings, neither side a card) does not. Split parents count by
/// their eligible (non-income) children — never the parent total, which
/// would double-count an income share as spent. Split + transfer parents are
/// dropped (early-return `false`): a split card-payment therefore does not
/// age — a documented limitation that keeps the selector strict rather than
/// guessing which child paid the card.
public func cashOutflowsForAoM(
  transactions: [BudgetTransaction],
  incomeCategoryIDs: Set<UUID>,
  creditSpendAccountIDs: Set<UUID>
) -> [BudgetTransaction] {
  transactions.filter { tx in
    guard tx.isAlive, !tx.isOpeningBalance, tx.amountCents > 0 else {
      return false
    }
    // Transfer legs: only card payments age. Either side being a card
    // marks the cash movement as a payment toward card debt; any other
    // transfer (savings, checking-to-checking) is movement, never spend.
    if tx.transferID != nil {
      // Split + transfer: dropped (see docstring) — never guess.
      if let splits = tx.splits, !splits.isEmpty { return false }
      let legIsCard =
        (tx.accountID.map { creditSpendAccountIDs.contains($0) } ?? false)
      let counterpartyIsCard =
        (tx.transferAccountID.map { creditSpendAccountIDs.contains($0) } ?? false)
      return legIsCard || counterpartyIsCard
    }
    // Split parents fan out like the pace curve: a split counts when any
    // cash-expense share exists (conservative inclusion — the cash did
    // leave); the aged dollars come from the children (see
    // `outflowCashCents`), never the parent total.
    if let splits = tx.splits, !splits.isEmpty {
      return outflowCashCents(tx, incomeCategoryIDs: incomeCategoryIDs) > 0
    }
    if let cid = tx.categoryID, incomeCategoryIDs.contains(cid) { return false }
    // Ordinary card spend is excluded (swiping plastic is not cash leaving).
    // Transfer legs already returned above — card payments count there.
    if let account = tx.accountID, creditSpendAccountIDs.contains(account) {
      return false
    }
    return true
  }
}

/// Spendable cash dollars in one outflow row (plan 04 §2 P2): split parents
/// contribute only their eligible (positive, non-income) children — the
/// parent total would double-count an income share as if it were spent.
/// Ordinary rows contribute their whole amount.
private func outflowCashCents(
  _ tx: BudgetTransaction, incomeCategoryIDs: Set<UUID>
) -> Int {
  guard let splits = tx.splits, !splits.isEmpty else { return tx.amountCents }
  return splits.reduce(0) { sum, child in
    guard child.amountCents > 0 else { return sum }
    guard let cid = child.categoryID else { return sum + child.amountCents }
    return incomeCategoryIDs.contains(cid) ? sum : sum + child.amountCents
  }
}

/// Income dollars in one inflow row: split parents contribute only their
/// eligible (positive, income-category) children, mirroring
/// `outflowCashCents`. Ordinary rows contribute their whole amount.
private func inflowCashCents(
  _ tx: BudgetTransaction, incomeCategoryIDs: Set<UUID>
) -> Int {
  guard let splits = tx.splits, !splits.isEmpty else { return tx.amountCents }
  return splits.reduce(0) { sum, child in
    guard let cid = child.categoryID, child.amountCents > 0,
      incomeCategoryIDs.contains(cid)
    else { return sum }
    return sum + child.amountCents
  }
}

/// FIFO Age-of-Money in days (plan 04 §3): match the most recent `limit`
/// cash outflows against prior inflows (income-category receipts, oldest
/// dollars spent first); each outflow dollar's age is
/// `outflowDate − inflowDate`. Returns the dollar-weighted mean age, or
/// `nil` when there is nothing to age (no outflows, or no prior inflows —
/// brand-new budgets read "not enough history" instead of 0d).
///
/// Inflows = alive, non-opening, non-transfer, positive-amount rows in
/// income categories. Unmatched outflow dollars (spent before any recorded
/// income) are ignored, not zero-aged.
public func ageOfMoneyDays(
  transactions: [BudgetTransaction],
  incomeCategoryIDs: Set<UUID>,
  creditSpendAccountIDs: Set<UUID>,
  asOf: Date = Date(),
  limit: Int = 10
) -> Double? {
  let inflows = transactions.filter { tx in
    guard tx.isAlive, !tx.isOpeningBalance, tx.transferID == nil,
      tx.amountCents > 0, tx.date <= asOf
    else { return false }
    if let splits = tx.splits, !splits.isEmpty {
      return inflowCashCents(tx, incomeCategoryIDs: incomeCategoryIDs) > 0
    }
    guard let cid = tx.categoryID else { return false }
    return incomeCategoryIDs.contains(cid)
  }.map { (date: $0.date, cents: Double(inflowCashCents($0, incomeCategoryIDs: incomeCategoryIDs))) }
    .sorted(by: { $0.date < $1.date })
  let outflows = cashOutflowsForAoM(
    transactions: transactions, incomeCategoryIDs: incomeCategoryIDs,
    creditSpendAccountIDs: creditSpendAccountIDs
  ).filter { $0.date <= asOf }
    .sorted(by: { $0.date > $1.date })
    .prefix(max(limit, 0))
  guard !outflows.isEmpty, !inflows.isEmpty else { return nil }
  // FIFO from the OLDEST inflow: walk outflows oldest-first so early
  // spending matches early income (standard queue discipline).
  var queue = inflows
  var head = 0
  var agedCents = 0.0
  var weightedDays = 0.0
  for outflow in outflows.sorted(by: { $0.date < $1.date }) {
    // Split parents age only their eligible children (see above) — the
    // parent total would double-count an income share as spent.
    var need = Double(outflowCashCents(outflow, incomeCategoryIDs: incomeCategoryIDs))
    while need > 0, head < queue.count {
      if queue[head].cents <= 0 { head += 1; continue }
      let take = min(need, queue[head].cents)
      let days = outflow.date.timeIntervalSince(queue[head].date) / 86_400.0
      weightedDays += take * max(days, 0)
      agedCents += take
      queue[head].cents -= take
      need -= take
      if queue[head].cents <= 0 { head += 1 }
    }
  }
  guard agedCents > 0 else { return nil }
  return weightedDays / agedCents
}

/// Next-Month Funded % (plan 04 §3): held-for-next-month ÷ next month need,
/// clamped to 0...1. `needCents <= 0` reads as fully funded when anything is
/// held, else 0 (no need, no progress).
public func nextMonthFundedPercent(heldCents: Int, needCents: Int) -> Double {
  guard needCents > 0 else { return heldCents > 0 ? 1.0 : 0.0 }
  return min(max(Double(heldCents) / Double(needCents), 0), 1)
}

/// Streak-nudge copy (plan 04 §3): the local notification encourages the
/// next logged day. Pure so tests pin the wording.
public func streakNudgeBody(streakDays: Int) -> String {
  if streakDays <= 0 {
    return "Log today's spending to start your streak — small steps, funded months."
  }
  if streakDays == 1 {
    return "1 day logged! Keep it going — tomorrow makes it a streak."
  }
  return "\(streakDays) days in a row! Log today to keep the streak alive."
}

/// Current month key (`YYYY-MM`) off the device clock. The pace card reads
/// "today" only for this month; other months pin to the final day.
public func currentMonthKey(now: Date = Date(), calendar: Calendar = .current) -> String {
  let comps = calendar.dateComponents([.year, .month], from: now)
  return String(format: "%04d-%02d", comps.year ?? 0, comps.month ?? 0)
}

/// One month of the planned-vs-spent trend (plan 14 §4.3): read from cached
/// month snapshots without opening them all (the caller loads summaries).
/// Pure.
public struct TrendPoint: Equatable {
  public var monthKey: String
  public var planned: Int
  public var spent: Int

  public init(monthKey: String, planned: Int, spent: Int) {
    self.monthKey = monthKey
    self.planned = planned
    self.spent = spent
  }
}

/// Trend parity: each point equals that month's Budget-tab numbers
/// (totalPlanned + summary spent). Pure.
public func trendPoints(
  months: [(monthKey: String, month: BudgetMonth, transactions: [BudgetTransaction], expunged: Int)]
) -> [TrendPoint] {
  months.map { row in
    TrendPoint(
      monthKey: row.monthKey,
      planned: EnvelopeMath.totalPlanned(row.month),
      spent: EnvelopeMath.totalSpentIncludingUnassigned(
        row.month, transactions: row.transactions) + row.expunged)
  }
  .sorted(by: { $0.monthKey < $1.monthKey })
}

// MARK: - Reflect Lite (plan 04 §1)
//
// Offline, on-device selectors for the Reflect dashboard: spending donut vs
// prev/avg/budgeted, 6-month income-vs-spend, net-worth line (on/off-budget
// split — the toggle is view state), on-budget cash flow, burn-rate forecast
// with overspend-risk nudge, goal projection from fund targets, custom
// reports (Mode × Split × Flow), CSV export, and Year-in-Review.
//
// Combined Reflect + debt/AoM lane (plan 04 §1 + §2 + §3): this file owns
// both the forecast-display selectors (`BurnRateNudge`/`burnRateNudge`,
// `GoalProjection`/`projectGoal`) and the Age-of-Money/Buffer-Score math
// (`cashOutflowsForAoM`, `ageOfMoneyDays`, `nextMonthFundedPercent`,
// `streakNudgeBody`); the debt payoff engine (`Loan`, `DebtStrategy`,
// `DebtPayoffPlan`) lives in Models.swift. No separate forecast module:
// `BurnRateNudge` supersedes the earlier `forecastSpend` sketch.
// This file stays persistence-free: every input is caller-supplied, every
// output is a value.

/// Normalized category/group lookup key across month snapshots (plan 04 §1):
/// month files mint fresh category ids, so history joins match on a trimmed,
/// case-folded name — the same rule as the income-group convention.
public func reflectNameKey(_ name: String) -> String {
  name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
}

/// "2026-12" → "Dec". Public so the new Reflect cards share one label rule.
public func monthKeyShortLabel(_ monthKey: String) -> String {
  let parts = monthKey.split(separator: "-").compactMap { Int($0) }
  guard parts.count == 2 else { return monthKey }
  let comps = DateComponents(year: parts[0], month: parts[1])
  guard let date = Calendar.current.date(from: comps) else { return monthKey }
  return date.formatted(.dateTime.month(.abbreviated))
}

/// Month key ("YYYY-MM") for a register date. Pure.
public func monthKeyForDate(_ date: Date, calendar: Calendar = .current) -> String {
  let comps = calendar.dateComponents([.year, .month], from: date)
  return String(format: "%04d-%02d", comps.year ?? 0, comps.month ?? 0)
}

// MARK: - Spending donut vs prev/avg/budgeted

/// One donut slice: this month's spend against last month, the trailing
/// average, and the budgeted (planned) amount. Pure.
public struct DonutComparisonRow: Equatable, Identifiable {
  public var id: UUID?
  public var name: String
  /// This month's category spend (the Budget-tab number).
  public var spent: Int
  /// Budgeted amount (planned).
  public var planned: Int
  /// Same-named category spend last month (0 when absent/renamed).
  public var prevSpent: Int
  /// Average monthly spend over the provided history (0 when absent).
  public var avgSpent: Int
  /// Share of this month's total expense spend (0 when nothing spent).
  public var share: Double

  public init(
    id: UUID?, name: String, spent: Int, planned: Int,
    prevSpent: Int = 0, avgSpent: Int = 0, share: Double = 0
  ) {
    self.id = id
    self.name = name
    self.spent = spent
    self.planned = planned
    self.prevSpent = prevSpent
    self.avgSpent = avgSpent
    self.share = share
  }
}

/// Average monthly category spend keyed by `reflectNameKey` over the provided
/// history months (absent months count as zero — the average is over ALL
/// provided months, so a new category ramps up honestly). Pure.
public func averageCategorySpend(months: [BudgetMonth]) -> [String: Int] {
  guard !months.isEmpty else { return [:] }
  var totals: [String: Int] = [:]
  for month in months {
    for group in month.groups where !group.isIncomeGroup {
      for cat in group.categories {
        totals[reflectNameKey(cat.name), default: 0] += cat.spent
      }
    }
  }
  return totals.mapValues { $0 / months.count }
}

/// Spending donut for the current month (expense groups only): each row pins
/// `spent` to the Budget-tab category number, `planned` to the budgeted
/// amount, `prevSpent` to the same-named previous-month category, and
/// `avgSpent` to the trailing-average lookup. Sorted by spend descending.
/// Parity: Σ spent == `EnvelopeMath.totalSpent(month)`. Pure.
public func spendingDonutComparison(
  current: BudgetMonth,
  previous: BudgetMonth?,
  averages: [String: Int] = [:]
) -> [DonutComparisonRow] {
  var prevByName: [String: Int] = [:]
  if let previous {
    for group in previous.groups where !group.isIncomeGroup {
      for cat in group.categories {
        prevByName[reflectNameKey(cat.name), default: 0] += cat.spent
      }
    }
  }
  var rows: [DonutComparisonRow] = []
  for group in current.groups where !group.isIncomeGroup {
    for cat in group.categories {
      let key = reflectNameKey(cat.name)
      rows.append(DonutComparisonRow(
        id: cat.id, name: cat.name, spent: cat.spent, planned: cat.planned,
        prevSpent: prevByName[key, default: 0], avgSpent: averages[key, default: 0],
        share: 0))
    }
  }
  let total = rows.reduce(0) { $0 + $1.spent }
  return rows
    .map { row in
      DonutComparisonRow(
        id: row.id, name: row.name, spent: row.spent, planned: row.planned,
        prevSpent: row.prevSpent, avgSpent: row.avgSpent,
        share: total > 0 ? Double(row.spent) / Double(total) : 0)
    }
    .sorted(by: { $0.spent > $1.spent })
}

// MARK: - Income vs spend + on-budget cash flow

/// One month of income-vs-spend bars (plan 04 §1): `income` is received money
/// (income-group category spend — the Budget tab's "Income in" number),
/// `spend` is the Budget-tab summary number (planned spend + unassigned +
/// expunged). Pure.
public struct IncomeSpendPoint: Equatable {
  public var monthKey: String
  public var income: Int
  public var spend: Int

  public init(monthKey: String, income: Int, spend: Int) {
    self.monthKey = monthKey
    self.income = income
    self.spend = spend
  }
}

/// Income received per month: Σ income-group category spend (money IN).
/// Parity: equals the "Income in" breakdown section total. Pure.
public func monthIncomeReceived(month: BudgetMonth) -> Int {
  month.groups.filter(\.isIncomeGroup).flatMap(\.categories).reduce(0) { $0 + $1.spent }
}

/// 6-month income-vs-spend trend. `spend` pins to `trendPoints` exactly
/// (same inputs, same math); `income` pins to `monthIncomeReceived`.
/// Sorted by month key. Pure.
public func incomeVsSpend(
  months: [(monthKey: String, month: BudgetMonth, transactions: [BudgetTransaction], expunged: Int)]
) -> [IncomeSpendPoint] {
  months.map { row in
    IncomeSpendPoint(
      monthKey: row.monthKey,
      income: monthIncomeReceived(month: row.month),
      spend: EnvelopeMath.totalSpentIncludingUnassigned(
        row.month, transactions: row.transactions) + row.expunged)
  }
  .sorted(by: { $0.monthKey < $1.monthKey })
}

/// Split-aware register amounts for one transaction: income-group slices vs
/// expense slices (nil-category slices are expense/unassigned). Returns
/// (income, expense); either may be zero. Transfer/opening/trashed rows
/// contribute nothing — the caller filters liveness. Pure.
public func registerSliceAmounts(
  _ tx: BudgetTransaction, incomeCategoryIDs: Set<UUID>
) -> (income: Int, expense: Int) {
  guard tx.isAlive, !tx.isOpeningBalance, tx.transferID == nil else { return (0, 0) }
  if tx.isSplit {
    var income = 0, expense = 0
    for child in tx.splits ?? [] {
      if let cid = child.categoryID, incomeCategoryIDs.contains(cid) {
        income += child.amountCents
      } else {
        expense += child.amountCents
      }
    }
    return (income, expense)
  }
  if let cid = tx.categoryID, incomeCategoryIDs.contains(cid) {
    return (tx.amountCents, 0)
  }
  return (0, tx.amountCents)
}

/// One month of on-budget cash flow (plan 04 §1): dated register money in vs
/// out, off-budget account rows excluded. Like the pace curve this is a dated
/// guide, not the summary: trashed rows are excluded (their spend stays
/// folded in the summary — see the pace-curve divergence note), transfers
/// and opening markers are excluded, and undated expunged cents ride on the
/// outflow as on-budget by construction. Pure.
public struct CashFlowPoint: Equatable {
  public var monthKey: String
  public var inflow: Int
  public var outflow: Int
  public var net: Int { inflow - outflow }

  public init(monthKey: String, inflow: Int, outflow: Int) {
    self.monthKey = monthKey
    self.inflow = inflow
    self.outflow = outflow
  }
}

/// On-budget cash flow for one month's register. Rows on off-budget accounts
/// are excluded wholesale (a split parent counts by its own `accountID`;
/// unassigned `nil`-account rows are on-budget legacy and count). Pure.
public func monthCashFlow(
  transactions: [BudgetTransaction],
  incomeCategoryIDs: Set<UUID>,
  offBudgetAccountIDs: Set<UUID>,
  expunged: Int = 0
) -> (inflow: Int, outflow: Int) {
  var inflow = 0, outflow = 0
  for tx in transactions {
    if let accountID = tx.accountID, offBudgetAccountIDs.contains(accountID) { continue }
    let (income, expense) = registerSliceAmounts(tx, incomeCategoryIDs: incomeCategoryIDs)
    inflow += income
    outflow += expense
  }
  return (inflow, outflow + expunged)
}

/// Cash-flow trend over month rows (each row carries its own month's id sets —
/// month files mint fresh category ids). Sorted by month key. Pure.
public func cashFlowTrend(
  months: [(
    monthKey: String, transactions: [BudgetTransaction],
    incomeCategoryIDs: Set<UUID>, offBudgetAccountIDs: Set<UUID>, expunged: Int
  )]
) -> [CashFlowPoint] {
  months.map { row in
    let (inflow, outflow) = monthCashFlow(
      transactions: row.transactions, incomeCategoryIDs: row.incomeCategoryIDs,
      offBudgetAccountIDs: row.offBudgetAccountIDs, expunged: row.expunged)
    return CashFlowPoint(monthKey: row.monthKey, inflow: inflow, outflow: outflow)
  }
  .sorted(by: { $0.monthKey < $1.monthKey })
}

// MARK: - Net worth (on/off-budget split; toggle is view state)

/// One account's month-end holding for the net-worth line.
public struct NetWorthHolding: Equatable {
  public var isOffBudget: Bool
  public var balance: Int

  public init(isOffBudget: Bool, balance: Int) {
    self.isOffBudget = isOffBudget
    self.balance = balance
  }
}

/// One month of net worth: the selector always computes BOTH legs so the
/// off-budget toggle never reloads — the view picks which line to draw.
/// Pure.
public struct NetWorthPoint: Equatable {
  public var monthKey: String
  public var onBudget: Int
  public var offBudget: Int
  public var combined: Int { onBudget + offBudget }

  public init(monthKey: String, onBudget: Int, offBudget: Int) {
    self.monthKey = monthKey
    self.onBudget = onBudget
    self.offBudget = offBudget
  }
}

/// Net-worth line over month rows. Sorted by month key. Pure.
public func netWorthTrend(
  months: [(monthKey: String, holdings: [NetWorthHolding])]
) -> [NetWorthPoint] {
  months.map { row in
    NetWorthPoint(
      monthKey: row.monthKey,
      onBudget: row.holdings.filter { !$0.isOffBudget }.reduce(0) { $0 + $1.balance },
      offBudget: row.holdings.filter(\.isOffBudget).reduce(0) { $0 + $1.balance })
  }
  .sorted(by: { $0.monthKey < $1.monthKey })
}

// MARK: - Burn-rate forecast + goal projection

/// Burn-rate nudge for the live month (plan 04 §1): "at this pace you'll be
/// $X over". Historical note: this supersedes the earlier `forecastSpend`
/// sketch — the nudge adds the budget-crossing day (`overByDay`) that powers
/// the "over by the 24th" copy. Pure.
public struct BurnRateNudge: Equatable {
  /// Projected month-end total at the current daily pace.
  public var projectedTotal: Int
  /// Projected minus planned (positive = over budget).
  public var overBy: Int
  /// Average spend per elapsed day.
  public var burnDaily: Double
  /// Trailing average daily spend for the variance comparison.
  public var averageDaily: Double
  /// `burnDaily − averageDaily` (+ = spending hotter than usual).
  public var varianceVsAverage: Double
  /// True when the projection exceeds planned (shows the nudge).
  public var overspendRisk: Bool
  /// Day of month the pace line crosses planned (`nil` when it never does).
  public var overByDay: Int?

  public init(
    projectedTotal: Int, overBy: Int, burnDaily: Double, averageDaily: Double,
    varianceVsAverage: Double, overspendRisk: Bool, overByDay: Int? = nil
  ) {
    self.projectedTotal = projectedTotal
    self.overBy = overBy
    self.burnDaily = burnDaily
    self.averageDaily = averageDaily
    self.varianceVsAverage = varianceVsAverage
    self.overspendRisk = overspendRisk
    self.overByDay = overByDay
  }
}

/// Forecast month-end spend from the current pace.
///
/// - `spentToDate`: expense spend so far (the Budget summary number).
/// - `plannedTotal`: month planned (prorated evenly, like the pace line).
/// - `elapsedDays`/`daysInMonth`: 1-based day count and month length.
/// - `averageDaily`: trailing average daily spend (0 = unknown, variance 0).
/// Pure.
public func burnRateNudge(
  spentToDate: Int,
  plannedTotal: Int,
  elapsedDays: Int,
  daysInMonth: Int,
  averageDaily: Double = 0
) -> BurnRateNudge {
  let elapsed = max(elapsedDays, 1)
  let length = max(daysInMonth, 1)
  let daily = Double(spentToDate) / Double(elapsed)
  let projected = Int((daily * Double(length)).rounded())
  let over = projected - plannedTotal
  // First day the pace line reaches planned: ceil(planned / daily).
  // `nil` when the pace never gets there (or nothing spent yet).
  var crossDay: Int?
  if daily > 0, plannedTotal > 0 {
    let day = Int(ceil(Double(plannedTotal) / daily))
    crossDay = day <= length ? day : nil
  }
  return BurnRateNudge(
    projectedTotal: projected,
    overBy: over,
    burnDaily: daily,
    averageDaily: averageDaily,
    varianceVsAverage: averageDaily > 0 ? daily - averageDaily : 0,
    overspendRisk: projected > plannedTotal,
    overByDay: crossDay)
}

/// Goal projection from a fund target (plan 04 §1: targets + schedules feed
/// the inputs; the math stays input-agnostic). Pure.
public struct GoalProjection: Equatable {
  /// Whole months to reach the target at the current monthly pace.
  /// `nil` = no pace (never at this rate); 0 = already funded.
  public var monthsToGoal: Int?
  public var isFunded: Bool
  public var remaining: Int

  public init(monthsToGoal: Int?, isFunded: Bool, remaining: Int) {
    self.monthsToGoal = monthsToGoal
    self.isFunded = isFunded
    self.remaining = remaining
  }
}

/// Months to fund `targetCents` given `savedCents` and a `monthlyCents` pace.
/// Pure.
public func projectGoal(
  targetCents: Int, savedCents: Int, monthlyCents: Int
) -> GoalProjection {
  let remaining = targetCents - savedCents
  guard remaining > 0 else {
    return GoalProjection(monthsToGoal: 0, isFunded: true, remaining: 0)
  }
  guard monthlyCents > 0 else {
    return GoalProjection(monthsToGoal: nil, isFunded: false, remaining: remaining)
  }
  return GoalProjection(
    monthsToGoal: Int(ceil(Double(remaining) / Double(monthlyCents))),
    isFunded: false, remaining: remaining)
}

// MARK: - Custom reports (Mode × Split × Flow)

/// Report mode: one total per value, or a per-month series (AQL-equivalent
/// over the local register).
public enum ReportMode: String, Codable, CaseIterable, Equatable {
  case total
  case overTime
}

/// Split dimension: what each row groups by.
public enum ReportSplit: String, Codable, CaseIterable, Equatable {
  case category
  case group
  case payee
  case account
  case month
}

/// Flow: payments (money out), deposits (money in), or net (in − out).
public enum ReportFlow: String, Codable, CaseIterable, Equatable {
  case payments
  case deposits
  case net
}

/// A custom report definition. Codable so saved reports persist.
public struct ReportSpec: Codable, Equatable {
  public var mode: ReportMode
  public var split: ReportSplit
  public var flow: ReportFlow

  public init(mode: ReportMode = .total, split: ReportSplit = .category, flow: ReportFlow = .payments) {
    self.mode = mode
    self.split = split
    self.flow = flow
  }
}

/// One month bucket inside an over-time row.
public struct ReportMonthlyBucket: Equatable {
  public var monthKey: String
  public var total: Int
  /// Transactions contributing to THIS month (vs `ReportRow.count`, the
  /// row total across all months).
  public var count: Int

  public init(monthKey: String, total: Int, count: Int = 0) {
    self.monthKey = monthKey
    self.total = total
    self.count = count
  }
}

/// One report row: the total plus, in over-time mode, the per-month series
/// (`total` always equals Σ monthly there). `count` is the number of
/// contributing transactions (a split parent counts once per row it touches).
public struct ReportRow: Equatable, Identifiable {
  public var id: String { key }
  public var key: String
  public var label: String
  public var total: Int
  public var count: Int
  public var monthly: [ReportMonthlyBucket]

  public init(key: String, label: String, total: Int, count: Int, monthly: [ReportMonthlyBucket] = []) {
    self.key = key
    self.label = label
    self.total = total
    self.count = count
    self.monthly = monthly
  }
}

/// Lookup context for report labels. Unresolvable ids fall back to
/// "Unassigned" (nil category) / "Unknown" (deleted rows).
public struct ReportContext {
  public var incomeCategoryIDs: Set<UUID>
  public var categoryNames: [UUID: String]
  public var categoryGroups: [UUID: String]
  public var payeeNames: [UUID: String]
  public var accountNames: [UUID: String]

  public init(
    incomeCategoryIDs: Set<UUID> = [],
    categoryNames: [UUID: String] = [:],
    categoryGroups: [UUID: String] = [:],
    payeeNames: [UUID: String] = [:],
    accountNames: [UUID: String] = [:]
  ) {
    self.incomeCategoryIDs = incomeCategoryIDs
    self.categoryNames = categoryNames
    self.categoryGroups = categoryGroups
    self.payeeNames = payeeNames
    self.accountNames = accountNames
  }
}

/// Run a custom report over the register (plan 04 §1: Mode Total/Time ×
/// Category/Group/Payee/Account/Month × Payment/Deposit/Net).
///
/// Register rules (shared with the pace curve): alive rows only, transfers
/// and opening markers excluded. Category/group splits fan split parents out
/// per child; payee/account/month splits read the transaction-level
/// flow-filtered amount. Sorted by total descending. Pure.
public func runReport(
  transactions: [BudgetTransaction],
  spec: ReportSpec,
  context: ReportContext,
  calendar: Calendar = .current
) -> [ReportRow] {
  // (rowKey → label, per-month amounts, per-month contributing tx ids,
  // row-wide contributing tx ids).
  var amounts: [String: (label: String, months: [String: Int], monthTxIDs: [String: Set<UUID>], txIDs: Set<UUID>)] = [:]
  func add(key: String, label: String, monthKey: String, amount: Int, txID: UUID) {
    guard amount != 0 else { return }
    var row = amounts[key] ?? (label, [:], [:], Set())
    row.months[monthKey, default: 0] += amount
    row.monthTxIDs[monthKey, default: []].insert(txID)
    row.txIDs.insert(txID)
    amounts[key] = row
  }
  func flowAmount(income: Int, expense: Int, flow: ReportFlow) -> Int {
    switch flow {
    case .payments: return expense
    case .deposits: return income
    case .net: return income - expense
    }
  }
  for tx in transactions {
    guard tx.isAlive, !tx.isOpeningBalance, tx.transferID == nil else { continue }
    let txMonthKey = monthKeyForDate(tx.date, calendar: calendar)
    switch spec.split {
    case .category, .group:
      // Slice-level: split children fan out per child category.
      let slices: [(UUID?, Int)]
      if tx.isSplit {
        slices = (tx.splits ?? []).map { ($0.categoryID, $0.amountCents) }
      } else {
        slices = [(tx.categoryID, tx.amountCents)]
      }
      for (categoryID, amount) in slices {
        let isIncome = categoryID.map(context.incomeCategoryIDs.contains) ?? false
        let value: Int
        switch spec.flow {
        case .payments: value = isIncome ? 0 : amount
        case .deposits: value = isIncome ? amount : 0
        case .net: value = isIncome ? amount : -amount
        }
        guard value != 0 else { continue }
        let (key, label): (String, String)
        if spec.split == .category {
          key = categoryID?.uuidString ?? "unassigned"
          label = categoryID.flatMap { context.categoryNames[$0] }
            ?? (categoryID == nil ? "Unassigned" : "Unknown")
        } else {
          let group = categoryID.flatMap { context.categoryGroups[$0] }
          key = "group:" + (group ?? (categoryID == nil ? "unassigned" : "unknown"))
          label = group ?? (categoryID == nil ? "Unassigned" : "Unknown")
        }
        add(key: key, label: label, monthKey: txMonthKey, amount: value, txID: tx.id)
      }
    case .payee, .account, .month:
      let (income, expense) = registerSliceAmounts(tx, incomeCategoryIDs: context.incomeCategoryIDs)
      let value = flowAmount(income: income, expense: expense, flow: spec.flow)
      guard value != 0 else { continue }
      // No `default` case: the outer switch already narrowed to these
      // three, and each maps explicitly (a future split must add a lane
      // here instead of crashing).
      let (key, label): (String, String)
      if spec.split == .payee {
        key = tx.payeeID?.uuidString ?? "payee:" + tx.payee
        label = tx.payeeID.flatMap { context.payeeNames[$0] } ?? tx.payee
      } else if spec.split == .account {
        key = tx.accountID?.uuidString ?? "unassigned"
        label = tx.accountID.flatMap { context.accountNames[$0] } ?? "No account"
      } else {
        key = txMonthKey
        label = monthKeyShortLabel(txMonthKey)
      }
      add(key: key, label: label, monthKey: txMonthKey, amount: value, txID: tx.id)
    }
  }
  return amounts.map { key, row in
    let monthly = spec.mode == .overTime
      ? row.months.map {
        ReportMonthlyBucket(
          monthKey: $0.key, total: $0.value,
          count: row.monthTxIDs[$0.key]?.count ?? 0)
      }
        .sorted(by: { $0.monthKey < $1.monthKey })
      : []
    let total = spec.mode == .overTime
      ? monthly.reduce(0) { $0 + $1.total }
      : row.months.values.reduce(0, +)
    return ReportRow(
      key: key, label: row.label, total: total, count: row.txIDs.count,
      monthly: monthly)
  }
  .sorted(by: { $0.total > $1.total })
}

/// CSV export for a report (plan 04 §1): cents-exact integers, quoted labels.
/// Over-time mode emits one line per (label, month); total mode one line per
/// label. Pure.
public func reportCSV(title: String, spec: ReportSpec, rows: [ReportRow]) -> String {
  func quote(_ s: String) -> String {
    "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
  }
  var lines = ["# \(title) — \(spec.mode.rawValue) × \(spec.split.rawValue) × \(spec.flow.rawValue)"]
  if spec.mode == .overTime {
    lines.append("Label,Month,Total (cents),Transactions")
    for row in rows {
      for bucket in row.monthly {
        lines.append("\(quote(row.label)),\(bucket.monthKey),\(bucket.total),\(bucket.count)")
      }
    }
  } else {
    lines.append("Label,Total (cents),Transactions")
    for row in rows {
      lines.append("\(quote(row.label)),\(row.total),\(row.count)")
    }
  }
  return lines.joined(separator: "\n") + "\n"
}

/// A report saved to the Reflect dashboard. Codable for UserDefaults.
public struct SavedReport: Codable, Equatable, Identifiable {
  public var id: UUID
  public var name: String
  public var spec: ReportSpec
  public var createdAt: Date

  public init(id: UUID = UUID(), name: String, spec: ReportSpec, createdAt: Date = Date()) {
    self.id = id
    self.name = name
    self.spec = spec
    self.createdAt = createdAt
  }
}

// MARK: - Year in Review (Spotify-style shareable)

/// One named total for the Year-in-Review card.
public struct YearReviewTop: Equatable {
  public var name: String
  public var total: Int

  public init(name: String, total: Int) {
    self.name = name
    self.total = total
  }
}

/// Year-in-Review summary (plan 04 §1): top-line stats for the shareable card.
/// Inputs are caller-aggregated so the selector stays a pure reduce;
/// `months` pins to `incomeVsSpend` points (same spend numbers as the
/// dashboard). Pure.
public struct YearReview: Equatable {
  public var year: Int
  public var monthsActive: Int
  public var totalSpent: Int
  public var totalIncome: Int
  /// (income − spend) / income; `nil` when nothing was received.
  public var savingsRate: Double?
  public var averageMonthlySpend: Int
  public var topCategory: YearReviewTop?
  public var topPayee: YearReviewTop?
  /// Lowest-spend active month ("your calmest month").
  public var calmestMonthKey: String?

  public init(
    year: Int, monthsActive: Int, totalSpent: Int, totalIncome: Int,
    savingsRate: Double?, averageMonthlySpend: Int,
    topCategory: YearReviewTop? = nil, topPayee: YearReviewTop? = nil,
    calmestMonthKey: String? = nil
  ) {
    self.year = year
    self.monthsActive = monthsActive
    self.totalSpent = totalSpent
    self.totalIncome = totalIncome
    self.savingsRate = savingsRate
    self.averageMonthlySpend = averageMonthlySpend
    self.topCategory = topCategory
    self.topPayee = topPayee
    self.calmestMonthKey = calmestMonthKey
  }
}

/// Build the Year-in-Review for `year` from dashboard-grade inputs.
/// `months` are `incomeVsSpend` points (any span — only `year` is kept);
/// category/payee totals are expense-side (name, spent) pairs. Pure.
public func yearInReview(
  year: Int,
  months: [IncomeSpendPoint],
  categoryTotals: [(name: String, total: Int)],
  payeeTotals: [(name: String, total: Int)]
) -> YearReview {
  let prefix = String(format: "%04d-", year)
  let active = months.filter {
    $0.monthKey.hasPrefix(prefix) && ($0.income != 0 || $0.spend != 0)
  }
  let spent = active.reduce(0) { $0 + $1.spend }
  let income = active.reduce(0) { $0 + $1.income }
  let topCat = categoryTotals.max(by: { $0.total < $1.total })
    .map { YearReviewTop(name: $0.name, total: $0.total) }
  let topPayee = payeeTotals.max(by: { $0.total < $1.total })
    .map { YearReviewTop(name: $0.name, total: $0.total) }
  return YearReview(
    year: year,
    monthsActive: active.count,
    totalSpent: spent,
    totalIncome: income,
    savingsRate: income > 0 ? Double(income - spent) / Double(income) : nil,
    averageMonthlySpend: active.isEmpty ? 0 : spent / active.count,
    topCategory: topCat,
    topPayee: topPayee,
    calmestMonthKey: active.min(by: { $0.spend < $1.spend })?.monthKey)
}

// MARK: - Reflect dashboard assembly

/// One month row for dashboard assembly: the snapshot plus that month's
/// derived account balances and account list (off-budget flags ride the
/// accounts). The view collects these in its snapshot loop (live month
/// reads directly, older months open on demand — same loop as the trend).
public struct ReflectMonthRow {
  public var monthKey: String
  public var month: BudgetMonth
  public var transactions: [BudgetTransaction]
  public var expunged: Int
  public var balances: [UUID: Int]
  public var accounts: [Account]

  public init(
    monthKey: String, month: BudgetMonth, transactions: [BudgetTransaction],
    expunged: Int, balances: [UUID: Int] = [:], accounts: [Account] = []
  ) {
    self.monthKey = monthKey
    self.month = month
    self.transactions = transactions
    self.expunged = expunged
    self.balances = balances
    self.accounts = accounts
  }
}

/// Goal inputs for the forecast card's projection line (plan 04 §1: the fund
/// target is the goal, unspent planned is saved, the trailing average
/// assignment is the pace). The view turns these into a `GoalProjection`
/// via `projectGoal` — the math stays in one tested place.
public struct FundGoalInput: Equatable {
  public var name: String
  public var target: Int
  public var saved: Int
  public var monthly: Int

  public init(name: String, target: Int, saved: Int, monthly: Int) {
    self.name = name
    self.target = target
    self.saved = saved
    self.monthly = monthly
  }
}

/// Everything the Reflect dashboard needs beyond trend/sparks, assembled in
/// one pure pass so the view, previews, and screenshot harness share it.
public struct ReflectDashboard: Equatable {
  public var incomeSpend: [IncomeSpendPoint]
  public var cashFlow: [CashFlowPoint]
  public var netWorth: [NetWorthPoint]
  public var historyMonths: [BudgetMonth]
  public var yearReview: YearReview?
  /// Trailing average daily spend over loaded months before the live one
  /// (0 when no history) — feeds the burn-rate variance comparison.
  public var averageDaily: Double
  /// Largest carryover fund in the live month (`nil` when no funds).
  public var fundGoal: FundGoalInput?

  public init(
    incomeSpend: [IncomeSpendPoint] = [],
    cashFlow: [CashFlowPoint] = [],
    netWorth: [NetWorthPoint] = [],
    historyMonths: [BudgetMonth] = [],
    yearReview: YearReview? = nil,
    averageDaily: Double = 0,
    fundGoal: FundGoalInput? = nil
  ) {
    self.incomeSpend = incomeSpend
    self.cashFlow = cashFlow
    self.netWorth = netWorth
    self.historyMonths = historyMonths
    self.yearReview = yearReview
    self.averageDaily = averageDaily
    self.fundGoal = fundGoal
  }
}

/// Income-group category ids for one month (fresh ids per file — callers pass
/// the row's own month). Pure.
public func incomeCategoryIDs(in month: BudgetMonth) -> Set<UUID> {
  month.groups.filter(\.isIncomeGroup).flatMap(\.categories).reduce(into: Set<UUID>()) {
    $0.insert($1.id)
  }
}

/// Off-budget account ids for one month's account list. Pure.
public func offBudgetAccountIDs(in accounts: [Account]) -> Set<UUID> {
  Set(accounts.filter { !$0.tombstone && $0.offBudget }.map(\.id))
}

/// Days in a "YYYY-MM" month (`nil` for malformed keys). Pure.
public func daysInMonthKey(_ monthKey: String, calendar: Calendar = .current) -> Int? {
  let parts = monthKey.split(separator: "-").compactMap { Int($0) }
  guard parts.count == 2,
    let start = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: 1)),
    let range = calendar.range(of: .day, in: .month, for: start)
  else { return nil }
  return range.count
}

/// Assemble the dashboard from loaded month rows. `liveKey` is the live
/// month (averages/trailing stats exclude it; the Year-in-Review year reads
/// its prefix). Pure.
public func assembleReflectDashboard(
  rows: [ReflectMonthRow], liveKey: String, calendar: Calendar = .current
) -> ReflectDashboard {
  let sorted = rows.sorted(by: { $0.monthKey < $1.monthKey })
  let trendRows = sorted.map { row in
    (
      monthKey: row.monthKey, month: row.month,
      transactions: row.transactions, expunged: row.expunged)
  }
  let incomeSpend = incomeVsSpend(months: trendRows)
  let cashFlow = cashFlowTrend(months: sorted.map { row in
    (
      monthKey: row.monthKey, transactions: row.transactions,
      incomeCategoryIDs: incomeCategoryIDs(in: row.month),
      offBudgetAccountIDs: offBudgetAccountIDs(in: row.accounts),
      expunged: row.expunged)
  })
  let netWorth = netWorthTrend(months: sorted.map { row in
    (
      monthKey: row.monthKey,
      holdings: row.accounts.filter { !$0.tombstone }.map { account in
        NetWorthHolding(
          isOffBudget: account.offBudget,
          balance: row.balances[account.id] ?? 0)
      })
  })
  let historyMonths = sorted.map(\.month)
  // Trailing average daily spend (prior loaded months only).
  var dailySamples: [Double] = []
  for point in incomeSpend where point.monthKey != liveKey {
    if let days = daysInMonthKey(point.monthKey, calendar: calendar), days > 0 {
      dailySamples.append(Double(point.spend) / Double(days))
    }
  }
  let averageDaily = dailySamples.isEmpty
    ? 0 : dailySamples.reduce(0, +) / Double(dailySamples.count)
  // Year-in-Review for the live month's year.
  let year = Int(liveKey.prefix(4)) ?? 0
  let yearPrefix = String(format: "%04d-", year)
  let yearRows = sorted.filter { $0.monthKey.hasPrefix(yearPrefix) }
  let yearReview: YearReview?
  if yearRows.isEmpty {
    yearReview = nil
  } else {
    var categoryTotals: [String: (display: String, total: Int)] = [:]
    for row in yearRows {
      for group in row.month.groups where !group.isIncomeGroup {
        for cat in group.categories {
          let key = reflectNameKey(cat.name)
          var entry = categoryTotals[key] ?? (cat.name, 0)
          entry.total += cat.spent
          categoryTotals[key] = entry
        }
      }
    }
    var payeeTotals: [String: (display: String, total: Int)] = [:]
    for row in yearRows {
      let incomeIDs = incomeCategoryIDs(in: row.month)
      for tx in row.transactions {
        let (_, expense) = registerSliceAmounts(tx, incomeCategoryIDs: incomeIDs)
        if expense > 0 {
          let key = reflectNameKey(tx.payee)
          var entry = payeeTotals[key] ?? (tx.payee, 0)
          entry.total += expense
          payeeTotals[key] = entry
        }
      }
    }
    yearReview = yearInReview(
      year: year,
      months: incomeSpend,
      categoryTotals: categoryTotals.map { (name: $0.value.display, total: $0.value.total) },
      payeeTotals: payeeTotals.map { (name: $0.value.display, total: $0.value.total) })
  }
  // Fund goal: largest carryover fund in the live month. `saved` is the
  // unspent planned (an estimate — prior rollover folds into planned);
  // `monthly` is the trailing average assignment for that fund name.
  var fundGoal: FundGoalInput?
  if let live = sorted.first(where: { $0.monthKey == liveKey }) {
    let funds = live.month.groups.filter { !$0.isIncomeGroup }
      .flatMap(\.categories).filter(\.carryover)
    if let fund = funds.max(by: { $0.planned < $1.planned }) {
      let key = reflectNameKey(fund.name)
      var plannedSamples: [Int] = []
      // Trailing average only: the live month is mid-flight, like above.
      for month in historyMonths where month.monthKey != liveKey {
        for group in month.groups where !group.isIncomeGroup {
          if let match = group.categories.first(where: { reflectNameKey($0.name) == key }) {
            plannedSamples.append(match.planned)
          }
        }
      }
      let monthly = plannedSamples.isEmpty
        ? fund.planned : plannedSamples.reduce(0, +) / plannedSamples.count
      fundGoal = FundGoalInput(
        name: fund.name, target: fund.planned,
        saved: max(fund.planned - fund.spent, 0), monthly: monthly)
    }
  }
  return ReflectDashboard(
    incomeSpend: incomeSpend,
    cashFlow: cashFlow,
    netWorth: netWorth,
    historyMonths: historyMonths,
    yearReview: yearReview,
    averageDaily: averageDaily,
    fundGoal: fundGoal)
}

// MARK: - Age-of-Money + Buffer Score (plan 04 §3)
//
// Gamified Rule-4 health: FIFO age of the last-10 *cash* outflows
// (credit-card spend excluded, card PAYMENTS included) plus the
// Next-Month Funded % (held-for-next-month ÷ next month need). Pure
// selectors — no persistence, no envelopes.

/// Cash outflows eligible for Age-of-Money (plan 04 §3): alive,
/// non-opening, non-transfer rows with positive amounts, outside income
/// categories (money IN never ages), and outside credit-card spend accounts
/// (swiping plastic is not cash leaving; the later card PAYMENT — a
/// transfer leg — counts, because cash really left). Split parents count by
/// their eligible (non-income) children — never the parent total, which
/// would double-count an income share as spent.
public func cashOutflowsForAoM(
  transactions: [BudgetTransaction],
  incomeCategoryIDs: Set<UUID>,
  creditSpendAccountIDs: Set<UUID>
) -> [BudgetTransaction] {
  transactions.filter { tx in
    guard tx.isAlive, !tx.isOpeningBalance, tx.amountCents > 0 else {
      return false
    }
    // Split parents fan out like the pace curve: a split counts when any
    // cash-expense share exists (conservative inclusion — the cash did
    // leave); the aged dollars come from the children (see
    // `outflowCashCents`), never the parent total. Same card rule as
    // ordinary rows below: swipes on credit-spend accounts are excluded,
    // but transfer legs (card payments) count.
    if let splits = tx.splits, !splits.isEmpty {
      if let account = tx.accountID, creditSpendAccountIDs.contains(account),
        tx.transferID == nil
      {
        return false
      }
      return outflowCashCents(tx, incomeCategoryIDs: incomeCategoryIDs) > 0
    }
    if let cid = tx.categoryID, incomeCategoryIDs.contains(cid) { return false }
    // Card spend excluded — unless it is a transfer leg (a payment from
    // cash toward the card balance), which counts.
    if let account = tx.accountID, creditSpendAccountIDs.contains(account),
      tx.transferID == nil
    {
      return false
    }
    return true
  }
}

/// Spendable cash dollars in one outflow row (plan 04 §2 P2): split parents
/// contribute only their eligible (positive, non-income) children — the
/// parent total would double-count an income share as if it were spent.
/// Ordinary rows contribute their whole amount.
private func outflowCashCents(
  _ tx: BudgetTransaction, incomeCategoryIDs: Set<UUID>
) -> Int {
  guard let splits = tx.splits, !splits.isEmpty else { return tx.amountCents }
  return splits.reduce(0) { sum, child in
    guard child.amountCents > 0 else { return sum }
    guard let cid = child.categoryID else { return sum + child.amountCents }
    return incomeCategoryIDs.contains(cid) ? sum : sum + child.amountCents
  }
}

/// Income dollars in one inflow row: split parents contribute only their
/// eligible (positive, income-category) children, mirroring
/// `outflowCashCents`. Ordinary rows contribute their whole amount.
private func inflowCashCents(
  _ tx: BudgetTransaction, incomeCategoryIDs: Set<UUID>
) -> Int {
  guard let splits = tx.splits, !splits.isEmpty else { return tx.amountCents }
  return splits.reduce(0) { sum, child in
    guard let cid = child.categoryID, child.amountCents > 0,
      incomeCategoryIDs.contains(cid)
    else { return sum }
    return sum + child.amountCents
  }
}

/// FIFO Age-of-Money in days (plan 04 §3): match the most recent `limit`
/// cash outflows against prior inflows (income-category receipts, oldest
/// dollars spent first); each outflow dollar's age is
/// `outflowDate − inflowDate`. Returns the dollar-weighted mean age, or
/// `nil` when there is nothing to age (no outflows, or no prior inflows —
/// brand-new budgets read "not enough history" instead of 0d).
///
/// Inflows = alive, non-opening, non-transfer, positive-amount rows in
/// income categories. Unmatched outflow dollars (spent before any recorded
/// income) are ignored, not zero-aged.
public func ageOfMoneyDays(
  transactions: [BudgetTransaction],
  incomeCategoryIDs: Set<UUID>,
  creditSpendAccountIDs: Set<UUID>,
  asOf: Date = Date(),
  limit: Int = 10
) -> Double? {
  var inflows = transactions.filter { tx in
    guard tx.isAlive, !tx.isOpeningBalance, tx.transferID == nil,
      tx.amountCents > 0, tx.date <= asOf
    else { return false }
    if let splits = tx.splits, !splits.isEmpty {
      return inflowCashCents(tx, incomeCategoryIDs: incomeCategoryIDs) > 0
    }
    guard let cid = tx.categoryID else { return false }
    return incomeCategoryIDs.contains(cid)
  }.map { (date: $0.date, cents: Double(inflowCashCents($0, incomeCategoryIDs: incomeCategoryIDs))) }
    .sorted(by: { $0.date < $1.date })
  let outflows = cashOutflowsForAoM(
    transactions: transactions, incomeCategoryIDs: incomeCategoryIDs,
    creditSpendAccountIDs: creditSpendAccountIDs
  ).filter { $0.date <= asOf }
    .sorted(by: { $0.date > $1.date })
    .prefix(max(limit, 0))
  guard !outflows.isEmpty, !inflows.isEmpty else { return nil }
  // FIFO from the OLDEST inflow: walk outflows oldest-first so early
  // spending matches early income (standard queue discipline).
  var queue = inflows
  var head = 0
  var agedCents = 0.0
  var weightedDays = 0.0
  for outflow in outflows.sorted(by: { $0.date < $1.date }) {
    // Split parents age only their eligible children (see above) — the
    // parent total would double-count an income share as spent.
    var need = Double(outflowCashCents(outflow, incomeCategoryIDs: incomeCategoryIDs))
    while need > 0, head < queue.count {
      if queue[head].cents <= 0 { head += 1; continue }
      let take = min(need, queue[head].cents)
      let days = outflow.date.timeIntervalSince(queue[head].date) / 86_400.0
      weightedDays += take * max(days, 0)
      agedCents += take
      queue[head].cents -= take
      need -= take
      if queue[head].cents <= 0 { head += 1 }
    }
  }
  guard agedCents > 0 else { return nil }
  return weightedDays / agedCents
}

/// Next-Month Funded % (plan 04 §3): held-for-next-month ÷ next month need,
/// clamped to 0...1. `needCents <= 0` reads as fully funded when anything is
/// held, else 0 (no need, no progress).
public func nextMonthFundedPercent(heldCents: Int, needCents: Int) -> Double {
  guard needCents > 0 else { return heldCents > 0 ? 1.0 : 0.0 }
  return min(max(Double(heldCents) / Double(needCents), 0), 1)
}

/// Streak-nudge copy (plan 04 §3): the local notification encourages the
/// next logged day. Pure so tests pin the wording.
public func streakNudgeBody(streakDays: Int) -> String {
  if streakDays <= 0 {
    return "Log today's spending to start your streak — small steps, funded months."
  }
  if streakDays == 1 {
    return "1 day logged! Keep it going — tomorrow makes it a streak."
  }
  return "\(streakDays) days in a row! Log today to keep the streak alive."
}

/// Per-category planned-vs-actual variance (plan 02 reporting): positive =
/// under plan (left), negative = over. Pure; income groups excluded (same
/// rule as the Budget list).
public struct CategoryVariance: Equatable {
  public var id: UUID
  public var name: String
  public var planned: Int
  public var spent: Int
  public var variance: Int
}

public func categoryVariances(month: BudgetMonth) -> [CategoryVariance] {
  month.groups.filter { !$0.isIncomeGroup }.flatMap(\.categories)
    .map {
      CategoryVariance(
        id: $0.id, name: $0.name, planned: $0.planned, spent: $0.spent,
        variance: $0.planned - $0.spent)
    }
    .sorted(by: { $0.variance < $1.variance })
}
