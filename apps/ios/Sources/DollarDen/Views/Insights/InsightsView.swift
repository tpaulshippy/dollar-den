import Foundation
import SwiftUI

// MARK: - Insights (plan 14 §4.2–4.3)
//
// No-paywall suite computed on-device: spend-down vs pace, category
// breakdown (income/expense split), 6-month planned-vs-spent trend,
// payee leaderboard with default-category chips, account balances over
// time. Read-only; every row taps through to a filtered Track list.
// Charts are custom shapes (renderer-safe) with VoiceOver data-table
// equivalents and no animation (reduced-motion safe by construction).

/// Per-account 6-month balance sparkline (UI shape; points are derived
/// balances, oldest first).
public struct AccountSpark: Equatable {
  public var id: UUID
  public var nickname: String
  public var closed: Bool
  public var points: [Int]
  public var current: Int { points.last ?? 0 }
  public var min: Int { points.min() ?? 0 }
  public var max: Int { points.max() ?? 0 }

  public init(id: UUID, nickname: String, closed: Bool, points: [Int]) {
    self.id = id
    self.nickname = nickname
    self.closed = closed
    self.points = points
  }
}

public struct InsightsView: View {
  @ObservedObject var store: BudgetStore
  var coordinator: MonthStore?
  @ObservedObject var router: DenRouter
  /// Pushed-destination mode (More tab): the host NavigationStack owns the
  /// chrome, so this skips its own. Defaults to standalone tab use.
  var embedded = false

  @State private var trend: [TrendPoint]
  @State private var sparks: [AccountSpark]
  /// Assembled Reflect dashboard (internal for the screenshot harness).
  @State var dashboard: ReflectDashboard?
  @State private var showOffBudget = true
  @State private var showReports = false
  @State private var reportSpec = ReportSpec()
  @StateObject private var library = ReportLibrary()
  @State private var loadedKey: String?
  @State private var loadError: String?

  /// `preloadedTrend`/`preloadedSparks` skip the snapshot load (screenshot
  /// harness + previews); the live path always loads from snapshots.
  /// `library` is injectable so previews and the screenshot harness can show
  /// populated saved reports.
  public init(
    store: BudgetStore, coordinator: MonthStore? = nil, router: DenRouter,
    preloadedTrend: [TrendPoint]? = nil, preloadedSparks: [AccountSpark]? = nil,
    preloadedDashboard: ReflectDashboard? = nil, library: ReportLibrary? = nil,
    embedded: Bool = false
  ) {
    self.store = store
    self.coordinator = coordinator
    self.router = router
    self.embedded = embedded
    self._trend = State(initialValue: preloadedTrend ?? [])
    self._sparks = State(initialValue: preloadedSparks ?? [])
    self._dashboard = State(initialValue: preloadedDashboard)
    self._library = StateObject(wrappedValue: library ?? ReportLibrary())
    let needsLoad =
      (preloadedTrend == nil && preloadedSparks == nil && preloadedDashboard == nil)
    self._loadedKey = State(
      initialValue: needsLoad
        ? nil : "\(store.month.monthKey)#\(store.searchIndexVersion)")
    self._loadError = State(initialValue: nil)
  }

  /// Reload key (plan 14 review P1-3): month + snapshot/index version, so a
  /// same-month edit or sync page refreshes trend/sparks instead of going
  /// stale. The full summary-cache refactor is out of scope — freshness +
  /// error surfacing only.
  private var trendReloadKey: String {
    "\(store.month.monthKey)#\(store.searchIndexVersion)"
  }

  private var curve: [PacePoint] { paceCurve(month: store.month, transactions: store.transactions) }
  private var breakdown: (income: [BreakdownRow], expense: [BreakdownRow]) {
    categoryBreakdown(month: store.month)
  }

  private var leaderboard: [PayeeLeaderRow] {
    var incomeCategoryIDs = Set<UUID>()
    for group in store.month.groups where group.isIncomeGroup {
      incomeCategoryIDs.formUnion(group.categories.map(\.id))
    }
    return payeeLeaderboard(
      transactions: store.transactions, payees: store.payees,
      incomeCategoryIDs: incomeCategoryIDs,
      categoryName: { id in
        guard let id else { return nil }
        for group in store.month.groups {
          if let match = group.categories.first(where: { $0.id == id }) {
            return match.name
          }
        }
        return nil
      })
  }

  public var body: some View {
    if embedded {
      // Pushed from More: the host stack owns navigation chrome (a nested
      // NavigationStack would break the back button + title).
      insightsChrome
    } else {
      NavigationStack {
        insightsChrome
      }
    }
  }

  /// Insights scroll + title + load without the NavigationStack.
  private var insightsChrome: some View {
    ScrollView {
        contentStack
      }
      // Bottom content margin (settings-insights-polish): the lowest card
      // ("Budgeted vs spent" on a fresh household) must clear the tab bar /
      // home indicator instead of clipping at the edge.
      .contentMargins(.bottom, 24, for: .scrollContent)
      .background(Color.denBase)
      .navigationTitle("Insights")
      .task(id: trendReloadKey) {
        await load()
      }
  }

  /// Insights column without navigation/scroll chrome, for the screenshot
  /// harness (`ImageRenderer` cannot host `ScrollView`). Public for the
  /// harness only.
  public var contentStack: some View {
    // The derived selectors build ONCE per body evaluation (plan 14 review
    // P1-5): the cards slice them instead of each re-running the register
    // scans and sorts.
    let points = curve
    let (income, expense) = breakdown
    let leaders = leaderboard
    let donut = donutRows
    let spentTotal = points.last?.spentCumulative ?? 0
    return VStack(spacing: 16) {
      paceCard(points: points)
      // Trust · Delight (plan 03 lane G): additive playful layer. All three
      // cards read the same derived selectors (paceCurve read-only) — no
      // new store math, no new loads. Work-hours hugs paceCard (it reframes
      // pace's spent/planned totals); forecast/donut stay above the heatmap.
      WorkHoursCard(spent: spentTotal, planned: EnvelopeMath.totalPlanned(store.month))
      forecastCard(points: points)
      donutCard(rows: donut)
      SpendHeatmapCard(monthKey: store.month.monthKey, points: points)
      breakdownCard(income: income, expense: expense)
      incomeSpendCard
      cashFlowCard
      netWorthCard
      trendCard
      AwarenessQuizCard(
        monthKey: store.month.monthKey, month: store.month,
        transactions: store.transactions,
        expungedUnassignedCents: store.expungedUnassignedCents)
      leaderboardCard(leaders: leaders)
      balancesCard
      savedReportsCard
      yearReviewSection
    }
    .padding()
    .sheet(isPresented: $showReports) {
      ReportsView(store: store, router: router, library: library, initialSpec: reportSpec)
    }
  }

  /// Donut inputs: current month vs the previous loaded month and the
  /// trailing averages over loaded history (both from the dashboard).
  private var donutRows: [DonutComparisonRow] {
    guard let dashboard else {
      return spendingDonutComparison(current: store.month, previous: nil)
    }
    let history = dashboard.historyMonths
    let liveKey = store.month.monthKey
    let prior = history.filter { $0.monthKey != liveKey }
    return spendingDonutComparison(
      current: store.month,
      previous: prior.last,
      averages: averageCategorySpend(months: prior.isEmpty ? history : prior))
  }

  // MARK: Loading (cached snapshots, never opened all at once)

  /// Trend + sparks + Reflect dashboard from cached month snapshots
  /// (plan 14 §4.3, plan 04 §1): the live month reads directly, older months
  /// open on demand (deferred replay runs on first open) — no full-snapshot
  /// fan-out on the critical path. Internal (not private) so the screenshot
  /// harness can drive the real load path in tests.
  func load() async {
    let reloadKey = trendReloadKey
    guard loadedKey != reloadKey else { return }
    loadedKey = reloadKey
    loadError = nil
    // P0-1: the reload key is a composite dedupe token, never a month.
    // Rows, opens, and trend points use the REAL live month key.
    let liveKey = store.month.monthKey
    guard let coordinator else {
      let row = ReflectMonthRow(
        monthKey: liveKey, month: store.month, transactions: store.transactions,
        expunged: store.expungedUnassignedCents,
        balances: balances(for: store), accounts: store.accounts)
      trend = trendPoints(months: [
        (
          monthKey: liveKey, month: store.month, transactions: store.transactions,
          expunged: store.expungedUnassignedCents)
      ])
      sparks = currentSparks()
      dashboard = assembleReflectDashboard(rows: [row], liveKey: liveKey)
      return
    }
    let keys = insightsTrendKeys(sortedKeys: coordinator.sortedMonthKeys, liveKey: liveKey)
    var reflectRows: [ReflectMonthRow] = []
    var loadedKeys: [String] = []
    for k in keys {
      if k == liveKey {
        reflectRows.append(ReflectMonthRow(
          monthKey: k, month: store.month, transactions: store.transactions,
          expunged: store.expungedUnassignedCents,
          balances: balances(for: store), accounts: store.accounts))
        loadedKeys.append(k)
      } else {
        do {
          let other = try await coordinator.open(k)
          reflectRows.append(ReflectMonthRow(
            monthKey: k, month: other.month, transactions: other.transactions,
            expunged: other.expungedUnassignedCents,
            balances: balances(for: other), accounts: other.accounts))
          loadedKeys.append(k)
        } catch {
          // Surface instead of swallowing (P1-3): the trend still renders
          // the months that did load. Fixed copy only — the raw error and
          // its file detail never reach the screen.
          loadError = "Couldn't load every month — the trend below may be incomplete."
        }
      }
    }
    let rows = reflectRows.map { row in
      (
        monthKey: row.monthKey, month: row.month, transactions: row.transactions,
        expunged: row.expunged)
    }
    trend = trendPoints(months: rows)
    // P1-5: sparks read only successfully loaded months — a failed open
    // leaves no balance entry, and a `$0` dip would fake a crater.
    var perMonthBalances: [String: [UUID: Int]] = [:]
    for row in reflectRows {
      perMonthBalances[row.monthKey] = row.balances
    }
    sparks = store.accounts.filter { !$0.tombstone }.map { account in
      let points = loadedKeys.map { perMonthBalances[$0]?[account.id] ?? 0 }
      return AccountSpark(
        id: account.id, nickname: account.nickname,
        closed: account.closedAt != nil, points: points)
    }
    dashboard = assembleReflectDashboard(rows: reflectRows, liveKey: liveKey)
  }

  /// Account balances for one opened month store (`nil` → 0, same as sparks).
  private func balances(for monthStore: BudgetStore) -> [UUID: Int] {
    Dictionary(
      uniqueKeysWithValues: monthStore.accounts.map {
        ($0.id, monthStore.currentBalance(accountID: $0.id) ?? 0)
      })
  }

  private func currentSparks() -> [AccountSpark] {
    store.accounts.filter { !$0.tombstone }.map { account in
      AccountSpark(
        id: account.id, nickname: account.nickname,
        closed: account.closedAt != nil,
        points: [store.currentBalance(accountID: account.id) ?? 0])
    }
  }

  // MARK: Cards

  private func paceCard(points: [PacePoint]) -> some View {
    let spent = points.last?.spentCumulative ?? 0
    let planned = EnvelopeMath.totalPlanned(store.month)
    // Fresh/empty household: no plan means no pace. Show guidance instead
    // of the degenerate "$0.00 of $0.00" line, an axes placeholder instead
    // of an invisible chart, and no legend describing bars that aren't there.
    let hasPlan = planned > 0 && !points.isEmpty
    // P1-4: "today" is only the device day for the CURRENT month — any
    // other month pins to its final day so the full curve reads as actuals.
    let today: Int =
      store.month.monthKey == currentMonthKey()
      ? Calendar.current.component(.day, from: Date())
      : points.count
    return Button {
      router.showTransactions(TransactionQuery())
    } label: {
      VStack(alignment: .leading, spacing: 8) {
        Text("Spend pace")
          .font(.headline)
          .foregroundStyle(.primary)
          .accessibilityAddTraits(.isHeader)
        if hasPlan {
          Text("\(Money.string(cents: spent)) spent of \(Money.string(cents: planned)) budgeted")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .monospacedDigit()
        } else {
          Text("Add income and categories to see your spend pace.")
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        if hasPlan {
          PaceChart(points: points, today: today)
            .frame(height: 120)
        } else {
          PacePlaceholder()
            .frame(height: 120)
        }
        if hasPlan {
          Text("Green bars track actuals; the blue line is an even pace. Tap for the full register.")
            .font(.caption)
            .foregroundStyle(.secondary)
        } else {
          Text("Your daily spending and an even-pace line will appear here once the month has a plan.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
      .padding()
      .background(
        RoundedRectangle(cornerRadius: 12)
          .fill(Color.denCard)
      )
    }
    .buttonStyle(.plain)
    .accessibilityLabel(
      hasPlan
        ? "Spend pace. \(Money.string(cents: spent)) spent of \(Money.string(cents: planned)) budgeted, day \(min(today, points.count)) of \(points.count)."
        : "Spend pace. No plan yet — add income and categories to see your pace."
    )
    .accessibilityHint("Open all transactions")
  }

  // MARK: - Reflect Lite cards (plan 04 §1)

  /// Burn-rate forecast: "at this pace you'll be $X over". Live months read
  /// the device day; closed months report their final pace. The summary
  /// spent (Budget-tab number) is the pace input, so parity holds by
  /// construction.
  private func forecastCard(points: [PacePoint]) -> some View {
    let spent = EnvelopeMath.totalSpentIncludingUnassigned(
      store.month, transactions: store.transactions) + store.expungedUnassignedCents
    let planned = EnvelopeMath.totalPlanned(store.month)
    let isLive = store.month.monthKey == currentMonthKey()
    let today: Int =
      isLive ? Calendar.current.component(.day, from: Date()) : points.count
    let nudge = burnRateNudge(
      spentToDate: spent, plannedTotal: planned,
      elapsedDays: today, daysInMonth: max(points.count, 1),
      averageDaily: dashboard?.averageDaily ?? 0)
    let projection: GoalProjection? = dashboard?.fundGoal.map { fund in
      projectGoal(targetCents: fund.target, savedCents: fund.saved, monthlyCents: fund.monthly)
    }
    return VStack(alignment: .leading, spacing: 8) {
      Text("Pace forecast")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      Text(headline(for: nudge, isLive: isLive, planned: planned))
        .font(.subheadline.bold())
        .foregroundStyle(nudge.overspendRisk ? .red : .primary)
        .monospacedDigit()
      Text(
        "Burning \(Money.string(cents: Int(nudge.burnDaily.rounded())))/day"
          + (nudge.averageDaily > 0
            ? " vs \(Money.string(cents: Int(nudge.averageDaily.rounded())))/day usual (\(varianceWord(nudge.varianceVsAverage)))."
            : " (no trailing average yet).")
      )
      .font(.caption)
      .foregroundStyle(.secondary)
      .monospacedDigit()
      if nudge.overspendRisk {
        Text("Overspend risk — trim discretionary or move money to cover.")
          .font(.caption.bold())
          .foregroundStyle(.red)
      }
      if let fund = dashboard?.fundGoal, let projection {
        Divider()
        Text(goalLine(name: fund.name, monthly: fund.monthly, projection: projection))
          .font(.caption)
          .foregroundStyle(.secondary)
          .monospacedDigit()
        Text("Estimate from the fund target + trailing assignments.")
          .font(.caption2)
          .foregroundStyle(.secondary)
      }
      Text("Category totals below match the Budget tab — the pace line prorates planned evenly.")
        .font(.caption)
        .foregroundStyle(.secondary)
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.denCard)
    )
    .accessibilityElement(children: .combine)
    .accessibilityLabel(
      "Pace forecast. \(headline(for: nudge, isLive: isLive, planned: planned)) "
        + (nudge.overspendRisk ? "Overspend risk." : "On track."))
  }

  private func headline(for nudge: BurnRateNudge, isLive: Bool, planned: Int) -> String {
    let over = Money.string(cents: nudge.overBy)
    if isLive {
      if nudge.overspendRisk, let day = nudge.overByDay {
        return "At this pace you'll go over budget on the \(ordinal(day)), ending \(over) over."
      }
      if nudge.overspendRisk {
        return "At this pace you'll end \(over) over budget."
      }
      return "On track — pacing \(Money.string(cents: nudge.projectedTotal)) of \(Money.string(cents: planned))."
    }
    if nudge.overBy > 0 {
      return "Ended \(over) over plan."
    }
    if nudge.overBy < 0 {
      return "Ended \(Money.string(cents: -nudge.overBy)) under plan."
    }
    return "Ended exactly on plan."
  }

  private func varianceWord(_ variance: Double) -> String {
    if variance > 0 { return "running hotter" }
    if variance < 0 { return "running cooler" }
    return "right on pace"
  }

  private func goalLine(name: String, monthly: Int, projection: GoalProjection) -> String {
    if projection.isFunded { return "\(name): funded" }
    if let months = projection.monthsToGoal {
      return
        "\(name): \(Money.string(cents: projection.remaining)) to go — about \(months) month\(months == 1 ? "" : "s") at \(Money.string(cents: monthly))/month."
    }
    return "\(name): \(Money.string(cents: projection.remaining)) to go — no monthly pace yet."
  }

  private func ordinal(_ day: Int) -> String {
    let suffix: String
    switch day % 100 {
    case 11, 12, 13: suffix = "th"
    default:
      switch day % 10 {
      case 1: suffix = "st"
      case 2: suffix = "nd"
      case 3: suffix = "rd"
      default: suffix = "th"
      }
    }
    return "\(day)\(suffix)"
  }

  /// Spending donut: this month vs the prior loaded month (labeled with its
  /// short month name so a 2–3-month gap never reads as "last month"), the
  /// trailing average, and the budgeted amount. Category totals equal the
  /// Budget tab (same selector family as `categoryBreakdown`).
  private func donutCard(rows: [DonutComparisonRow]) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Spending donut")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      if rows.isEmpty {
        Text("Nothing categorized yet — put spending into categories to see the ring.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      } else {
        DonutChart(rows: rows)
          .frame(height: 160)
        // Prior-month key for the comparison copy: `prior.last` may be 2–3
        // months back when history has gaps, so the line names the source
        // month (e.g. "Nov $X") instead of claiming "last $X".
        let priorKey = priorMonthKey
        ForEach(rows, id: \.id) { row in
          Button {
            if let id = row.id {
              router.showTransactions(TransactionQuery(categoryIDs: [id], includeUnassigned: false))
            }
          } label: {
            VStack(alignment: .leading, spacing: 4) {
              HStack {
                Text(row.name)
                  .font(.subheadline)
                  .foregroundStyle(.primary)
                Spacer()
                Text("\(Money.string(cents: row.spent)) · \(Int(row.share * 100))%")
                  .font(.caption)
                  .monospacedDigit()
                  .foregroundStyle(.secondary)
              }
              BudgetProgressBar(progress: row.share, tint: .purple)
              Text(comparisonLine(for: row, priorKey: priorKey))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel(
            "\(row.name), spent \(Money.string(cents: row.spent)) of \(Money.string(cents: row.planned)) budgeted, "
              + "\(comparisonAccessibility(for: row, priorKey: priorKey)), average \(Money.string(cents: row.avgSpent)). Show transactions."
          )
        }
      }
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.denCard)
    )
  }

  /// Key of the prior loaded month behind the live one (`nil` when no
  /// history) — names the comparison source so gaps never read as "last".
  private var priorMonthKey: String? {
    guard let dashboard else { return nil }
    let liveKey = store.month.monthKey
    return dashboard.historyMonths.map(\.monthKey).filter { $0 != liveKey }.sorted().last
  }

  private func priorShortLabel(_ priorKey: String?) -> String {
    guard let priorKey else { return "last" }
    return monthKeyShortLabel(priorKey)
  }

  private func comparisonLine(for row: DonutComparisonRow, priorKey: String? = nil) -> String {
    "budgeted \(Money.string(cents: row.planned)) · \(priorShortLabel(priorKey)) \(Money.string(cents: row.prevSpent)) · avg \(Money.string(cents: row.avgSpent))"
  }

  private func comparisonAccessibility(for row: DonutComparisonRow, priorKey: String?) -> String {
    if let priorKey {
      return "\(monthKeyShortLabel(priorKey)) \(Money.string(cents: row.prevSpent))"
    }
    return "last month \(Money.string(cents: row.prevSpent))"
  }

  /// 6-month income-vs-spend bars (income = received money, spend = the
  /// Budget-tab summary — pins to `trendPoints` by construction).
  private var incomeSpendCard: some View {
    let points = dashboard?.incomeSpend ?? []
    return VStack(alignment: .leading, spacing: 8) {
      Text("Income vs spend")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      if points.isEmpty {
        Text("No month history yet — income and spend build here as months close.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      } else {
        IncomeSpendChart(points: points)
          .frame(height: 140)
        ForEach(points, id: \.monthKey) { point in
          Button {
            router.monthKey = point.monthKey
            router.tab = .budget
          } label: {
            HStack {
              Text(monthKeyShortLabel(point.monthKey))
                .font(.subheadline)
                .foregroundStyle(.primary)
                .frame(width: 44, alignment: .leading)
              Spacer()
              Text("in \(Money.string(cents: point.income))")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
              Text("out \(Money.string(cents: point.spend))")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(point.spend > point.income ? .red : .primary)
            }
            .padding(.vertical, 8)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel(
            "\(monthKeyShortLabel(point.monthKey)): received \(Money.string(cents: point.income)), spent \(Money.string(cents: point.spend)). Open month."
          )
          if point.monthKey != points.last?.monthKey {
            Divider()
          }
        }
      }
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.denCard)
    )
  }

  /// On-budget cash flow: dated register money in vs out, off-budget account
  /// rows excluded (a dated guide like the pace curve, not the summary).
  private var cashFlowCard: some View {
    let points = dashboard?.cashFlow ?? []
    return VStack(alignment: .leading, spacing: 8) {
      Text("Cash flow · on-budget")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      if points.isEmpty {
        Text("Cash flow builds here as months close — off-budget accounts never count.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      } else {
        CashFlowChart(points: points)
          .frame(height: 120)
        ForEach(points, id: \.monthKey) { point in
          HStack {
            Text(monthKeyShortLabel(point.monthKey))
              .font(.subheadline)
              .foregroundStyle(.primary)
              .frame(width: 44, alignment: .leading)
            Spacer()
            Text("in \(Money.string(cents: point.inflow))")
              .font(.caption)
              .foregroundStyle(.secondary)
              .monospacedDigit()
            Text("net \(Money.string(cents: point.net))")
              .font(.caption)
              .monospacedDigit()
              .foregroundStyle(point.net >= 0 ? .green : .red)
          }
          .padding(.vertical, 8)
          .frame(minHeight: 44)
          .accessibilityElement(children: .combine)
          .accessibilityLabel(
            "\(monthKeyShortLabel(point.monthKey)): in \(Money.string(cents: point.inflow)), out \(Money.string(cents: point.outflow)), net \(Money.string(cents: point.net))."
          )
          if point.monthKey != points.last?.monthKey {
            Divider()
          }
        }
        Text("Off-budget account rows are excluded; trashed rows stay folded in the summary.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.denCard)
    )
  }

  /// Net-worth line with the off-budget toggle (the selector always computes
  /// both legs, so the toggle never reloads).
  private var netWorthCard: some View {
    let points = dashboard?.netWorth ?? []
    return VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("Net worth")
          .font(.headline)
          .accessibilityAddTraits(.isHeader)
        Spacer()
        ChoiceCapsule(
          label: "On-budget", selected: !showOffBudget,
          action: { showOffBudget = false })
        .frame(maxWidth: .infinity)
        .frame(minHeight: 44)
        ChoiceCapsule(
          label: "Combined", selected: showOffBudget,
          action: { showOffBudget = true })
        .frame(maxWidth: .infinity)
        .frame(minHeight: 44)
      }
      .accessibilityElement(children: .contain)
      .accessibilityLabel("Net worth line: \(showOffBudget ? "combined" : "on-budget")")
      if points.isEmpty {
        Text("Net worth builds here once accounts have balances across months.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      } else {
        NetWorthChart(points: points, showOffBudget: showOffBudget)
          .frame(height: 140)
        if let last = points.last {
          Text(
            "Now \(Money.string(cents: last.onBudget)) on-budget"
              + (showOffBudget ? " · \(Money.string(cents: last.combined)) combined" : "")
          )
          .font(.subheadline)
          .monospacedDigit()
          .accessibilityLabel(
            "Current net worth \(Money.string(cents: last.onBudget)) on-budget"
              + (showOffBudget
                ? ", \(Money.string(cents: last.combined)) combined with off-budget." : "."))
        }
        Text(showOffBudget ? "Solid green — on-budget; dashed blue — combined (shape + color, not color alone)." : "Solid green — on-budget. Toggle Combined to add off-budget as a dashed blue line.")
          .font(.caption)
          .foregroundStyle(.secondary)
          .accessibilityLabel(
            showOffBudget
              ? "Legend: solid green line is on-budget, dashed blue line is combined."
              : "Legend: solid green line is on-budget.")
      }
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.denCard)
    )
  }

  /// Reports saved to the dashboard: each runs over the live month with one
  /// tap into the full builder.
  private var savedReportsCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("Saved reports")
          .font(.headline)
          .accessibilityAddTraits(.isHeader)
        Spacer()
        Button("Build a report") {
          reportSpec = ReportSpec()
          showReports = true
        }
        .font(.subheadline)
      }
      if library.reports.isEmpty {
        Text("Pin a report to see it here — the builder lives one tap away.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      } else {
        ForEach(library.reports) { saved in
          Button {
            reportSpec = saved.spec
            showReports = true
          } label: {
            HStack {
              VStack(alignment: .leading, spacing: 2) {
                Text(saved.name)
                  .font(.subheadline)
                  .foregroundStyle(.primary)
                Text("\(saved.spec.mode.rawValue) × \(saved.spec.split.rawValue) × \(saved.spec.flow.rawValue)")
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
              Spacer()
              Text(liveReportTotal(for: saved.spec))
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel("Open saved report \(saved.name)")
          if saved.id != library.reports.last?.id {
            Divider()
          }
        }
      }
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.denCard)
    )
  }

  /// Live-month total for a saved spec (one line on the dashboard card).
  private func liveReportTotal(for spec: ReportSpec) -> String {
    let rows = runReport(
      transactions: store.transactions, spec: spec,
      context: ReportContext(
        incomeCategoryIDs: incomeCategoryIDs(in: store.month),
        categoryNames: categoryNames(in: store.month),
        categoryGroups: categoryGroups(in: store.month),
        payeeNames: Dictionary(
          uniqueKeysWithValues: store.payees.map { ($0.id, $0.name) }),
        accountNames: Dictionary(
          uniqueKeysWithValues: store.accounts.map { ($0.id, $0.nickname) })))
    return Money.string(cents: rows.reduce(0) { $0 + $1.total })
  }

  private func categoryNames(in month: BudgetMonth) -> [UUID: String] {
    Dictionary(
      uniqueKeysWithValues: month.groups.flatMap(\.categories).map { ($0.id, $0.name) })
  }

  private func categoryGroups(in month: BudgetMonth) -> [UUID: String] {
    var map: [UUID: String] = [:]
    for group in month.groups {
      for cat in group.categories { map[cat.id] = group.name }
    }
    return map
  }

  @ViewBuilder
  private var yearReviewSection: some View {
    if let review = dashboard?.yearReview, review.monthsActive > 0 {
      YearInReviewShareSection(review: review)
    }
  }

  private func breakdownCard(income: [BreakdownRow], expense: [BreakdownRow]) -> some View {
    return VStack(alignment: .leading, spacing: 8) {
      Text("Where it went")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      if !expense.isEmpty {
        ForEach(expense, id: \.id) { row in
          Button {
            if let id = row.id {
              router.showTransactions(TransactionQuery(categoryIDs: [id], includeUnassigned: false))
            }
          } label: {
            VStack(alignment: .leading, spacing: 4) {
              HStack {
                Text(row.name)
                  .font(.subheadline)
                  .foregroundStyle(.primary)
                Spacer()
                Text("\(Money.string(cents: row.spent)) · \(Int(row.share * 100))%")
                  .font(.caption)
                  .monospacedDigit()
                  .foregroundStyle(.secondary)
              }
              BudgetProgressBar(progress: row.share, tint: .green)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel(
            "\(row.name), spent \(Money.string(cents: row.spent)), \(Int(row.share * 100)) percent of expenses. Show transactions.")
        }
      }
      if !income.isEmpty {
        Divider()
        Text("Income in")
          .font(.subheadline.bold())
          .foregroundStyle(.secondary)
        ForEach(income, id: \.id) { row in
          Button {
            if let id = row.id {
              router.showTransactions(TransactionQuery(categoryIDs: [id], includeUnassigned: false))
            }
          } label: {
            HStack {
              Text(row.name)
                .font(.subheadline)
                .foregroundStyle(.primary)
              Spacer()
              Text("+\(Money.string(cents: row.spent))")
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(.green)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel("\(row.name), received \(Money.string(cents: row.spent)). Show transactions.")
        }
      }
      if expense.isEmpty && income.isEmpty {
        Text("Nothing categorized yet — put spending into categories to see the breakdown.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.denCard)
    )
  }

  private var trendCard: some View {
    // Fresh households yield a single all-zero point ([Dec(0,0)]), so
    // `trend.isEmpty` never fires. Gate the chart on real data instead.
    let hasTrend = trend.contains(where: { $0.planned != 0 || $0.spent != 0 })
    return VStack(alignment: .leading, spacing: 8) {
      Text("Budgeted vs spent")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      if let loadError {
        Text(loadError)
          .font(.footnote)
          .foregroundStyle(.orange)
          .accessibilityLabel("Trend load error: \(loadError)")
      }
      if trend.isEmpty {
        Text("No month history yet — trends build as months close.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      } else {
        if !hasTrend {
          Text("Trends build as months close.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        } else {
          TrendChart(points: trend)
            .frame(height: 140)
        }
        ForEach(trend) { point in
          Button {
            router.monthKey = point.monthKey
            router.tab = .budget
          } label: {
            HStack {
              Text(monthKeyShortLabel(point.monthKey))
                .font(.subheadline)
                .foregroundStyle(.primary)
                .frame(width: 44, alignment: .leading)
              Spacer()
              Text("planned \(Money.string(cents: point.planned))")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
              Text("spent \(Money.string(cents: point.spent))")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(point.spent > point.planned ? .red : .primary)
            }
            .padding(.vertical, 8)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel(
            "\(monthKeyShortLabel(point.monthKey)): planned \(Money.string(cents: point.planned)), spent \(Money.string(cents: point.spent)). Open month.")
          if point.monthKey != trend.last?.monthKey {
            Divider()
          }
        }
      }
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.denCard)
    )
  }

  private func leaderboardCard(leaders: [PayeeLeaderRow]) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Top payees")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      if leaders.isEmpty {
        Text("Payees show up here once you log spending — favorites and recency power the entry autocomplete.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      } else {
        ForEach(leaders, id: \.payeeID) { row in
          Button {
            router.showTransactions(
              TransactionQuery(payeeIDs: [row.payeeID]))
          } label: {
            HStack {
              VStack(alignment: .leading, spacing: 2) {
                Text(row.name)
                  .font(.subheadline)
                  .foregroundStyle(.primary)
                if let chip = row.defaultCategoryName {
                  Text(chip)
                    .font(.caption2.bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                      RoundedRectangle(cornerRadius: 6)
                        .fill(Color.denCardSubtle))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Usually \(chip)")
                }
              }
              Spacer()
              VStack(alignment: .trailing, spacing: 2) {
                Text(Money.string(cents: row.spent))
                  .font(.subheadline)
                  .monospacedDigit()
                Text("\(row.transactionCount) transaction\(row.transactionCount == 1 ? "" : "s")")
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel(
            "\(row.name), \(Money.string(cents: row.spent)) across \(row.transactionCount) transactions. Show transactions.")
          if row.payeeID != leaders.last?.payeeID {
            Divider()
          }
        }
      }
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.denCard)
    )
  }

  private var balancesCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Account balances")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      if sparks.isEmpty {
        Text("Add an account to watch balances here.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      } else {
        ForEach(sparks, id: \.id) { spark in
          Button {
            router.showTransactions(TransactionQuery(accountIDs: [spark.id]))
          } label: {
            VStack(alignment: .leading, spacing: 4) {
              HStack {
                Text(spark.nickname)
                  .font(.subheadline)
                  .foregroundStyle(.primary)
                if spark.closed {
                  Text("Closed")
                    .font(.caption2.bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                      RoundedRectangle(cornerRadius: 6)
                        .fill(Color.denCardSubtle))
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Text(Money.string(cents: spark.current))
                  .font(.subheadline)
                  .monospacedDigit()
              }
              Sparkline(values: spark.points)
                .frame(height: 32)
              Text("6-month range \(Money.string(cents: spark.min)) – \(Money.string(cents: spark.max))")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel(
            "\(spark.nickname), balance \(Money.string(cents: spark.current)). Monthly: \(spark.points.map { Money.string(cents: $0) }.joined(separator: ", ")). Show transactions.")
          if spark.id != sparks.last?.id {
            Divider()
          }
        }
      }
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.denCard)
    )
  }
}

// MARK: - Renderer-safe charts (custom shapes, no animation)

/// Daily spend bars + even-pace line. Static shapes (no animation), full
/// VoiceOver summary on the card.
public struct PaceChart: View {
  public var points: [PacePoint]
  public var today: Int

  public init(points: [PacePoint], today: Int) {
    self.points = points
    self.today = today
  }

  public var body: some View {
    GeometryReader { proxy in
      let width = proxy.size.width
      let height = proxy.size.height
      let n = max(points.count, 1)
      let maxV = max(
        points.map(\.spentCumulative).max() ?? 0,
        points.map(\.paceCumulative).max() ?? 0, 1)
      let barW = width / CGFloat(n)
      ZStack(alignment: .bottomLeading) {
        ForEach(points, id: \.day) { point in
          RoundedRectangle(cornerRadius: 1)
            .fill(point.day <= today ? Color.green.opacity(0.8) : Color.green.opacity(0.3))
            .frame(
              width: max(barW - 1, 1),
              height: height * CGFloat(point.spentCumulative) / CGFloat(maxV))
            .offset(x: CGFloat(point.day - 1) * barW)
        }
        Path { path in
          for (i, point) in points.enumerated() {
            let x = CGFloat(i) * barW + barW / 2
            let y = height - height * CGFloat(point.paceCumulative) / CGFloat(maxV)
            if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else {
              path.addLine(to: CGPoint(x: x, y: y))
            }
          }
        }
        .stroke(Color.blue, lineWidth: 2)
      }
      .accessibilityHidden(true)
    }
  }
}

/// Empty-state axes placeholder for the spend-pace card (fresh household):
/// a labeled baseline + vertical axis so the card reads as "chart with no
/// data yet" instead of blank space. Static shapes, hidden from VoiceOver —
/// the enclosing pace card Button already exposes the conditional
/// "Spend pace…" label, so this placeholder must not double-announce.
public struct PacePlaceholder: View {
  public init() {}

  public var body: some View {
    GeometryReader { proxy in
      let width = proxy.size.width
      let height = proxy.size.height
      ZStack(alignment: .bottomLeading) {
        Path { path in
          // Vertical axis.
          path.move(to: CGPoint(x: 0.5, y: 0))
          path.addLine(to: CGPoint(x: 0.5, y: height))
          // Baseline.
          path.move(to: CGPoint(x: 0, y: height - 0.5))
          path.addLine(to: CGPoint(x: width, y: height - 0.5))
        }
        .stroke(Color.secondary.opacity(0.5), lineWidth: 1)
        // Faint even-pace guide so the empty chart hints at its future shape.
        Path { path in
          path.move(to: CGPoint(x: 0, y: height - 4))
          path.addLine(to: CGPoint(x: width, y: 4))
        }
        .stroke(Color.secondary.opacity(0.25), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
      }
      .accessibilityHidden(true)
    }
    .accessibilityHidden(true)
  }
}

/// Planned (gray) vs spent (green/red) bars per month.
public struct TrendChart: View {
  public var points: [TrendPoint]

  public init(points: [TrendPoint]) {
    self.points = points
  }

  public var body: some View {
    GeometryReader { proxy in
      let width = proxy.size.width
      let height = proxy.size.height
      let n = max(points.count, 1)
      let maxV = max(
        points.map(\.planned).max() ?? 0, points.map(\.spent).max() ?? 0, 1)
      let groupW = width / CGFloat(n)
      HStack(alignment: .bottom, spacing: 0) {
        ForEach(points) { point in
          HStack(alignment: .bottom, spacing: 2) {
            RoundedRectangle(cornerRadius: 2)
              .fill(Color.secondary.opacity(0.5))
              .frame(
                width: (groupW - 8) / 2,
                height: height * CGFloat(point.planned) / CGFloat(maxV))
              .accessibilityHidden(true)
            RoundedRectangle(cornerRadius: 2)
              .fill(point.spent > point.planned ? Color.red : Color.green)
              .frame(
                width: (groupW - 8) / 2,
                height: height * CGFloat(point.spent) / CGFloat(maxV))
              .accessibilityHidden(true)
          }
          .frame(width: groupW - 4)
          .accessibilityElement(children: .ignore)
          .accessibilityLabel(
            "\(point.monthKey): planned \(Money.string(cents: point.planned)), spent \(Money.string(cents: point.spent))")
        }
      }
    }
  }
}

/// Minimal balance sparkline.
public struct Sparkline: View {
  public var values: [Int]

  public init(values: [Int]) {
    self.values = values
  }

  public var body: some View {
    GeometryReader { proxy in
      let width = proxy.size.width
      let height = proxy.size.height
      let n = max(values.count, 1)
      let maxV = max(values.max() ?? 0, 1)
      let minV = min(values.min() ?? 0, 0)
      let span = max(maxV - minV, 1)
      Path { path in
        for (i, value) in values.enumerated() {
          let x = n == 1 ? width / 2 : width * CGFloat(i) / CGFloat(n - 1)
          let y = height - height * CGFloat(value - minV) / CGFloat(span)
          if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else {
            path.addLine(to: CGPoint(x: x, y: y))
          }
        }
      }
      .stroke(Color.blue, lineWidth: 2)
      .accessibilityHidden(true)
    }
  }
}

// MARK: - Reflect Lite charts (custom shapes, no animation)

/// Spending ring: one arc per category, sized by share. Static shapes; the
/// comparison rows below carry the VoiceOver table.
public struct DonutChart: View {
  public var rows: [DonutComparisonRow]

  public init(rows: [DonutComparisonRow]) {
    self.rows = rows
  }

  // Dark amber replaces pure yellow: yellow washes out on the light card
  // (≈1.4:1 vs secondary.opacity(0.12)); this amber holds ≈3.4:1 in light
  // mode while staying distinct from orange/green in dark mode.
  private static let palette: [Color] = [
    .green, .blue, .purple, .orange, .teal, .pink,
    Color(red: 0.72, green: 0.45, blue: 0.0), .indigo,
  ]

  public var body: some View {
    GeometryReader { proxy in
      let size = min(proxy.size.width, proxy.size.height)
      let radius = size / 2 - 14
      let center = CGPoint(x: proxy.size.width / 2, y: proxy.size.height / 2)
      ZStack {
        Circle()
          .stroke(Color.secondary.opacity(0.15), lineWidth: 22)
          .frame(width: radius * 2, height: radius * 2)
          .position(center)
        ForEach(Array(rows.prefix(8).enumerated()), id: \.element.id) { index, row in
          DonutArc(
            center: center, radius: radius,
            startAngle: startAngle(upTo: index), endAngle: startAngle(upTo: index + 1),
            color: Self.palette[index % Self.palette.count])
        }
      }
      .accessibilityHidden(true)
    }
  }

  private func startAngle(upTo index: Int) -> Angle {
    let share = rows.prefix(8).prefix(index).reduce(0.0) { $0 + $1.share }
    return .degrees(-90 + share * 360)
  }
}

private struct DonutArc: View {
  var center: CGPoint
  var radius: CGFloat
  var startAngle: Angle
  var endAngle: Angle
  var color: Color

  var body: some View {
    Path { path in
      path.addArc(
        center: center, radius: radius,
        startAngle: startAngle, endAngle: endAngle, clockwise: false)
    }
    .stroke(color, lineWidth: 22)
  }
}

/// Income (teal) vs spend (green/red) bars per month.
public struct IncomeSpendChart: View {
  public var points: [IncomeSpendPoint]

  public init(points: [IncomeSpendPoint]) {
    self.points = points
  }

  public var body: some View {
    GeometryReader { proxy in
      let width = proxy.size.width
      let height = proxy.size.height
      let n = max(points.count, 1)
      let maxV = max(
        points.map(\.income).max() ?? 0, points.map(\.spend).max() ?? 0, 1)
      let groupW = width / CGFloat(n)
      HStack(alignment: .bottom, spacing: 0) {
        ForEach(points, id: \.monthKey) { point in
          HStack(alignment: .bottom, spacing: 2) {
            RoundedRectangle(cornerRadius: 2)
              .fill(Color.teal)
              .frame(
                width: (groupW - 8) / 2,
                height: height * CGFloat(point.income) / CGFloat(maxV))
              .accessibilityHidden(true)
            RoundedRectangle(cornerRadius: 2)
              .fill(point.spend > point.income ? Color.red : Color.green)
              .frame(
                width: (groupW - 8) / 2,
                height: height * CGFloat(point.spend) / CGFloat(maxV))
              .accessibilityHidden(true)
          }
          .frame(width: groupW - 4)
          .accessibilityElement(children: .ignore)
          .accessibilityLabel(
            "\(monthKeyShortLabel(point.monthKey)): received \(Money.string(cents: point.income)), spent \(Money.string(cents: point.spend))")
        }
      }
    }
  }
}

/// Monthly net cash-flow bars (green in, red out).
public struct CashFlowChart: View {
  public var points: [CashFlowPoint]

  public init(points: [CashFlowPoint]) {
    self.points = points
  }

  public var body: some View {
    GeometryReader { proxy in
      let width = proxy.size.width
      let height = proxy.size.height
      let n = max(points.count, 1)
      let maxV = max(points.map { abs($0.net) }.max() ?? 0, 1)
      let barW = width / CGFloat(n)
      ZStack(alignment: .bottomLeading) {
        ForEach(points, id: \.monthKey) { point in
          RoundedRectangle(cornerRadius: 2)
            .fill(point.net >= 0 ? Color.green : Color.red)
            .frame(
              width: max(barW - 6, 1),
              height: height * CGFloat(abs(point.net)) / CGFloat(maxV))
            .offset(
              x: CGFloat(points.firstIndex(where: { $0.monthKey == point.monthKey }) ?? 0)
                * barW + 3)
            .accessibilityHidden(true)
        }
      }
      .accessibilityHidden(true)
    }
  }
}

/// Net-worth line: on-budget (green) plus combined with off-budget (blue).
/// Static paths; the card carries the VoiceOver summary.
public struct NetWorthChart: View {
  public var points: [NetWorthPoint]
  public var showOffBudget: Bool

  public init(points: [NetWorthPoint], showOffBudget: Bool) {
    self.points = points
    self.showOffBudget = showOffBudget
  }

  public var body: some View {
    GeometryReader { proxy in
      let width = proxy.size.width
      let height = proxy.size.height
      let n = max(points.count, 1)
      let values = points.map { showOffBudget ? $0.combined : $0.onBudget }
      let baseline = points.map(\.onBudget)
      let maxV = max(values.max() ?? 0, baseline.max() ?? 0, 1)
      let minV = min(values.min() ?? 0, baseline.min() ?? 0, 0)
      let span = max(maxV - minV, 1)
      ZStack {
        linePath(values: baseline, width: width, height: height, n: n, minV: minV, span: span)
          .stroke(Color.green, lineWidth: 2)
        if showOffBudget {
          // Dashed (not just blue) so the combined leg reads without color.
          linePath(values: values, width: width, height: height, n: n, minV: minV, span: span)
            .stroke(Color.blue, style: StrokeStyle(lineWidth: 2, dash: [6, 3]))
        }
      }
      .accessibilityHidden(true)
    }
  }

  private func linePath(
    values: [Int], width: CGFloat, height: CGFloat, n: Int, minV: Int, span: Int
  ) -> Path {
    Path { path in
      for (i, value) in values.enumerated() {
        let x = n == 1 ? width / 2 : width * CGFloat(i) / CGFloat(n - 1)
        let y = height - height * CGFloat(value - minV) / CGFloat(span)
        if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else {
          path.addLine(to: CGPoint(x: x, y: y))
        }
      }
    }
  }
}

extension TrendPoint: Identifiable {
  public var id: String { monthKey }
}
