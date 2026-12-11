import Foundation
import SwiftUI

// MARK: - Today tab (plan 03: Dime + Squirrel shell)
//
// Today-first, not Budget-first. The hero is safe-to-spend (day + week) with
// a pace ring — not total balance — framed as a weekly allowance. Below it:
// a GitHub-style heatmap strip (from `paceCurve`), upcoming bills, attention
// items with deep links, and recent activity. A prominent `+` opens the
// amount-first quick-add sheet (see `QuickAddSheet` in EntrySheets.swift).
//
// All numbers derive from the store snapshot read-only. Charts are custom
// static shapes (renderer-safe, no animation → Reduce Motion safe by
// construction). Amounts respect the discreet toggle (masked as •••).
//
// Dime shape: system-first chrome, SF tabular, true-black dark (system
// backgrounds, no hard whites), one warm accent per status.
// Squirrel voice: plain-English, playful, never scolding.

// MARK: - Pure helpers (unit-tested in TodayHeroTests)

/// Safe-to-spend guidance derived from the month snapshot.
public struct SafeSpend: Equatable {
  /// Money left to spend this month (planned − spent incl. unassigned).
  public var remaining: Int
  /// Guidance for today (remaining ÷ days left, floored at 0).
  public var day: Int
  /// Guidance for the next 7 days.
  public var week: Int
  public var daysLeft: Int
  public var daysInMonth: Int
  /// Fraction of planned budget already spent (for the pace ring).
  public var progress: Double
  /// Fraction of the month elapsed (optimal-pace triangle marker).
  public var paceTarget: Double

  public init(
    remaining: Int, day: Int, week: Int, daysLeft: Int, daysInMonth: Int,
    progress: Double, paceTarget: Double
  ) {
    self.remaining = remaining
    self.day = day
    self.week = week
    self.daysLeft = daysLeft
    self.daysInMonth = daysInMonth
    self.progress = progress
    self.paceTarget = paceTarget
  }
}

public enum SpendStatus: Equatable {
  /// Under 85% of planned: calm green.
  case onTrack
  /// 85–100%: amber nudge, never scolding.
  case nudge
  /// Over planned: gentle red with guidance.
  case over
}

public func spendStatus(progress: Double) -> SpendStatus {
  if progress >= 1 { return .over }
  if progress >= 0.85 { return .nudge }
  return .onTrack
}

/// Safe-to-spend from one store read. `spent` must equal the Budget summary
/// number (assigned spend + unassigned alive rows; the retired expunge
/// ledger term is 0) — the caller passes `MonthDigest.spent` so the hero
/// can never drift from the tab.
public func safeSpend(
  planned: Int,
  spent: Int,
  monthKey: String,
  now: Date = Date(),
  calendar: Calendar = .current
) -> SafeSpend {
  let parts = monthKey.split(separator: "-").compactMap { Int($0) }
  var daysInMonth = 30
  var daysLeft = 1
  if parts.count == 2,
    let start = calendar.date(
      from: DateComponents(year: parts[0], month: parts[1], day: 1)),
    let range = calendar.range(of: .day, in: .month, for: start)
  {
    daysInMonth = range.count
    let today = calendar.component(.day, from: now)
    let thisMonth = calendar.dateComponents([.year, .month], from: now)
    if thisMonth.year == parts[0], thisMonth.month == parts[1] {
      daysLeft = max(daysInMonth - today + 1, 1)
    } else if let nowMonthStart = calendar.date(
      from: DateComponents(year: thisMonth.year, month: thisMonth.month, day: 1)),
      start > nowMonthStart
    {
      // Future month: the whole month is ahead.
      daysLeft = daysInMonth
    } else {
      // Past month: nothing left to pace.
      daysLeft = 1
    }
  }
  let remaining = planned - spent
  let day = remaining <= 0 ? 0 : remaining / daysLeft
  let progress = planned > 0 ? Double(max(spent, 0)) / Double(planned) : 0
  let elapsed: Double
  if daysInMonth > 0 {
    let comps = calendar.dateComponents([.year, .month], from: now)
    if parts.count == 2, comps.year == parts[0], comps.month == parts[1] {
      elapsed = Double(min(calendar.component(.day, from: now), daysInMonth))
        / Double(daysInMonth)
    } else {
      elapsed = 1
    }
  } else {
    elapsed = 1
  }
  // The week guidance never exceeds what is actually left: near month-end
  // day*7 would promise more than `remaining` (e.g. on the last day
  // day == remaining, so an uncapped week shows 7× the money left).
  let week = min(day * 7, max(remaining, 0))
  return SafeSpend(
    remaining: remaining, day: day, week: week, daysLeft: daysLeft,
    daysInMonth: daysInMonth, progress: progress, paceTarget: elapsed)
}

/// One heatmap cell: calendar day + spend that day.
public struct DaySpend: Equatable {
  public var day: Int
  public var cents: Int

  public init(day: Int, cents: Int) {
    self.day = day
    self.cents = cents
  }
}

/// Per-day spend deltas from the cumulative pace curve. Pure.
public func dailySpend(curve: [PacePoint]) -> [DaySpend] {
  var prev = 0
  return curve.map { point in
    let delta = max(point.spentCumulative - prev, 0)
    prev = point.spentCumulative
    return DaySpend(day: point.day, cents: delta)
  }
}

/// Heat intensity bucket 0–4 for a day, relative to the month's max day.
public func heatBucket(cents: Int, maxCents: Int) -> Int {
  guard cents > 0, maxCents > 0 else { return 0 }
  let frac = Double(cents) / Double(maxCents)
  if frac >= 0.75 { return 4 }
  if frac >= 0.5 { return 3 }
  if frac >= 0.25 { return 2 }
  return 1
}

/// One upcoming bill row. Pure data; the view deep-links each kind.
public struct UpcomingItem: Equatable, Identifiable {
  public var id: String
  public var title: String
  public var detail: String
  public var kind: Kind

  public enum Kind: Equatable {
    case paycheck(id: UUID)
    case fundDue(id: UUID)
  }

  public init(id: String, title: String, detail: String, kind: Kind) {
    self.id = id
    self.title = title
    self.detail = detail
    self.kind = kind
  }
}

/// Upcoming bills from paycheck expectations + fund due dates. Pure.
/// Excludes held-for-next-month rows (they belong to next month's pickup).
/// Sorted by due date (dateless paychecks last), so the rail reads as a
/// timeline instead of paychecks-then-funds.
public func upcomingItems(
  expectations: [IncomeExpectation],
  received: (IncomeExpectation) -> Int,
  funds: [(category: BudgetCategory, state: FundState)],
  now: Date = Date(),
  calendar: Calendar = .current,
  limit: Int = 3
) -> [UpcomingItem] {
  var dated: [(date: Date?, item: UpcomingItem)] = []
  let startOfToday = calendar.startOfDay(for: now)
  for row in expectations where !row.tombstone && !row.heldForNextMonth {
    let got = received(row)
    let missing = row.expectedAmount - got
    guard missing > 0 else { continue }
    if let due = row.expectedDate {
      let days = calendar.dateComponents(
        [.day], from: startOfToday, to: calendar.startOfDay(for: due)).day ?? 0
      if days < -30 { continue }
      let when: String
      if days < 0 {
        when = "was expected \(-days)d ago"
      } else if days == 0 {
        when = "expected today"
      } else if days == 1 {
        when = "expected tomorrow"
      } else if days <= 14 {
        when = "expected in \(days)d"
      } else {
        continue
      }
      dated.append(
        (due,
         UpcomingItem(
           id: "pay-\(row.id.uuidString)", title: row.name,
           detail: "\(Money.string(cents: missing)) still to come — \(when)",
           kind: .paycheck(id: row.id))))
    } else {
      dated.append(
        (nil,
         UpcomingItem(
           id: "pay-\(row.id.uuidString)", title: row.name,
           detail: "\(Money.string(cents: missing)) still to come this month",
           kind: .paycheck(id: row.id))))
    }
  }
  for entry in funds where entry.state.isAlive {
    guard let due = entry.state.dueDate else { continue }
    let days = calendar.dateComponents(
      [.day], from: startOfToday, to: calendar.startOfDay(for: due)).day ?? 0
    guard days >= -7, days <= 30 else { continue }
    let when: String
    if days < 0 {
      when = "was due \(-days)d ago"
    } else if days == 0 {
      when = "due today"
    } else if days == 1 {
      when = "due tomorrow"
    } else {
      when = "due in \(days)d"
    }
    let target = entry.state.targetAmount.map { Money.string(cents: $0) } ?? "no target"
    dated.append(
      (due,
       UpcomingItem(
         id: "fund-\(entry.state.id.uuidString)", title: entry.category.name,
         detail: "\(Money.string(cents: entry.category.remaining)) of \(target) — \(when)",
         kind: .fundDue(id: entry.category.id))))
  }
  // Earliest due first; dateless paychecks sink to the end in stable order.
  dated.sort { lhs, rhs in
    switch (lhs.date, rhs.date) {
    case let (l?, r?): return l < r
    case (.some, .none): return true
    case (.none, .some): return false
    case (.none, .none): return false
    }
  }
  return Array(dated.prefix(limit).map(\.item))
}

// MARK: - Today view

/// Today tab root. ScrollView + cards (renderer-safe); the hero routes to
/// Budget, categories route to filtered Track, recents route to edit.
public struct TodayView: View {
  @ObservedObject var store: BudgetStore
  var coordinator: MonthStore?
  @ObservedObject var router: DenRouter
  /// Discreet mode (plan 03): masks money as •••. Per-device, never synced.
  @AppStorage("dd.discreetToday") private var discreet = false
  /// Work-hours toggle (Finance Squirrel steal): show "≈ Xh of work" under
  /// the hero. Wage is per-device (AppStorage cents/hour), never synced.
  @AppStorage("dd.showWorkHours") private var showWorkHours = false
  @AppStorage("dd.hourlyWageCents") private var hourlyWageCents: Int = 2500
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.scenePhase) private var scenePhase
  @State private var showingQuickAdd = false
  // Plan 03 quick-add presets: home quick actions + Siri "log coffee" stage
  // a payload the hosts claim to prefill the amount-first sheet.
  @State private var quickAddPayee = ""
  @State private var quickAddCents: Int? = nil
  /// Full entry escape hatch for the quick-add "More options" link (Track
  /// parity): transfers, splits, and checks live in `TransactionEntrySheet`.
  @State private var showingFullEntry = false
  /// Bumped by onboarding actions (skip/fund/sample/discard) to force a
  /// re-read of the scoped `Onboarding` predicates. The scoped seen key
  /// (household + month) cannot mirror through `@AppStorage`, and a skip
  /// alone publishes no store change to re-render on.
  @State private var onboardingRevision = 0
  /// Local preview toggle — static rows, no store writes until "Use sample".
  @State private var showingSamplePreview = false
  /// Discard confirmation, hosted on the sample banner.
  @State private var showingDiscardConfirmation = false
  /// VoiceOver focus target: the banner heading, claimed right after
  /// "Use this sample" morphs the welcome card into the dashboard + banner.
  @AccessibilityFocusState private var sampleBannerFocused: Bool

  public init(store: BudgetStore, coordinator: MonthStore? = nil, router: DenRouter) {
    self.store = store
    self.coordinator = coordinator
    self.router = router
  }

  private var digest: MonthDigest {
    makeMonthDigest(
      month: store.month,
      transactions: store.transactions,
      expungedUnassignedCents: store.expungedUnassignedCents,
      unassignedFundNames: store.unassignedFunds.map(\.category.name),
      rolloverDraftKey: draftKey)
  }

  /// The rollover draft waiting for review (plan 10 → 14): the newest draft
  /// by monthKey, if any. Descriptors append in creation order, so the max
  /// key (not the first match) is the newest draft.
  private var draftKey: String? {
    coordinator?.descriptors.filter { $0.state == .draft }.map(\.monthKey).max()
  }

  /// First-run mode: a brand-new household whose owner has not yet
  /// funded, sampled, or skipped. Closed months never show onboarding.
  private var showWelcome: Bool {
    _ = onboardingRevision
    guard !store.isClosed else { return false }
    return Onboarding.isNewHousehold(for: store)
      && !Onboarding.hasSeen(for: store)
      && !Onboarding.hasSample(for: store)
  }

  /// Sample-loaded mode: the normal dashboard renders, topped by a slim
  /// banner with Discard — no welcome card, no Fund, no Skip.
  private var showSampleBanner: Bool {
    _ = onboardingRevision
    guard !store.isClosed else { return false }
    return Onboarding.hasSample(for: store)
  }

  private func dismissWelcome() {
    showingSamplePreview = false
    Onboarding.markSeen(for: store)
    onboardingRevision += 1
  }

  private var heroSpend: SafeSpend {
    let d = digest
    return safeSpend(
      planned: EnvelopeMath.totalPlanned(store.month),
      spent: d.spent,
      monthKey: store.month.monthKey)
  }

  private var curve: [PacePoint] {
    paceCurve(month: store.month, transactions: store.transactions)
  }

  private var upcoming: [UpcomingItem] {
    upcomingItems(
      expectations: store.liveExpectations,
      received: { store.receivedAmount(for: $0) },
      funds: store.liveFunds)
  }

  private var pendingSyncCount: Int {
    store.pendingUploadTransactionIDs.count
  }

  /// Truthful sync-dot copy: the count covers `.transaction` envelopes only
  /// (per-row pending dots in Track use the same predicate), so the label
  /// says "transactions", never "all changes".
  private var syncSummary: String {
    pendingSyncCount == 0
      ? "All transactions synced" : "\(pendingSyncCount) transactions waiting to sync"
  }

  public var body: some View {
    NavigationStack {
      ScrollView {
        contentStack
      }
      .background(Color.denBase)
      .navigationTitle("Today")
      .toolbar {
        // The one canonical Skip (first-run mode only): dismiss from the
        // nav bar without scrolling to the card.
        if showWelcome {
          ToolbarItem(placement: .cancellationAction) {
            Button("Skip") { dismissWelcome() }
              .accessibilityLabel("Skip welcome")
              .accessibilityHint("Dismiss the welcome card")
          }
        }
        ToolbarItem(placement: .primaryAction) {
          // Global + (plan 03): Today gets the same amount-first entry as
          // Track so logging never requires a tab switch.
          Button {
            quickAddPayee = ""
            quickAddCents = nil
            showingQuickAdd = true
          } label: {
            Label("Add transaction", systemImage: "plus")
          }
          .accessibilityLabel("Add transaction")
          .accessibilityHint("Log spending quickly. More options for transfer, split, check.")
        }
        // Today display options as an explicit ellipsis Menu in
        // .primaryAction, so it renders as the second element of the
        // top-right pill next to "+". (A lone .secondaryAction icon is
        // collapsed by the system into its own "…" overflow — tapping it
        // surfaced one cryptic icon-only item and read as dead. Both
        // items here are narrow icons, so two primary actions don't
        // crowd like MonthlyPlanView's textual menu would.) Invariant-
        // label Toggles: the label never flips, the system switch/
        // checkmark carries the on-state ("Hide amounts" on = amounts
        // hidden). The work-hours toggle shares its @AppStorage with
        // the hero button, which stays (the hero is where the work-
        // hours line appears); it is gated off in welcome state, where
        // the hero doesn't render and the toggle would be inert.
        ToolbarItem(placement: .primaryAction) {
          Menu {
            Toggle(
              isOn: Binding(
                get: { discreet },
                set: { newValue in withMotion { discreet = newValue } })
            ) {
              Label("Hide amounts", systemImage: "eye.slash")
            }
            if !showWelcome {
              Toggle(
                isOn: Binding(
                  get: { showWorkHours },
                  set: { newValue in withMotion { showWorkHours = newValue } })
              ) {
                Label("Show work hours", systemImage: "clock")
              }
            }
          } label: {
            Image(systemName: "ellipsis")
          }
          .accessibilityLabel("Today options")
          .accessibilityHint("Display options for Today")
        }
      }
      .sheet(isPresented: $showingQuickAdd) {
        QuickAddSheet(
          store: store, presetPayee: quickAddPayee, presetCents: quickAddCents,
          onMoreOptions: { showingFullEntry = true },
          onOpenBudget: {
            DispatchQueue.main.async { router.tab = .budget }
          })
      }
      .sheet(isPresented: $showingFullEntry) {
        TransactionEntrySheet(
          store: store,
          onGoAccounts: {
            showingFullEntry = false
            DispatchQueue.main.async { router.tab = .accounts }
          })
      }
      .onReceive(NotificationCenter.default.publisher(for: .quickAddRequested)) { _ in
        claimQuickAdd()
      }
      .onAppear {
        claimQuickAdd()
        writeWidgetSnapshot()
      }
      .onChange(of: router.quickAddRequested) { _, requested in
        if requested {
          _ = router.consumeQuickAdd()
          showingQuickAdd = true
        }
      }
      // The hero paces plan totals AND amounts: a plan edit or an amount
      // edit keeps `transactions.count` fixed while moving `spent`/`assigned`,
      // so observe the actual snapshot inputs (plus the month) instead of the
      // count. Stale widget snapshots (P1-1) came from watching the count.
      .onChange(of: digest.spent) { _, _ in writeWidgetSnapshot() }
      .onChange(of: digest.assigned) { _, _ in writeWidgetSnapshot() }
      .onChange(of: store.month.monthKey) { _, _ in writeWidgetSnapshot() }
      // Overnight rollover: safe-to-spend divides by days left, so a snapshot
      // written yesterday is stale math today even with identical totals.
      // Rewriting on every foreground covers the real case (suspended
      // overnight, reopened in the morning).
      .onChange(of: scenePhase) { _, newPhase in
        if newPhase == .active { writeWidgetSnapshot() }
      }
    }
  }

  /// Claim a staged quick-add launch (P1-3): only when Today is the visible
  /// tab, so hidden tabs never arm stale sheets. An armed router one-shot
  /// opens the sheet AND drains any staged Siri / quick-action payload onto
  /// it, so the prefill never pops later over an unrelated context.
  /// Cold-start requests staged before hosts existed are picked up on
  /// appear. A sheet already open PRESERVES the payload for the next open
  /// (never drain mid-add).
  private func claimQuickAdd() {
    if router.quickAddRequested {
      _ = router.consumeQuickAdd()
      // Sheet already open: the request is satisfied — leave any staged
      // inbox payload for the next open.
      guard !showingQuickAdd else { return }
      if let req = QuickAddLaunchInbox.claim() {
        quickAddPayee = req.payee
        quickAddCents = req.cents
      } else {
        quickAddPayee = ""
        quickAddCents = nil
      }
      showingQuickAdd = true
      return
    }
    guard router.tab == .today else { return }
    guard !showingQuickAdd else { return }
    guard let req = QuickAddLaunchInbox.claim() else { return }
    quickAddPayee = req.payee
    quickAddCents = req.cents
    showingQuickAdd = true
  }

  /// Best-effort widget handoff (plan 03 design-first): no store changes,
  /// no network — the widget reads this file on its next timeline refresh.
  /// Writes through the shared-container directory so this path and the
  /// `BudgetStore.persistSnapshot` hook can never disagree (the hook covers
  /// every persist; these observers cover foregrounding with no mutations,
  /// e.g. overnight rollover).
  private func writeWidgetSnapshot() {
    let snapshot = makeTodayWidgetSnapshot(
      month: store.month,
      transactions: store.transactions,
      expungedUnassignedCents: store.expungedUnassignedCents)
    TodaySnapshotStore.write(
      snapshot,
      to: TodaySnapshotStore.directory(
        fallback: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
          ?? FileManager.default.temporaryDirectory))
  }

  private func withMotion(_ apply: () -> Void) {
    if reduceMotion {
      apply()
    } else {
      withAnimation(.easeInOut(duration: 0.2), apply)
    }
  }

  /// Digest column without navigation/scroll chrome, for the screenshot
  /// harness. Public for the harness only.
  public var contentStack: some View {
    // The digest builds ONCE per body evaluation (plan 14 review P1-5):
    // the cards slice it instead of each recomputing sorts/filters.
    let d = digest
    let hero = heroSpend
    let days = dailySpend(curve: curve)
    let coming = upcoming
    return VStack(spacing: 16) {
      if showWelcome {
        // Compact empty state centers on screen (P2-12): spacers push the
        // welcome card to the middle instead of hugging the top.
        Spacer(minLength: 60)
        welcomeCard
        Spacer(minLength: 60)
      } else {
        if showSampleBanner {
          sampleBanner
        }
        greetingHeader
        safeSpendHero(hero)
        heatmapCard(days: days)
        upcomingCard(items: coming)
        attentionCard(items: d.attention)
        recentsCard(recents: d.recents)
      }
    }
    .padding()
  }

  // MARK: Sections

  private var greetingHeader: some View {
    HStack(alignment: .top) {
      VStack(alignment: .leading, spacing: 2) {
        Text("\(dayGreeting()), here's your money.")
          .font(.title2.bold())
          .accessibilityAddTraits(.isHeader)
        Text(store.month.monthKey.monthTitle)
          .font(.subheadline)
          .foregroundStyle(.secondary)
      }
      Spacer()
      syncDot
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel("\(dayGreeting()). \(store.month.monthKey.monthTitle) summary. \(syncSummary).")
  }

  /// Truthful sync dot (plan 03): green when every transaction is uploaded,
  /// amber with a count while the outbox still holds this device's rows.
  /// The count covers `.transaction` envelopes only (per-row dots in Track
  /// share the predicate) — the label says "transactions", never "all changes".
  private var syncDot: some View {
    HStack(spacing: 4) {
      Circle()
        .fill(pendingSyncCount == 0 ? Color.green : Color.orange)
        .frame(width: 8, height: 8)
        .accessibilityHidden(true)
      if pendingSyncCount > 0 {
        Text("\(pendingSyncCount)")
          .font(.caption2.bold())
          .monospacedDigit()
          .foregroundStyle(.secondary)
      }
    }
    .accessibilityLabel(syncSummary)
  }

  // MARK: Safe-to-spend hero

  private func safeSpendHero(_ hero: SafeSpend) -> some View {
    let status = spendStatus(progress: hero.progress)
    return VStack(alignment: .leading, spacing: 12) {
      Button {
        router.tab = .budget
      } label: {
        HStack(spacing: 16) {
          PaceRing(progress: hero.progress, target: hero.paceTarget, status: status)
            .frame(width: 84, height: 84)
          VStack(alignment: .leading, spacing: 2) {
            Text("Safe to spend today")
              .font(.subheadline)
              .foregroundStyle(.secondary)
              .accessibilityAddTraits(.isHeader)
            Text(masked(hero.day))
              .font(.largeTitle.bold())
              .monospacedDigit()
              .minimumScaleFactor(0.6)
              .lineLimit(1)
              .foregroundStyle(heroColor(status))
            Text("this week: \(masked(hero.week))")
              .font(.subheadline.bold())
              .monospacedDigit()
              .foregroundStyle(.primary)
          }
          Spacer()
          Image(systemName: "chevron.right")
            .font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel(
        "Safe to spend \(masked(hero.day)) today, \(masked(hero.week)) this week. \(heroCopy(hero, status: status))")
      .accessibilityHint("Open the Budget tab")
      Text(heroCopy(hero, status: status))
        .font(.footnote)
        .foregroundStyle(status == .over ? .red : .secondary)
        .fixedSize(horizontal: false, vertical: true)
      if showWorkHours, !discreet, hourlyWageCents > 0 {
        Text("That's ≈ \(workHours(cents: hero.day)) of work — money keeps you free.")
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityLabel("Safe to spend today equals \(workHours(cents: hero.day)) of work.")
      }
      HStack(spacing: 12) {
        Button {
          showingQuickAdd = true
        } label: {
          Label("Log spending", systemImage: "plus.circle.fill")
            .font(.subheadline.bold())
            .foregroundStyle(.green)
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Log spending now")
        .accessibilityHint("Opens the quick-add sheet")
        Spacer()
        Button {
          withMotion { showWorkHours.toggle() }
        } label: {
          Text(showWorkHours ? "Hide work hours" : "Show work hours")
            .font(.caption.bold())
            .foregroundStyle(.secondary)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(showWorkHours ? "Hide work-hours equivalent" : "Show work-hours equivalent")
      }
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.denCard)
    )
  }

  private func workHours(cents: Int) -> String {
    let hours = Double(max(cents, 0)) / Double(max(hourlyWageCents, 1))
    if hours < 0.1 { return "a few minutes" }
    if hours < 1 { return "\(Int((hours * 60).rounded())) min" }
    return String(format: "%.1fh", hours)
  }

  private func masked(_ cents: Int) -> String {
    discreet ? "•••" : Money.string(cents: cents)
  }

  private func heroColor(_ status: SpendStatus) -> Color {
    switch status {
    case .onTrack: return .green
    case .nudge: return .orange
    case .over: return .red
    }
  }

  private func heroCopy(_ hero: SafeSpend, status: SpendStatus) -> String {
    switch status {
    case .over:
      let over = -hero.remaining
      return "\(masked(over)) over — adjust or roll over? No scolding, just math."
    case .nudge:
      return "\(masked(hero.remaining)) left for the next \(hero.daysLeft) day\(hero.daysLeft == 1 ? "" : "s") — pacing close to plan."
    case .onTrack:
      if hero.remaining <= 0 && hero.progress <= 0 {
        return "Nothing placed yet — fund your first envelope to start pacing."
      }
      return "\(masked(hero.remaining)) left for the next \(hero.daysLeft) day\(hero.daysLeft == 1 ? "" : "s")."
    }
  }

  // MARK: Heatmap

  private func heatmapCard(days: [DaySpend]) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("Daily rhythm")
          .font(.headline)
          .accessibilityAddTraits(.isHeader)
        Spacer()
        Text("this month")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      if days.isEmpty {
        Text("No days yet — your spending rhythm appears here.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      } else {
        HeatmapStrip(days: days)
          .accessibilityHidden(true)
        heatmapLegend(days: days)
          .accessibilityLabel(heatmapSummary(days: days, discreet: discreet))
      }
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.denCard)
    )
  }

  private func heatmapLegend(days: [DaySpend]) -> some View {
    let active = days.filter { $0.cents > 0 }.count
    let total = days.reduce(0) { $0 + $1.cents }
    return Text("\(active) active day\(active == 1 ? "" : "s") · \(masked(total)) total")
      .font(.caption)
      .monospacedDigit()
      .foregroundStyle(.secondary)
  }

  private func heatmapSummary(days: [DaySpend], discreet: Bool = false) -> String {
    let active = days.filter { $0.cents > 0 }.count
    let total = days.reduce(0) { $0 + $1.cents }
    // Discreet mode masks the total here too — the visual legend masks, so
    // VoiceOver must never read the raw number (P1-2).
    let totalCopy = discreet ? "hidden total" : "\(Money.string(cents: total)) total this month"
    return "Daily rhythm. \(active) active days, \(totalCopy)."
  }

  // MARK: Upcoming

  /// Detail text with discreet masking applied (visual + VoiceOver share it
  /// so the eye toggle never leaks amounts to the speech channel).
  private func displayDetail(_ item: UpcomingItem) -> String {
    discreet ? item.detail.maskedAmounts : item.detail
  }

  private func upcomingIcon(_ item: UpcomingItem) -> String {
    switch item.kind {
    case .paycheck: return "dollarsign.circle"
    case .fundDue: return "calendar"
    }
  }

  @ViewBuilder
  private func upcomingCard(items: [UpcomingItem]) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Coming up")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      if items.isEmpty {
        Text("Nothing on the horizon — paychecks you expect and fund due dates land here.")
          .font(.footnote)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      } else {
        ForEach(items) { item in
          Button {
            switch item.kind {
            case .paycheck:
              router.tab = .budget
            case .fundDue(let id):
              router.showTransactions(
                TransactionQuery(categoryIDs: [id], includeUnassigned: false))
            }
          } label: {
            HStack(spacing: 10) {
              Image(systemName: upcomingIcon(item))
                .foregroundStyle(.blue)
                .frame(width: 24)
                .accessibilityHidden(true)
              VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                  .font(.subheadline)
                  .foregroundStyle(.primary)
                Text(displayDetail(item))
                  .font(.caption)
                  .foregroundStyle(.secondary)
                  .fixedSize(horizontal: false, vertical: true)
              }
              Spacer()
              Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel("\(item.title). \(displayDetail(item))")
          if item.id != items.last?.id {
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

  // MARK: Attention + recents (plan 14, kept)

  @ViewBuilder
  private func attentionCard(items: [AttentionItem]) -> some View {
    if !items.isEmpty {
      VStack(alignment: .leading, spacing: 8) {
        Text("Needs attention")
          .font(.headline)
          .accessibilityAddTraits(.isHeader)
        ForEach(items.indices, id: \.self) { index in
          attentionRow(items[index])
          if index != items.count - 1 {
            Divider()
          }
        }
      }
      .padding()
      .background(
        RoundedRectangle(cornerRadius: 12)
          .fill(Color.orange.opacity(0.1))
      )
    }
  }

  private func attentionRow(_ item: AttentionItem) -> some View {
    Button {
      switch item {
      case .overspent:
        router.tab = .budget
      case .unassignedFunds:
        router.tab = .accounts
      case .pending:
        router.showTransactions(TransactionQuery(scope: .pendingOnly))
      case .rolloverDraft(let key):
        router.monthKey = key
        router.tab = .budget
      }
    } label: {
      HStack(spacing: 10) {
        Image(systemName: attentionIcon(item))
          .foregroundStyle(.orange)
          .frame(width: 24)
          .accessibilityHidden(true)
        Text(attentionCopy(item))
          .font(.subheadline)
          .foregroundStyle(.primary)
          .multilineTextAlignment(.leading)
          .fixedSize(horizontal: false, vertical: true)
        Spacer()
        Image(systemName: "chevron.right")
          .font(.caption)
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
      }
      .padding(.vertical, 4)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel("\(attentionCopy(item)). Open.")
  }

  private func attentionIcon(_ item: AttentionItem) -> String {
    switch item {
    case .overspent: return "exclamationmark.circle"
    case .unassignedFunds: return "tray.and.arrow.down"
    case .pending: return "circle.dashed"
    case .rolloverDraft: return "pencil.circle"
    }
  }

  private func attentionCopy(_ item: AttentionItem) -> String {
    switch item {
    case .overspent(let ids):
      return "\(ids.count) categor\(ids.count == 1 ? "y" : "ies") overspent — cover the gap"
    case .unassignedFunds(let names):
      return "\(names.count) fund\(names.count == 1 ? "" : "s") still need a home (\(names.joined(separator: ", ")))"
    case .pending(let count):
      return "\(count) transaction\(count == 1 ? "" : "s") waiting to clear"
    case .rolloverDraft(let key):
      return "Review the \(key.monthTitle) rollover draft"
    }
  }

  @ViewBuilder
  private func recentsCard(recents: [BudgetTransaction]) -> some View {
    if !recents.isEmpty {
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Text("Recent activity")
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
          Spacer()
          Button("See all") { router.tab = .track }
            .font(.footnote.bold())
            .foregroundStyle(.blue)
            .buttonStyle(.plain)
        }
        ForEach(recents) { tx in
          Button {
            router.editTransaction(tx.id)
          } label: {
            HStack {
              VStack(alignment: .leading, spacing: 1) {
                Text(tx.payee)
                  .font(.subheadline)
                  .foregroundStyle(.primary)
                  .lineLimit(2)
                Text(tx.date.formatted(.dateTime.month(.abbreviated).day()))
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
              Spacer()
              Text(masked(tx.amountCents))
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(.primary)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel("\(tx.payee), \(masked(tx.amountCents)). Edit.")
          if tx.id != recents.last?.id {
            Divider()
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

  /// Sample-loaded banner (lane A): slim strip over the normal dashboard
  /// while a seeded sample lives in the shared budget. Discard is the only
  /// action here — no Fund, no Skip — and it asks first.
  private var sampleBanner: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Sample household is loaded")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
        .accessibilityFocused($sampleBannerFocused)
      Text("This sample is part of your shared household budget — discarding it removes it on all your devices. Envelopes and transactions you added yourself are kept, and spending you filed into sample envelopes is moved to Unassigned, not deleted.")
        .font(.footnote)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      Button(role: .destructive) {
        showingDiscardConfirmation = true
      } label: {
        Text("Discard sample")
          .font(.footnote.bold())
          .frame(minHeight: 44)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityHint("Remove the sample household everywhere. Your own envelopes and transactions are kept.")
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.denCard)
    )
    .confirmationDialog(
      "Remove the sample household?",
      isPresented: $showingDiscardConfirmation,
      titleVisibility: .visible
    ) {
      Button("Discard sample", role: .destructive) {
        Onboarding.discardSample(store: store)
        onboardingRevision += 1
        showingDiscardConfirmation = false
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Envelopes and transactions you added yourself are kept. Spending you filed into sample envelopes is moved to Unassigned, not deleted. This removes the sample on all your devices.")
    }
  }

  /// First-run trust (lane A): no login wall, straight into tracking.
  /// One-tap "Fund your first envelope" and a reversible sample-household
  /// preview; Skip lives only in the nav bar (see `showWelcome`).
  private var welcomeCard: some View {
    VStack(spacing: 10) {
      Image(systemName: "calendar.circle")
        .font(.largeTitle)
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)
      Text("\(dayGreeting())! Let's set up your Den.")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      Text("One tap sets up $3,000 planned income and a $400 Groceries envelope — or peek at a sample first. Log spending in Track, and come back here for a daily glance.")
        .font(.footnote)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
      // EmptyState prominent recipe (TrustStates): 44pt frame inside the
      // label, system bordered-prominent paint — no custom fill.
      Button {
        Onboarding.fundFirstEnvelope(store: store)
        onboardingRevision += 1
        router.tab = .budget
      } label: {
        Label("Fund your first envelope", systemImage: "plus.circle")
          .frame(minHeight: 44)
          .contentShape(Rectangle())
      }
      .buttonStyle(.borderedProminent)
      .accessibilityHint("Set up planned income and a Groceries envelope, then open the Budget tab")
      Button {
        showingSamplePreview.toggle()
      } label: {
        Text(showingSamplePreview ? "Hide sample preview" : "Preview a sample household")
          .font(.footnote.bold())
          .foregroundStyle(.blue)
          .frame(minHeight: 44)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityHint(
        showingSamplePreview
          ? "Hide the sample preview. Nothing has changed in your budget."
          : "Show what a filled household looks like, without changing your budget")
      if showingSamplePreview {
        samplePreviewCard
      }
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 24)
    .padding(.horizontal)
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.denCard)
    )
    // Contain, never combine, and no container-level label: every action
    // carries its own label/hint and stays separately reachable.
    .accessibilityElement(children: .contain)
  }

  /// Static sample preview — display only; "Use this sample" adds the
  /// sample to the shared budget (removable anytime from the banner).
  private var samplePreviewCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Sample household · \(Money.string(cents: Onboarding.samplePreviewIncome)) planned")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      ForEach(Onboarding.samplePreviewRows, id: \.name) { row in
        HStack {
          Text(row.name)
            .font(.footnote)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
          Spacer()
          Text("\(Money.string(cents: row.spent)) of \(Money.string(cents: row.planned))")
            .font(.footnote)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: true, vertical: true)
        }
        .accessibilityLabel("\(row.name), spent \(Money.string(cents: row.spent)) of \(Money.string(cents: row.planned))")
      }
      Divider()
      Text("Recent sample spending")
        .font(.footnote.bold())
      ForEach(Onboarding.samplePreviewTransactions, id: \.payee) { tx in
        HStack {
          Text(tx.payee)
            .font(.footnote)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
          Spacer()
          Text(Money.string(cents: tx.amount))
            .font(.footnote)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: true, vertical: true)
        }
        .accessibilityLabel("\(tx.payee), \(Money.string(cents: tx.amount))")
      }
      Button {
        Onboarding.loadSample(store: store)
        onboardingRevision += 1
        showingSamplePreview = false
        // The welcome card morphs into dashboard + banner; claim VoiceOver
        // focus on the banner heading once it has rendered.
        DispatchQueue.main.async { sampleBannerFocused = true }
      } label: {
        Text("Use this sample")
          .font(.footnote.bold())
          .foregroundStyle(.green)
          .frame(minHeight: 44)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .padding(.top, 4)
      .accessibilityHint("Add this sample to your budget. Discard anytime.")
      Text("Just a look — nothing lands in your budget until you tap Use this sample. Loading adds it to your shared household budget and syncs it to your other devices; discarding removes it everywhere.")
        .font(.footnote)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.denCardSubtle)
    )
  }
}

// MARK: - Pace ring

/// Circular spend-vs-plan ring with an optimal-pace triangle marker.
/// Static shapes only (Reduce Motion safe by construction).
public struct PaceRing: View {
  public var progress: Double
  public var target: Double
  public var status: SpendStatus

  public init(progress: Double, target: Double, status: SpendStatus) {
    self.progress = progress
    self.target = target
    self.status = status
  }

  private var tint: Color {
    switch status {
    case .onTrack: return .green
    case .nudge: return .orange
    case .over: return .red
    }
  }

  public var body: some View {
    GeometryReader { proxy in
      let side = min(proxy.size.width, proxy.size.height)
      let lineWidth: CGFloat = 10
      let radius = max((side - lineWidth) / 2 - 8, 8)
      ZStack {
        Circle()
          .stroke(Color.secondary.opacity(0.2), lineWidth: lineWidth)
        Circle()
          .trim(from: 0, to: CGFloat(min(max(progress, 0), 1)))
          .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
          .rotationEffect(.degrees(-90))
        // Optimal-pace triangle: where even spending should be today.
        // The marker rides a full-size layer so the rotation pivots around
        // the ring center, not the marker itself.
        ZStack {
          TriangleMarker()
            .fill(Color.blue)
            .frame(width: 12, height: 10)
            .offset(y: -radius)
        }
        .frame(width: side, height: side)
        .rotationEffect(.degrees(360 * min(max(target, 0), 1)))
      }
    }
    .accessibilityHidden(true)
  }
}

private struct TriangleMarker: Shape {
  func path(in rect: CGRect) -> Path {
    var path = Path()
    path.move(to: CGPoint(x: rect.midX, y: rect.maxY))
    path.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
    path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
    path.closeSubpath()
    return path
  }
}

// MARK: - Heatmap strip

/// GitHub-style month heatmap: one rounded cell per day, intensity by share
/// of the month's max day. Static shapes (no animation).
public struct HeatmapStrip: View {
  public var days: [DaySpend]

  public init(days: [DaySpend]) {
    self.days = days
  }

  private let columns = Array(
    repeating: GridItem(.flexible(), spacing: 3), count: 7)

  public var body: some View {
    LazyVGrid(columns: columns, spacing: 3) {
      ForEach(days, id: \.day) { day in
        RoundedRectangle(cornerRadius: 3)
          .fill(heatColor(bucket: heatBucket(cents: day.cents, maxCents: maxDay)))
          .frame(minHeight: 16)
          .frame(height: 16)
      }
    }
  }

  private var maxDay: Int {
    days.map(\.cents).max() ?? 0
  }

  private func heatColor(bucket: Int) -> Color {
    switch bucket {
    case 4: return .green
    case 3: return .green.opacity(0.7)
    case 2: return .green.opacity(0.45)
    case 1: return .green.opacity(0.25)
    default: return Color.secondary.opacity(0.15)
    }
  }
}

private extension String {
  /// "2026-12" → "December 2026".
  var monthTitle: String {
    let parts = split(separator: "-").compactMap { Int($0) }
    guard parts.count == 2 else { return self }
    let comps = DateComponents(year: parts[0], month: parts[1])
    guard let date = Calendar.current.date(from: comps) else { return self }
    return date.formatted(.dateTime.year().month(.wide))
  }
}

extension String {
  /// Discreet-mode masking for composed strings (upcoming details).
  /// Masks MONEY (currency-symbol amounts like "$1,234" and decimal amounts
  /// like "1,234.00") but leaves day counts ("in 3d") readable — a word-split
  /// on $€£ alone misses bare-decimal amounts and leaks them. Day counts
  /// never carry decimals; `Money.string` always renders two, so decimals
  /// are the money signal.
  var maskedAmounts: String {
    let pattern = #"[$€£]\s?[\d,]+(\.\d{2})?|\b\d[\d,]*\.\d{2}\b"#
    guard let regex = try? NSRegularExpression(pattern: pattern) else {
      return components(separatedBy: " ").map { word in
        word.contains("$") || word.contains("€") || word.contains("£") ? "•••" : word
      }.joined(separator: " ")
    }
    let range = NSRange(startIndex..., in: self)
    return regex.stringByReplacingMatches(
      in: self, range: range, withTemplate: "•••")
  }
}
