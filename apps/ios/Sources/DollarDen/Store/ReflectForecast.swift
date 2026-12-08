import Foundation

// MARK: - Reflect forecast + debt + Age-of-Money (Plan 04)
//
// Premium-free Reflect: burn-rate forecast, dual debt engine (avalanche vs
// snowball), Baby Steps roadmap, and Age-of-Money + buffer score. All pure
// selectors over caller-supplied snapshots — no persistence, no envelopes,
// no Worker work (Plan 04 lanes must stay client-side so the D1 free tier
// survives). Intentionally a separate file from `Insights.swift` to avoid
// conflicts with the core-math lane; these selectors build on the same
// envelope semantics (expense-only spend, minor-unit cents).

// MARK: - Burn-rate forecast

/// Burn-rate forecast for the live month: "at this pace you'll be $X over
/// by the 24th". Pure.
public struct SpendForecast: Equatable {
  /// Projected month-end total at the current daily pace.
  public var projectedTotal: Int
  /// Projected minus planned (positive = over budget).
  public var overBy: Int
  /// Average spend per elapsed day (cents).
  public var dailyBurnRate: Double
  /// Variance vs the trailing average pace (+ = spending hotter).
  public var varianceVsAverage: Double
  /// True when projected past planned (the overspend-risk nudge).
  public var overspendRisk: Bool
  /// Goal projection: months to reach `goalTarget` at `monthlyContribution`.
  public var goalMonths: Int?

  public init(
    projectedTotal: Int, overBy: Int, dailyBurnRate: Double,
    varianceVsAverage: Double, overspendRisk: Bool, goalMonths: Int? = nil
  ) {
    self.projectedTotal = projectedTotal
    self.overBy = overBy
    self.dailyBurnRate = dailyBurnRate
    self.varianceVsAverage = varianceVsAverage
    self.overspendRisk = overspendRisk
    self.goalMonths = goalMonths
  }
}

/// Forecast month-end spend from the current pace.
///
/// - `spentToDate`: expense spend so far (same number as the Budget summary).
/// - `plannedTotal`: month planned (prorated evenly, like the pace line).
/// - `elapsedDays`/`daysInMonth`: 1-based day count and month length.
/// - `averageDaily`: trailing average daily spend (0 = unknown, variance 0).
/// - `goalTarget`/`goalSaved`/`monthlyContribution`: optional savings goal
///   projection (nil contribution or non-positive = no projection).
public func forecastSpend(
  spentToDate: Int,
  plannedTotal: Int,
  elapsedDays: Int,
  daysInMonth: Int,
  averageDaily: Double = 0,
  goalTarget: Int? = nil,
  goalSaved: Int = 0,
  monthlyContribution: Int = 0
) -> SpendForecast {
  let elapsed = max(elapsedDays, 1)
  let length = max(daysInMonth, 1)
  let daily = Double(spentToDate) / Double(elapsed)
  let projected = Int((daily * Double(length)).rounded())
  let over = projected - plannedTotal
  let variance = averageDaily > 0 ? daily - averageDaily : 0
  var goalMonths: Int?
  if let target = goalTarget, monthlyContribution > 0 {
    let remaining = target - goalSaved
    goalMonths = remaining <= 0 ? 0 : Int(ceil(Double(remaining) / Double(monthlyContribution)))
  }
  return SpendForecast(
    projectedTotal: projected,
    overBy: over,
    dailyBurnRate: daily,
    varianceVsAverage: variance,
    overspendRisk: projected > plannedTotal,
    goalMonths: goalMonths)
}

// MARK: - Dual debt engine (avalanche vs snowball)

/// One debt for the payoff engine. Balances and payments are minor-unit
/// cents; APR is a percent (e.g. 19.99 = 19.99%).
public struct ReflectLoan: Equatable, Identifiable {
  public let id: UUID
  public var name: String
  public var balanceCents: Int
  public var aprPercent: Double
  public var minPaymentCents: Int
  public var dueDay: Int

  public init(
    id: UUID = UUID(), name: String, balanceCents: Int, aprPercent: Double,
    minPaymentCents: Int, dueDay: Int = 1
  ) {
    self.id = id
    self.name = name
    self.balanceCents = balanceCents
    self.aprPercent = aprPercent
    self.minPaymentCents = minPaymentCents
    self.dueDay = dueDay
  }

  /// Monthly interest rate (APR / 12).
  public var monthlyRate: Double { aprPercent / 100.0 / 12.0 }
}

/// Payoff order strategy: avalanche pays the highest APR first (least total
/// interest); snowball pays the smallest balance first (fastest win).
public enum DebtStrategy: String, CaseIterable, Codable {
  case avalanche
  case snowball
}

/// Payoff result for one ordering: months to debt-free, total interest paid,
/// and the per-loan payoff order.
public struct DebtPayoffResult: Equatable {
  public var strategy: DebtStrategy
  /// Loan ids in payoff order.
  public var payoffOrder: [UUID]
  /// Months until every balance is zero (nil = never at these payments).
  public var monthsToDebtFree: Int?
  /// Total interest paid across all loans (cents).
  public var totalInterestCents: Int
  /// Interest saved vs making minimums only (cents, >= 0).
  public var interestSavedCents: Int

  public init(
    strategy: DebtStrategy, payoffOrder: [UUID],
    monthsToDebtFree: Int?, totalInterestCents: Int, interestSavedCents: Int
  ) {
    self.strategy = strategy
    self.payoffOrder = payoffOrder
    self.monthsToDebtFree = monthsToDebtFree
    self.totalInterestCents = totalInterestCents
    self.interestSavedCents = interestSavedCents
  }
}

/// Months to clear one balance at a fixed monthly payment. Nil when the
/// payment never covers that month's interest (negative amortization).
/// Standard amortization: n = -log(1 - r*B/P) / log(1 + r); r == 0 pays
/// linearly.
public func monthsToPayoff(balanceCents: Int, aprPercent: Double, paymentCents: Int) -> Int? {
  guard balanceCents > 0 else { return 0 }
  guard paymentCents > 0 else { return nil }
  let r = aprPercent / 100.0 / 12.0
  if r <= 0 { return Int(ceil(Double(balanceCents) / Double(paymentCents))) }
  let balance = Double(balanceCents)
  let payment = Double(paymentCents)
  guard payment > balance * r else { return nil }
  let n = -log(1 - r * balance / payment) / log(1 + r)
  return Int(ceil(n))
}

/// Interest paid clearing one balance at a fixed monthly payment (cents).
/// Nil when the payment never covers interest.
public func interestToPayoff(balanceCents: Int, aprPercent: Double, paymentCents: Int) -> Int? {
  guard let months = monthsToPayoff(
    balanceCents: balanceCents, aprPercent: aprPercent, paymentCents: paymentCents)
  else { return nil }
  if months == 0 { return 0 }
  // Simulate month-by-month so the final partial payment is exact.
  var balance = Double(balanceCents)
  let r = aprPercent / 100.0 / 12.0
  let payment = Double(paymentCents)
  var interest = 0.0
  for _ in 0..<months {
    let slice = balance * r
    interest += slice
    balance = balance + slice - min(payment, balance + slice)
    if balance <= 0 { break }
  }
  return Int(interest.rounded())
}

/// Order loans for the waterfall: avalanche = highest APR first (ties break
/// by larger balance), snowball = smallest balance first (ties by higher
/// APR, so the pricier small debt still wins).
public func orderDebts(_ loans: [ReflectLoan], strategy: DebtStrategy) -> [ReflectLoan] {
  switch strategy {
  case .avalanche:
    return loans.sorted {
      if $0.aprPercent != $1.aprPercent { return $0.aprPercent > $1.aprPercent }
      return $0.balanceCents > $1.balanceCents
    }
  case .snowball:
    return loans.sorted {
      if $0.balanceCents != $1.balanceCents { return $0.balanceCents < $1.balanceCents }
      return $0.aprPercent > $1.aprPercent
    }
  }
}

/// Simulate the minimums + extra waterfall: every loan gets its minimum
/// each month and the whole `extraCentsPerMonth` attacks the focus debt
/// (first unpaid in strategy order); freed minimums roll into the extra
/// (classic avalanche/snowball rollover). Caps at 1200 months (100y) to keep
/// adversarial inputs terminating; beyond that reports nil (never).
public func simulatePayoff(
  loans: [ReflectLoan], strategy: DebtStrategy, extraCentsPerMonth: Int
) -> DebtPayoffResult {
  let ordered = orderDebts(loans.filter { $0.balanceCents > 0 }, strategy: strategy)
  let order = ordered.map(\.id)
  guard !ordered.isEmpty else {
    return DebtPayoffResult(
      strategy: strategy, payoffOrder: [], monthsToDebtFree: 0,
      totalInterestCents: 0, interestSavedCents: 0)
  }
  // Baseline: minimums only (same simulator, no extra) for the saved delta.
  let baselineInterest = simulateTotalInterest(loans: ordered, extraCentsPerMonth: 0)
  let (months, interest) = simulateWaterfall(loans: ordered, extraCentsPerMonth: max(extraCentsPerMonth, 0))
  // Saved vs minimums-only. When minimums alone never clear the debt the
  // delta is unbounded (interest forever), so report 0 rather than a
  // misleading finite number.
  let saved: Int
  if let base = baselineInterest, let actual = interest {
    saved = max(base - actual, 0)
  } else {
    saved = 0
  }
  return DebtPayoffResult(
    strategy: strategy, payoffOrder: order, monthsToDebtFree: months,
    totalInterestCents: interest ?? 0, interestSavedCents: saved)
}

private func simulateTotalInterest(loans: [ReflectLoan], extraCentsPerMonth: Int) -> Int? {
  let (_, interest) = simulateWaterfall(loans: loans, extraCentsPerMonth: extraCentsPerMonth)
  return interest
}

/// Month-by-month waterfall. Returns (months or nil when it never clears
/// within the cap, total interest or nil on the same condition).
private func simulateWaterfall(
  loans: [ReflectLoan], extraCentsPerMonth: Int
) -> (months: Int?, interest: Int?) {
  var balances = loans.map { Double($0.balanceCents) }
  let rates = loans.map(\.monthlyRate)
  let minimums = loans.map { Double($0.minPaymentCents) }
  var totalInterest = 0.0
  let cap = 1200
  for month in 1...cap {
    var allClear = true
    // Interest accrues on every open balance.
    for i in balances.indices where balances[i] > 0 {
      allClear = false
      totalInterest += balances[i] * rates[i]
      balances[i] += balances[i] * rates[i]
    }
    if allClear { return (month - 1, Int(totalInterest.rounded())) }
    // Negative amortization guard: minimums must cover interest, else the
    // balances grow forever and the plan never clears.
    let due = balances.indices.filter { balances[$0] > 0 }
      .reduce(0.0) { $0 + balances[$1] * rates[$1] }
    let available = minimums.reduce(0, +) + Double(extraCentsPerMonth)
    if available <= due { return (nil, nil) }
    // Pay minimums on every open loan, then roll the freed minimums plus
    // the extra into the focus loan (first open in strategy order).
    var rollover = Double(extraCentsPerMonth)
    for i in balances.indices where balances[i] > 0 {
      let pay = min(minimums[i], balances[i])
      balances[i] -= pay
      if balances[i] <= 0 { rollover += minimums[i] }
    }
    for i in balances.indices where balances[i] > 0 {
      let pay = min(rollover, balances[i])
      balances[i] -= pay
      rollover -= pay
      if rollover <= 0 { break }
    }
  }
  return (nil, nil)
}

// MARK: - Baby Steps roadmap (Ramsey 1–7)

/// Ramsey Baby Steps, in order. Pure data; evaluation is `evaluateBabySteps`.
public enum BabyStep: Int, CaseIterable, Equatable {
  case starterEmergency = 1
  case debtSnowball
  case fullEmergency
  case retirement
  case college
  case payHome
  case buildWealth

  public var title: String {
    switch self {
    case .starterEmergency: return "Save $1,000 starter emergency fund"
    case .debtSnowball: return "Pay off all debt except the house"
    case .fullEmergency: return "Save 3–6 months of expenses"
    case .retirement: return "Invest 15% for retirement"
    case .college: return "Save for kids' college"
    case .payHome: return "Pay off the house early"
    case .buildWealth: return "Build wealth and give"
    }
  }
}

/// Inputs for the roadmap checklist. Amounts are minor-unit cents.
public struct BabyStepInputs: Equatable {
  public var starterEmergencyCents: Int
  public var nonMortgageDebtCents: Int
  public var fullEmergencyCents: Int
  public var monthlyExpensesCents: Int
  public var retirementPercent: Double
  public var hasKidsCollegeNeed: Bool
  public var collegeSaving: Bool
  public var mortgageBalanceCents: Int

  public init(
    starterEmergencyCents: Int = 0, nonMortgageDebtCents: Int = 0,
    fullEmergencyCents: Int = 0, monthlyExpensesCents: Int = 0,
    retirementPercent: Double = 0, hasKidsCollegeNeed: Bool = false,
    collegeSaving: Bool = false, mortgageBalanceCents: Int = 0
  ) {
    self.starterEmergencyCents = starterEmergencyCents
    self.nonMortgageDebtCents = nonMortgageDebtCents
    self.fullEmergencyCents = fullEmergencyCents
    self.monthlyExpensesCents = monthlyExpensesCents
    self.retirementPercent = retirementPercent
    self.hasKidsCollegeNeed = hasKidsCollegeNeed
    self.collegeSaving = collegeSaving
    self.mortgageBalanceCents = mortgageBalanceCents
  }
}

/// First incomplete step (nil = all seven done), plus the per-step done
/// flags for the checklist UI.
public func evaluateBabySteps(_ inputs: BabyStepInputs) -> (current: BabyStep?, done: [BabyStep: Bool]) {
  var done: [BabyStep: Bool] = [:]
  done[.starterEmergency] = inputs.starterEmergencyCents >= 1000_00
  done[.debtSnowball] = (done[.starterEmergency] ?? false) && inputs.nonMortgageDebtCents <= 0
  let need3mo = inputs.monthlyExpensesCents * 3
  done[.fullEmergency] = (done[.debtSnowball] ?? false)
    && inputs.monthlyExpensesCents > 0 && inputs.fullEmergencyCents >= need3mo
  done[.retirement] = (done[.fullEmergency] ?? false) && inputs.retirementPercent >= 15
  done[.college] = (done[.retirement] ?? false)
    && (!inputs.hasKidsCollegeNeed || inputs.collegeSaving)
  done[.payHome] = (done[.college] ?? false) && inputs.mortgageBalanceCents <= 0
  done[.buildWealth] = (done[.payHome] ?? false)
  let current = BabyStep.allCases.first { !(done[$0] ?? false) }
  return (current, done)
}

// MARK: - Age-of-Money + buffer score (gamified Rule 4)

/// FIFO age of the last 10 cash outflows: for each outflow (newest first,
/// capped at 10), consume the oldest unmatched inflow dollars and record how
/// many days that money waited before it was spent. Returns the mean age in
/// days, or nil when nothing is covered (no outflows, or no inflows).
/// Callers pass *cash* flows only (CC spend excluded, CC payments included
/// as outflows) — the filter is upstream data, not this math.
public func ageOfMoney(
  outflows: [(date: Date, amountCents: Int)],
  inflows: [(date: Date, amountCents: Int)]
) -> Double? {
  let spends = outflows.filter { $0.amountCents > 0 }
    .sorted { $0.date > $1.date }.prefix(10)
  guard !spends.isEmpty else { return nil }
  var lots = inflows.filter { $0.amountCents > 0 }
    .sorted { $0.date < $1.date }
    .map { (date: $0.date, remaining: $0.amountCents) }
  guard !lots.isEmpty else { return nil }
  var aged: [Double] = []
  var lotIndex = 0
  for spend in spends {
    var need = spend.amountCents
    var weightedDays = 0.0
    var covered = 0
    while need > 0, lotIndex < lots.count {
      // Lots are date-sorted, so the first lot dated after the spend means
      // every later lot is even newer: money can't age before it exists.
      if lots[lotIndex].date > spend.date { break }
      let take = min(need, lots[lotIndex].remaining)
      let days = spend.date.timeIntervalSince(lots[lotIndex].date) / 86_400
      weightedDays += Double(take) * days
      covered += take
      need -= take
      lots[lotIndex].remaining -= take
      if lots[lotIndex].remaining <= 0 { lotIndex += 1 }
    }
    if covered > 0 { aged.append(weightedDays / Double(covered)) }
  }
  guard !aged.isEmpty else { return nil }
  return aged.reduce(0, +) / Double(aged.count)
}

/// Share of next month's need already held (0–1+, uncapped so overfunding
/// shows). `nextMonthNeed <= 0` means nothing to fund: fully funded when
/// anything is held, else 0.
public func nextMonthFundedPercent(heldForNextMonthCents: Int, nextMonthNeedCents: Int) -> Double {
  guard nextMonthNeedCents > 0 else {
    return heldForNextMonthCents > 0 ? 1 : 0
  }
  return Double(heldForNextMonthCents) / Double(nextMonthNeedCents)
}
