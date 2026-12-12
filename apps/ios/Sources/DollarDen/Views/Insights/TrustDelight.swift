import Foundation
import SwiftUI

#if canImport(UIKit)
  import UIKit
#endif

// MARK: - Trust · Delight (plan 03 §9–10, lane G)
//
// Playful layer on top of the trust shell: work-hours cost toggle, a
// GitHub-style month heatmap, and the month-end Finance Awareness Quiz.
// All numbers derive from the existing read-only selectors
// (`paceCurve`, `trendPoints`, `EnvelopeMath`) — this file adds no store
// math, no persistence beyond per-device UserDefaults, and no network.

// MARK: - Work hours (plan 03 §10.5: "this = 2.4h of work")

/// Pure work-hours math + per-device wage memory. The wage is the local
/// hourly rate in cents/hour; hours = dollars / wage. `nil` wage (never
/// set, zero, negative) means "no wage yet" — callers prompt instead of
/// dividing.
public enum WorkHours {
  public static func wageKey() -> String { "dd.hourlyWageCents" }
  public static func enabledKey() -> String { "dd.workHoursEnabled" }

  public static func loadWageCents(defaults: UserDefaults = .standard) -> Int? {
    let raw = defaults.integer(forKey: wageKey())
    return raw > 0 ? raw : nil
  }

  public static func saveWageCents(_ cents: Int?, defaults: UserDefaults = .standard) {
    if let cents, cents > 0 {
      defaults.set(cents, forKey: wageKey())
    } else {
      defaults.removeObject(forKey: wageKey())
    }
  }

  public static func loadEnabled(defaults: UserDefaults = .standard) -> Bool {
    defaults.bool(forKey: enabledKey())
  }

  public static func saveEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
    defaults.set(enabled, forKey: enabledKey())
  }

  /// Hours of work for `cents` at `hourlyWageCents`/hour. `nil` when the
  /// wage is missing or non-positive (never divide by zero). Negative
  /// cents (a refund-heavy total) clamp to 0h rather than "-1.2h".
  public static func hours(cents: Int, hourlyWageCents: Int?) -> Double? {
    guard let wage = hourlyWageCents, wage > 0 else { return nil }
    return Double(max(cents, 0)) / Double(wage)
  }

  /// "2.4h" (one decimal, locale-independent); "—" when there is no usable wage.
  public static func formatted(cents: Int, hourlyWageCents: Int?) -> String {
    guard let h = hours(cents: cents, hourlyWageCents: hourlyWageCents) else { return "—" }
    return String(format: "%.1fh", locale: Locale(identifier: "en_US_POSIX"), h)
  }

  /// "Spent $48.00 = 2.4h of work" or `nil` when no wage is set.
  /// Negative cents clamp to $0.00 / 0.0h (same clamp as `hours`).
  public static func costLine(label: String, cents: Int, hourlyWageCents: Int?) -> String? {
    guard hours(cents: cents, hourlyWageCents: hourlyWageCents) != nil else { return nil }
    return "\(label) \(Money.string(cents: max(cents, 0))) = \(formatted(cents: cents, hourlyWageCents: hourlyWageCents)) of work"
  }
}

// MARK: - Month heatmap (plan 03 §10.6, GitHub-style month view)

/// One heatmap day: 1-based `day`, that day's spend, and the GitHub-style
/// intensity `level` (0 = none … 4 = hottest). Pure.
public struct HeatDay: Equatable {
  public var day: Int
  public var spend: Int
  public var level: Int

  public init(day: Int, spend: Int, level: Int) {
    self.day = day
    self.spend = spend
    self.level = level
  }
}

public enum SpendHeatmap {
  /// Per-day spend decoded from the cumulative `paceCurve` (read-only):
  /// day N = curve[N] − curve[N−1]. Curve order is day-ascending by
  /// construction; a defensive sort keeps the diff sane. The `max(..., 0)`
  /// clamp hides refunds (a net-negative day reads as $0): the heatmap is
  /// a spend-intensity guide, not a ledger — the register stays authoritative.
  public static func daySpend(curve: [PacePoint]) -> [Int] {
    let sorted = curve.sorted(by: { $0.day < $1.day })
    var prev = 0
    return sorted.map { point in
      let daily = max(point.spentCumulative - prev, 0)
      prev = point.spentCumulative
      return daily
    }
  }

  /// GitHub-style buckets: 0 for no spend, else quartiles of the month's
  /// max day. Thresholds match TodayView.heatBucket (≥25%→2, ≥50%→3,
  /// ≥75%→4) via direct reuse below. Deterministic; pinned by
  /// `TrustDelightTests`.
  public static func levels(curve: [PacePoint]) -> [HeatDay] {
    let sorted = curve.sorted(by: { $0.day < $1.day })
    let daily = daySpend(curve: sorted)
    let maxDay = daily.max() ?? 0
    return zip(sorted, daily).map { point, spend in
      HeatDay(day: point.day, spend: spend, level: level(spend: spend, maxDay: maxDay))
    }
  }

  public static func level(spend: Int, maxDay: Int) -> Int {
    // Reuse Today's bucket verbatim (public, same signature shape):
    // thresholds are ≥25%→2, ≥50%→3, ≥75%→4, 0 for no spend. One
    // definition, no drift between the two heatmaps.
    heatBucket(cents: spend, maxCents: maxDay)
  }
}

// MARK: - Finance Awareness Quiz (plan 03 §10.7, month-end + streak)

/// One multiple-choice question. Options render in order; `correctIndex`
/// is the right answer. Pure value — scoring never touches the store.
public struct QuizQuestion: Equatable {
  public var id: Int
  public var prompt: String
  public var options: [String]
  public var correctIndex: Int

  public init(id: Int, prompt: String, options: [String], correctIndex: Int) {
    self.id = id
    self.prompt = prompt
    self.options = options
    self.correctIndex = correctIndex
  }
}

public enum AwarenessQuiz {
  /// Shared Q1 / within-plan math: categorized + unassigned ALIVE
  /// register spend, plus the caller-supplied expunged term (retired:
  /// current stores always pass 0 — deleted spend is gone). Both
  /// `questions` (Q1) and the card's `isWithinPlan` go through here so
  /// they can never drift.
  public static func spentForPlan(
    month: BudgetMonth, transactions: [BudgetTransaction],
    expungedUnassignedCents: Int = 0
  ) -> Int {
    EnvelopeMath.totalSpentIncludingUnassigned(month, transactions: transactions)
      + expungedUnassignedCents
  }

  public static func isWithinPlan(
    month: BudgetMonth, transactions: [BudgetTransaction],
    expungedUnassignedCents: Int = 0
  ) -> Bool {
    spentForPlan(
      month: month, transactions: transactions,
      expungedUnassignedCents: expungedUnassignedCents)
      <= EnvelopeMath.totalPlanned(month)
  }

  /// Three month-aware questions built read-only from the month + register:
  /// within-plan, biggest category, ready-to-place. Option order rotates
  /// deterministically off the month key so the answer isn't always first.
  /// Falls back to envelope-literacy questions when the month has fewer
  /// than two visible expense candidates, no spend, a tie for biggest, or
  /// fewer than two distinct (normalized) candidate names.
  public static func questions(
    month: BudgetMonth, transactions: [BudgetTransaction],
    expungedUnassignedCents: Int = 0
  ) -> [QuizQuestion] {
    let planned = EnvelopeMath.totalPlanned(month)
    let spent = spentForPlan(
      month: month, transactions: transactions,
      expungedUnassignedCents: expungedUnassignedCents)
    let expenseCats = month.groups.filter { !$0.isIncomeGroup }.flatMap(\.categories)
    // Q2 candidates exclude hidden categories: a hidden row is collapsed
    // out of the default Budget list, so quizzing on it names a category
    // the user cannot see in the main flow.
    let visible = expenseCats.filter { !$0.isHidden }
    guard visible.count >= 2 else { return literacyFallback() }
    guard (visible.map(\.spent).max() ?? 0) > 0 else { return literacyFallback() }
    let sorted = visible.sorted(by: { $0.spent > $1.spent })
    // Dedup BEFORE the limit (normalized trim+casefold): walking the
    // sorted candidates and taking the first per normalized name until 3
    // options means a duplicate name can't eat a slot and shrink Q2 to
    // fewer (or duplicate-looking) options. Fall back when fewer than two
    // unique names remain or the top two distinct candidates tie on spent
    // (no single "biggest" answer).
    var seenNames = Set<String>()
    var uniqueCandidates: [BudgetCategory] = []
    for cat in sorted {
      if uniqueCandidates.count >= 3 { break }
      if seenNames.insert(Self.normalizedCategoryName(cat.name)).inserted {
        uniqueCandidates.append(cat)
      }
    }
    guard uniqueCandidates.count >= 2 else { return literacyFallback() }
    guard uniqueCandidates[0].spent != uniqueCandidates[1].spent else {
      return literacyFallback()
    }
    // EnvelopeMath.leftToAssign == plannedIncome − totalPlanned (verified
    // in Models.swift) — reuse it instead of re-deriving `left` inline.
    let left = EnvelopeMath.leftToAssign(month)
    // Stable rotation seed (FNV-1a over the month key): `String.hashValue`
    // is per-process randomized, so it would reshuffle options every launch.
    let rotation = Self.rotationSeed(monthKey: month.monthKey)

    // Q1 — within plan? (`within` via spentForPlan above — the identical
    // formula the card's isWithinPlan uses.)
    let within = spent <= planned
    let q1Options = ["Yes, within plan", "No, over plan"]
    let q1 = QuizQuestion(
      id: 0,
      prompt: "You planned \(Money.string(cents: planned)) and spent \(Money.string(cents: spent)). Are you within plan?",
      options: rotated(q1Options, by: rotation),
      correctIndex: (within ? q1Options.firstIndex(of: "Yes, within plan")! : q1Options.firstIndex(of: "No, over plan")!)
        .advancedForRotation(count: q1Options.count, by: rotation))

    // Q2 — biggest category (first sorted distinct candidate).
    let names = uniqueCandidates.map(\.name)
    let correctName = uniqueCandidates.first?.name ?? names[0]
    let q2 = QuizQuestion(
      id: 1,
      prompt: "Which category spent the most this month?",
      options: rotated(names, by: rotation &+ 1),
      correctIndex: names.firstIndex(of: correctName)!
        .advancedForRotation(count: names.count, by: rotation &+ 1))

    // Q3 — ready to place: one distractor below and one above the correct
    // amount, magnitudes seed-varied (deterministic off the rotation seed
    // so a month always shows the same options). Positive offsets keep
    // all three values distinct and ≠ left by construction. Options sort
    // numerically pre-format (formatted strings would sort
    // lexicographically: "$1,000" < "$950").
    let aboveOffset = [1_000, 2_500, 5_000][Int(rotation % 3)]
    let belowOffset = [1_000, 3_000, 5_000][Int((rotation / 3) % 3)]
    let q3Values = [left - belowOffset, left, left + aboveOffset].sorted()
    let q3Options = q3Values.map { Money.string(cents: $0) }
    let q3 = QuizQuestion(
      id: 2,
      prompt: "How much is still ready to place?",
      options: rotated(q3Options, by: rotation &+ 2),
      correctIndex: q3Options.firstIndex(of: Money.string(cents: left))!
        .advancedForRotation(count: q3Options.count, by: rotation &+ 2))
    return [q1, q2, q3]
  }

  /// Trim + casefold key for Q2 dedup (" Groceries " ≡ "groceries").
  static func normalizedCategoryName(_ name: String) -> String {
    name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  }

  /// Stable FNV-1a seed over the month key (see above: no `hashValue`).
  static func rotationSeed(monthKey: String) -> UInt {
    var h: UInt64 = 0xcbf29ce484222325
    for b in monthKey.utf8 {
      h ^= UInt64(b)
      h = h &* 0x100000001b3
    }
    return UInt(truncatingIfNeeded: h)
  }

  static func literacyFallback() -> [QuizQuestion] {
    [
      QuizQuestion(
        id: 0, prompt: "Every dollar gets…?",
        options: ["A job", "A fee", "A holiday"],
        correctIndex: 0),
      QuizQuestion(
        id: 1, prompt: "Over-budget means…?",
        options: ["Ignore it", "Cover the gap", "Delete history"],
        correctIndex: 1),
      QuizQuestion(
        id: 2, prompt: "Ready to place should reach…?",
        options: ["Zero", "Double", "Whatever"],
        correctIndex: 0),
    ]
  }

  private static func rotated(_ options: [String], by offset: UInt) -> [String] {
    guard options.count > 1 else { return options }
    let k = Int(offset % UInt(options.count))
    return Array(options[k...] + options[..<k])
  }

  /// Correct count over the answered questions (index-aligned).
  public static func score(questions: [QuizQuestion], answers: [Int?]) -> Int {
    questions.enumerated().reduce(0) { acc, pair in
      let (i, q) = pair
      guard i < answers.count, let a = answers[i] else { return acc }
      return acc + (a == q.correctIndex ? 1 : 0)
    }
  }

  // MARK: Streak (per-device, UserDefaults)

  public static func streakKey() -> String { "dd.quizStreak" }
  public static func bestKey() -> String { "dd.quizBestStreak" }
  public static func lastMonthKey() -> String { "dd.quizLastMonth" }
  public static func countedMonthsKey() -> String { "dd.quizCountedMonths" }

  /// Hard cap for a stored streak (saturating, never wraps/overflows).
  static let maxStreak = 100_000

  static func clampedStreakValue(_ value: Int) -> Int {
    min(max(value, 0), maxStreak)
  }

  /// Persisted streak snapshot: current run, best run, the last month that
  /// counted a pass, and every month that has counted (most recent 36,
  /// lexicographic YYYY-MM order — which is chronological for valid keys).
  /// Init clamps current/best to 0…100000 and normalizes backward compat:
  /// a `lastPassMonth` with no counted list is treated as counted.
  public struct StreakState: Equatable {
    public var current: Int
    public var best: Int
    public var lastPassMonth: String?
    public var countedMonths: [String]

    public init(
      current: Int, best: Int, lastPassMonth: String? = nil,
      countedMonths: [String] = []
    ) {
      self.current = AwarenessQuiz.clampedStreakValue(current)
      self.best = AwarenessQuiz.clampedStreakValue(best)
      var counted = Array(Set(countedMonths)).sorted()
      if counted.isEmpty, let lastPassMonth {
        counted = [lastPassMonth]
      }
      self.countedMonths = counted
      self.lastPassMonth = lastPassMonth ?? counted.max()
    }
  }

  /// Previous calendar month for a `YYYY-MM` key ("2027-01" → "2026-12").
  /// Pure; malformed keys (wrong shape, month outside 1…12) → nil, so a
  /// bad key simply never extends a streak and never crashes.
  public static func predecessor(monthKey: String) -> String? {
    let parts = monthKey.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 2,
      parts[0].count == 4, parts[1].count == 2,
      let year = Int(parts[0]), let month = Int(parts[1]),
      year >= 1, (1...12).contains(month)
    else { return nil }
    if month == 1 {
      return String(format: "%04d-%02d", year - 1, 12)
    }
    return String(format: "%04d-%02d", year, month - 1)
  }

  /// Alias spelling for `predecessor(monthKey:)`.
  public static func predecessor(of monthKey: String) -> String? {
    predecessor(monthKey: monthKey)
  }

  /// Displayed streak for `currentMonthKey`: the stored run only counts
  /// while it is live — its last pass must be the current month or the
  /// month immediately before it. Anything older (or no pass yet) reads 0
  /// even though `best` is retained. Pure.
  public static func effectiveCurrent(
    current: Int, lastPassMonth: String?, currentMonthKey: String
  ) -> Int {
    guard let lastPassMonth,
      lastPassMonth == currentMonthKey
        || lastPassMonth == predecessor(monthKey: currentMonthKey)
    else { return 0 }
    return clampedStreakValue(current)
  }

  /// State-taking form of `effectiveCurrent(current:lastPassMonth:…)`.
  public static func effectiveCurrent(
    state: StreakState, currentMonthKey: String
  ) -> Int {
    effectiveCurrent(
      current: state.current, lastPassMonth: state.lastPassMonth,
      currentMonthKey: currentMonthKey)
  }

  /// Pure streak step (coherent monthly rule):
  /// - Only a pass (≥2 correct) for the CURRENT month counts — a
  ///   non-current monthKey changes nothing.
  /// - A failure for the current month changes nothing: it neither resets
  ///   nor consumes the month, so an eventual same-month pass extends via
  ///   the predecessor rule below.
  /// - An eligible uncounted pass extends by 1 (saturating at 100000) when
  ///   the last counted pass was the immediately preceding month, else it
  ///   starts a new run at 1. `best` tracks the max. The month is marked
  ///   counted (stored list capped to the most recent 36).
  /// - An already-counted month never moves the streak again, whatever
  ///   the score or order (replay/revisit-proof).
  /// `currentMonthKey` is threaded in so the step stays pure/testable;
  /// `recordCompletion` supplies the device-clock default.
  public static func nextStreak(
    current: Int, best: Int, lastPassMonth: String?, countedMonths: [String],
    monthKey: String, correct: Int, currentMonthKey: String
  ) -> (streak: Int, best: Int, lastPassMonth: String?, countedMonths: [String]) {
    let state = StreakState(
      current: current, best: best, lastPassMonth: lastPassMonth,
      countedMonths: countedMonths)
    let unchanged = (state.current, state.best, state.lastPassMonth, state.countedMonths)
    guard monthKey == currentMonthKey, correct >= 2,
      !state.countedMonths.contains(monthKey)
    else { return unchanged }
    let extends = state.lastPassMonth != nil
      && state.lastPassMonth == predecessor(monthKey: monthKey)
    let newCurrent = extends ? min(state.current + 1, maxStreak) : 1
    let newBest = max(state.best, newCurrent)
    var newCounted = Array(Set(state.countedMonths + [monthKey])).sorted()
    if newCounted.count > 36 {
      newCounted = Array(newCounted.suffix(36))
    }
    return (newCurrent, newBest, newCounted.max(), newCounted)
  }

  /// State-taking form of the pure step (same rule, `StreakState` in/out).
  public static func nextStreak(
    state: StreakState, monthKey: String, correct: Int, currentMonthKey: String
  ) -> StreakState {
    let next = nextStreak(
      current: state.current, best: state.best,
      lastPassMonth: state.lastPassMonth, countedMonths: state.countedMonths,
      monthKey: monthKey, correct: correct, currentMonthKey: currentMonthKey)
    return StreakState(
      current: next.streak, best: next.best, lastPassMonth: next.lastPassMonth,
      countedMonths: next.countedMonths)
  }

  public static func loadStreakState(
    defaults: UserDefaults = .standard
  ) -> StreakState {
    let current = clampedStreakValue(defaults.integer(forKey: streakKey()))
    let best = clampedStreakValue(defaults.integer(forKey: bestKey()))
    let last = defaults.string(forKey: lastMonthKey())
    if let counted = defaults.stringArray(forKey: countedMonthsKey()) {
      // Key present (possibly empty): it is authoritative. StreakState
      // still treats a lone lastMonth as counted for legacy rows that
      // were somehow written with an empty counted list.
      return StreakState(
        current: current, best: best, lastPassMonth: last ?? counted.max(),
        countedMonths: counted)
    }
    // Backward compat: pre-countedMonths installs only have lastMonth —
    // treat that month as the one counted pass.
    return StreakState(
      current: current, best: best, lastPassMonth: last,
      countedMonths: last.map { [$0] } ?? [])
  }

  public static func loadStreak(
    defaults: UserDefaults = .standard
  ) -> (streak: Int, best: Int, lastMonth: String?, countedMonths: [String]) {
    let state = loadStreakState(defaults: defaults)
    return (state.current, state.best, state.lastPassMonth, state.countedMonths)
  }

  /// Device-clock current month (view-side default for `recordCompletion`;
  /// kept in this scope so the parameter name can shadow the global).
  private static func liveCurrentMonthKey() -> String {
    currentMonthKey()
  }

  /// Record a completion; returns the resulting streak state. Persists
  /// ONLY when an eligible pass actually counts (current month, ≥2
  /// correct, not already counted) — failures, non-current months, and
  /// replays leave UserDefaults untouched. `currentMonthKey` may be
  /// threaded explicitly (tests); nil uses the device clock.
  @discardableResult
  public static func recordCompletion(
    monthKey: String, correct: Int, currentMonthKey: String? = nil,
    defaults: UserDefaults = .standard
  ) -> (streak: Int, best: Int, lastPassMonth: String?, countedMonths: [String]) {
    let resolvedCurrent = currentMonthKey ?? liveCurrentMonthKey()
    let loaded = loadStreakState(defaults: defaults)
    let next = nextStreak(
      current: loaded.current, best: loaded.best,
      lastPassMonth: loaded.lastPassMonth, countedMonths: loaded.countedMonths,
      monthKey: monthKey, correct: correct, currentMonthKey: resolvedCurrent)
    let nextState = StreakState(
      current: next.streak, best: next.best, lastPassMonth: next.lastPassMonth,
      countedMonths: next.countedMonths)
    guard nextState != loaded else {
      return (loaded.current, loaded.best, loaded.lastPassMonth, loaded.countedMonths)
    }
    defaults.set(nextState.current, forKey: streakKey())
    defaults.set(nextState.best, forKey: bestKey())
    if let lastPass = nextState.lastPassMonth {
      defaults.set(lastPass, forKey: lastMonthKey())
    }
    defaults.set(nextState.countedMonths, forKey: countedMonthsKey())
    return (nextState.current, nextState.best, nextState.lastPassMonth, nextState.countedMonths)
  }
}

private extension Int {
  /// Map an index in the unrotated option list to the rotated list's index.
  /// (`offset` is a magnitude — never negative, never `Int.min`.)
  func advancedForRotation(count: Int, by offset: UInt) -> Int {
    guard count > 1 else { return self }
    let k = Int(offset % UInt(count))
    return (self - k + count) % count
  }
}

// MARK: - Cards (additive Insights sections; zero store-math changes)

// MARK: Work-hours card

/// Renderer-safe switch (plan 11 precedent: `LensToggle` is a custom Button
/// row, not a `Picker`, so it renders identically on-device and in the CPU
/// screenshot renderer — AppKit-backed `Toggle`/`TextField` rasterize as
/// placeholders under macOS `ImageRenderer`). Button + capsule + knob with
/// explicit On/Off value for VoiceOver.
public struct DelightSwitch: View {
  @Binding public var isOn: Bool
  public var label: String

  public init(isOn: Binding<Bool>, label: String) {
    self._isOn = isOn
    self.label = label
  }

  public var body: some View {
    Button {
      isOn.toggle()
    } label: {
      Capsule()
        .fill(isOn ? Color.green : Color.secondary.opacity(0.3))
        .frame(width: 48, height: 28)
        .overlay(
          Circle()
            .fill(Color.white)
            .shadow(radius: 1)
            .frame(width: 24, height: 24)
            .offset(x: isOn ? 10 : -10)
        )
      // Visual stays 48×28; the hit area meets the 44pt sibling standard.
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(.isButton)
    .accessibilityLabel(label)
    .accessibilityValue(isOn ? "On" : "Off")
    .accessibilityHint(
      isOn
        ? "Double tap to hide hours of work" : "Double tap to show amounts as hours of work")
  }
}

/// Work-hours toggle (plan 03 §10.5): a per-device hourly wage plus a
/// toggle that reframes totals as "X.Xh of work". Persisted per device
/// (wage + toggle), never synced. Wage entry is preset chips (renderer-safe,
/// no keyboard) — six common rates plus Clear.
public struct WorkHoursCard: View {
  public var spent: Int
  public var planned: Int

  // Per-device memory via `WorkHours` (same precedent as `LensMemory`):
  // loaded once, saved on every change — never synced, never cached.
  // (The screenshot harness seeds these UserDefaults keys directly, so no
  // preview override init is needed.)
  @State private var enabled = WorkHours.loadEnabled()
  @State private var wageCents = WorkHours.loadWageCents() ?? 0

  public init(spent: Int, planned: Int) {
    self.spent = spent
    self.planned = planned
  }

  private var wage: Int? {
    wageCents > 0 ? wageCents : nil
  }

  /// Common US hourly rates for the preset chips (cents/hour).
  public static let wagePresets = [15_00, 20_00, 25_00, 30_00, 40_00, 50_00]

  /// Selected-chip fill: a darker green so white bold text passes contrast
  /// in both color schemes (system `.green` + white is ≈2:1). ≈6:1 here.
  private static let selectedWageFill = Color(red: 0.05, green: 0.38, blue: 0.16)

  public var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("Work-hours view")
          .font(.headline)
          .accessibilityAddTraits(.isHeader)
        Spacer()
        DelightSwitch(
          isOn: Binding(
            get: { enabled },
            set: { newValue in
              enabled = newValue
              WorkHours.saveEnabled(newValue)
            }),
          label: "Show amounts as hours of work")
      }
      if enabled {
        if let wage {
          if spent == 0 && planned == 0 {
            // Fresh/thin household (paceCard's empty-state precedent): no
            // plan and no spend yet, so there is nothing to reframe —
            // skip the meaningless "0.0h of work" lines.
            Text("Add a plan and spending to see them as hours of work.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          } else {
            if let spentLine = WorkHours.costLine(label: "Spent", cents: spent, hourlyWageCents: wage) {
              Text(spentLine)
                .font(.subheadline)
                .monospacedDigit()
                .accessibilityLabel(spentLine)
            }
            if let plannedLine = WorkHours.costLine(label: "Planned", cents: planned, hourlyWageCents: wage) {
              Text(plannedLine)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .accessibilityLabel(plannedLine)
            }
          }
        } else {
          Text("Pick your hourly wage to see costs as hours of work.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        // Adaptive columns (AX5): chips grow/wrap instead of truncating in
        // a fixed 3-column grid. Grouped + labelled like LensToggle.
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 110))], spacing: 8) {
          ForEach(Self.wagePresets, id: \.self) { preset in
            Button {
              wageCents = preset
              WorkHours.saveWageCents(preset)
            } label: {
              HStack(spacing: 4) {
                // Non-color selected cue; reserved width so chips don't jump.
                Image(systemName: "checkmark")
                  .font(.subheadline.bold())
                  .opacity(wage == preset ? 1 : 0)
                  .accessibilityHidden(true)
                Text(Money.string(cents: preset) + "/h")
                  .font(.subheadline.bold())
                  .monospacedDigit()
              }
              .frame(maxWidth: .infinity)
              .frame(minHeight: 44)
              .padding(.vertical, 8)
              .background(
                RoundedRectangle(cornerRadius: 8)
                  .fill(wage == preset ? Self.selectedWageFill : Color.denCardSubtle)
              )
              .foregroundStyle(wage == preset ? .white : .primary)
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(wage == preset ? .isSelected : [])
            .accessibilityLabel("Set hourly wage to \(Money.string(cents: preset)) per hour")
          }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Hourly wage")
        .accessibilityHint("Closest preset to your wage — hours are approximate")
        Text("Presets are approximate — pick the closest to your wage.")
          .font(.footnote)
          .foregroundStyle(.secondary)
        if wage != nil {
          Button {
            wageCents = 0
            WorkHours.saveWageCents(nil)
          } label: {
            Text("Clear wage")
              .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
              .contentShape(Rectangle())
          }
          .font(.footnote)
          .buttonStyle(.plain)
          .foregroundStyle(.secondary)
          .accessibilityLabel("Clear hourly wage")
        }
      } else {
        Text("Flip the switch to see this card's spent and planned totals as hours of work — “this = 2.4h”.")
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
}

// MARK: Heatmap card

/// GitHub-style month heatmap over the read-only `paceCurve` daily spend.
/// Sighted users get the grid + summary/busiest lines + legend; the per-day
/// rows are VoiceOver-only via `accessibilityRepresentation` on the grid
/// (the canonical accessible-chart pattern — rows never render visually).
/// Card fill is the house `denCard` token in both schemes (no true-black
/// special case: on a pure-black grouped base a black card vanishes).
public struct SpendHeatmapCard: View {
  public var monthKey: String
  public var points: [PacePoint]

  @Environment(\.colorScheme) private var colorScheme

  public init(monthKey: String, points: [PacePoint]) {
    self.monthKey = monthKey
    self.points = points
  }

  private var days: [HeatDay] { SpendHeatmap.levels(curve: points) }

  private static let cellSize: CGFloat = 18
  private static let cellSpacing: CGFloat = 4

  /// Live month ⇒ only elapsed days count (summary reads "through today");
  /// closed months show the full month. Mirrors paceCard's today pinning.
  private var isLiveMonth: Bool { monthKey == currentMonthKey() }

  private var todayDay: Int {
    isLiveMonth ? Calendar.current.component(.day, from: Date()) : .max
  }

  private var elapsedDays: [HeatDay] { days.filter { $0.day <= todayDay } }

  /// Elapsed curve points, day-ascending (defensive sort, as levels()).
  private var elapsedPoints: [PacePoint] {
    points.filter { $0.day <= todayDay }.sorted(by: { $0.day < $1.day })
  }

  /// Net spend through the last elapsed day: the final cumulative value,
  /// NOT the sum of refund-clamped daily spends (which overstates on
  /// refund days and wouldn't reconcile with paceCard's total).
  private var netTotalCents: Int { elapsedPoints.last?.spentCumulative ?? 0 }

  /// Busiest elapsed day (earliest wins ties), nil when nothing was spent.
  private var busiestDay: HeatDay? {
    guard let top = elapsedDays.max(by: { $0.spend < $1.spend }), top.spend > 0 else { return nil }
    return top
  }

  /// Any elapsed day whose cumulative curve went backwards (a refund).
  private var hasRefundDay: Bool {
    let cumulative = elapsedPoints.map(\.spentCumulative)
    return zip(cumulative, cumulative.dropFirst()).contains { $1 < $0 }
  }

  private var isAllZero: Bool { elapsedDays.allSatisfy { $0.spend == 0 } }

  private func dateFor(day: Int, calendar: Calendar = .current) -> Date? {
    let parts = monthKey.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 2 else { return nil }
    return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: day))
  }

  /// "Saturday, December 12" — the weekday is what the visual grid encodes
  /// by column position, so VoiceOver rows spell it out.
  private func weekdayDateLabel(day: Int) -> String? {
    guard let date = dateFor(day: day) else { return nil }
    let weekday = date.formatted(.dateTime.weekday(.wide))
    let monthDay = date.formatted(.dateTime.month(.wide).day())
    return "\(weekday), \(monthDay)"
  }

  private func voiceOverDayLabel(_ day: HeatDay) -> String {
    let spent = Money.string(cents: day.spend)
    guard let when = weekdayDateLabel(day: day.day) else { return "Day \(day.day), spent \(spent)" }
    return "\(when), spent \(spent)"
  }

  /// `veryShortWeekdaySymbols` rotated to start at the locale's first weekday.
  private var weekdayHeaderSymbols: [String] {
    let all = Calendar.current.veryShortWeekdaySymbols
    let first = Calendar.current.firstWeekday
    guard all.count == 7, (1...7).contains(first) else { return all }
    return Array(all.dropFirst(first - 1) + all.prefix(first - 1))
  }

  /// Weekday offset of the 1st (0 = first weekday column) + 7-row columns.
  private var columns: [[HeatDay?]] {
    guard !points.isEmpty else { return [] }
    let offset = leadingBlanks(monthKey: monthKey)
    var cells: [HeatDay?] = Array(repeating: nil, count: offset)
    cells += days
    while cells.count % 7 != 0 { cells.append(nil) }
    return stride(from: 0, to: cells.count, by: 7).map { Array(cells[$0 ..< min($0 + 7, cells.count)]) }
  }

  static func leadingBlanks(monthKey: String, calendar: Calendar = .current) -> Int {
    let parts = monthKey.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 2,
      let first = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: 1))
    else { return 0 }
    let weekday = calendar.component(.weekday, from: first)  // 1 = Sunday
    let firstWeekday = calendar.firstWeekday  // 1 = Sunday (locale-aware)
    return (weekday - firstWeekday + 7) % 7
  }

  private func leadingBlanks(monthKey: String) -> Int {
    Self.leadingBlanks(monthKey: monthKey)
  }

  public var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Daily rhythm")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      if isAllZero {
        // Thin/fresh month (paceCard's empty-state precedent): guidance
        // instead of an all-pale grid plus a column of $0.00 rows.
        Text(
          points.isEmpty
            ? "No days yet — the grid fills in as the month loads."
            : "No spending yet — squares fill in on days you spend.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      } else {
        Text(heatmapSummary)
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .monospacedDigit()
          .accessibilityLabel(heatmapAccessibilitySummary)
        if let busiestDay {
          Text(busiestLine(busiestDay))
            .font(.footnote)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .accessibilityLabel(busiestLine(busiestDay))
        }
        gridWithVoiceOverRows
        heatmapLegend
        if hasRefundDay {
          Text("Daily squares ignore refunds; the total is net.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
    }
    // Full-width like every sibling (the stack centres its children, and
    // the fixed-size grid otherwise shrinks this card to a narrow island).
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.denCard)
    )
  }

  /// Visual grid (+ weekday header). VoiceOver rows ride along as the
  /// grid's `accessibilityRepresentation` — navigable per-day stops for
  /// assistive tech, zero visual footprint for sighted users, and the
  /// future days of a live month are excluded from the rows entirely.
  private var gridWithVoiceOverRows: some View {
    HStack(alignment: .top, spacing: 6) {
      // Weekday labels run down the left (GitHub-style): grid columns are
      // weeks, rows are weekdays starting at the locale's first weekday.
      VStack(spacing: Self.cellSpacing) {
        ForEach(weekdayHeaderSymbols.indices, id: \.self) { index in
          Text(weekdayHeaderSymbols[index])
            .font(.caption2)
            .foregroundStyle(.secondary)
            .frame(width: 14, height: Self.cellSize)
        }
      }
      HStack(alignment: .top, spacing: Self.cellSpacing) {
        ForEach(columns.indices, id: \.self) { week in
          VStack(spacing: Self.cellSpacing) {
            ForEach(0 ..< 7, id: \.self) { weekday in
              if weekday < columns[week].count, let day = columns[week][weekday] {
                RoundedRectangle(cornerRadius: 4)
                  .fill(cellColor(level: day.level, isUpcoming: isUpcoming(day.day)))
                  .frame(width: Self.cellSize, height: Self.cellSize)
                  .shadow(
                    color: glowColor(level: day.level, isUpcoming: isUpcoming(day.day)),
                    radius: glowRadius(level: day.level, isUpcoming: isUpcoming(day.day)))
              } else {
                RoundedRectangle(cornerRadius: 4)
                  .fill(Color.clear)
                  .frame(width: Self.cellSize, height: Self.cellSize)
              }
            }
          }
        }
      }
    }
    .accessibilityRepresentation {
      VStack(alignment: .leading, spacing: 2) {
        ForEach(elapsedDays, id: \.day) { day in
          Text(voiceOverDayLabel(day))
            .accessibilityLabel(voiceOverDayLabel(day))
        }
      }
    }
  }

  /// Less→More scale with the busiest-day amount (levels are relative to
  /// the month's biggest day, so the scale must say what "darkest" means).
  /// Hidden from VoiceOver — the busiest line above carries the same facts.
  private var heatmapLegend: some View {
    HStack(spacing: 4) {
      Text("Less")
        .font(.caption2)
        .foregroundStyle(.secondary)
      ForEach(0 ... 4, id: \.self) { level in
        RoundedRectangle(cornerRadius: 2)
          .fill(cellColor(level: level, isUpcoming: false))
          .frame(width: 11, height: 11)
      }
      Text("More")
        .font(.caption2)
        .foregroundStyle(.secondary)
      if let busiestDay {
        Text("· darkest = \(Money.string(cents: busiestDay.spend))")
          .font(.caption2)
          .foregroundStyle(.secondary)
          .monospacedDigit()
      }
    }
    .accessibilityHidden(true)
  }

  /// Visible summary line. Signature unchanged; the math behind it is the
  /// net cumulative total (see `netTotalCents`), elapsed days only when live.
  private var heatmapSummary: String {
    let active = elapsedDays.filter { $0.spend > 0 }.count
    let span = isLiveMonth ? "through today in \(monthTitle(monthKey))" : "in \(monthTitle(monthKey))"
    return "\(Money.string(cents: netTotalCents)) \(span) · \(active) active day\(active == 1 ? "" : "s")"
  }

  /// VoiceOver summary: the visible line plus busiest day and refund note,
  /// so the headline insight lands before the per-day rows.
  private var heatmapAccessibilitySummary: String {
    var parts = [heatmapSummary + "."]
    if let busiestDay {
      parts.append("Busiest day: \(voiceOverDayLabel(busiestDay)).")
    }
    if hasRefundDay {
      parts.append("Daily squares ignore refunds; the total is net.")
    }
    parts.append("\(elapsedDays.count) days of daily spending follow.")
    return parts.joined(separator: " ")
  }

  private func busiestLine(_ day: HeatDay) -> String {
    let amount = Money.string(cents: day.spend)
    guard let when = weekdayDateLabel(day: day.day) else { return "Busiest: Day \(day.day) · \(amount)" }
    return "Busiest: \(when) · \(amount)"
  }

  private func isUpcoming(_ day: Int) -> Bool { isLiveMonth && day > todayDay }

  private func cellColor(level: Int, isUpcoming: Bool) -> Color {
    // Level 0 is the semantic groove token in both schemes — visible on
    // denCard, Increase-Contrast aware, and distinct from the clear
    // padding blanks around the month. Upcoming days read as not-yet.
    if isUpcoming || level == 0 { return Color.denCardSubtle }
    if colorScheme == .dark {
      switch level {
      case 1: return Color.green.opacity(0.35)
      case 2: return Color.green.opacity(0.55)
      case 3: return Color.green.opacity(0.8)
      default: return Color.green
      }
    } else {
      switch level {
      case 1: return Color.green.opacity(0.35)
      case 2: return Color.green.opacity(0.55)
      case 3: return Color.green.opacity(0.75)
      default: return Color.green.opacity(0.95)
      }
    }
  }

  private func glowColor(level: Int, isUpcoming: Bool) -> Color {
    guard colorScheme == .dark, !isUpcoming, level >= 3 else { return Color.clear }
    return Color.green.opacity(level >= 4 ? 0.6 : 0.35)
  }

  /// Glow radius kept below the 4pt cell gap so hot cells emphasize
  /// without bleeding into their neighbours (was 6pt over a 3pt gap).
  private func glowRadius(level: Int, isUpcoming: Bool) -> CGFloat {
    guard colorScheme == .dark, !isUpcoming else { return 0 }
    switch level {
    case 4: return 2
    case 3: return 1
    default: return 0
    }
  }
}

// MARK: Quiz card + confetti

/// Month-end Finance Awareness Quiz: 3 questions, a score, and a
/// Duolingo-style streak (UserDefaults, per device). A perfect score
/// celebrates with a Reduce-Motion-gated confetti burst (static 🎉 when
/// Reduce Motion is on) + a success haptic (haptics are not motion, so
/// the haptic fires regardless of the Reduce Motion setting).
public struct AwarenessQuizCard: View {
  public var monthKey: String
  public var month: BudgetMonth
  public var transactions: [BudgetTransaction]
  /// Screenshot-harness override (same precedent as InsightsView's
  /// `preloadedTrend`): when non-nil the card renders the result state
  /// with this score instead of the interactive flow.
  public var previewScore: Int?
  /// Expunged unassigned spend (dollars whose rows were expunged). Feeds
  /// Q1 via the shared `AwarenessQuiz.spentForPlan` formula. Default 0 so
  /// harness/preview call sites that predate it keep compiling untouched.
  public var expungedUnassignedCents: Int

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorScheme) private var colorScheme
  @State private var started = false
  @State private var answers: [Int?] = [nil, nil, nil]
  @State private var done = false
  @State private var streak = 0
  @State private var best = 0
  @State private var lastPassMonth: String?
  /// Questions frozen at Start: while started/done the card renders and
  /// scores this snapshot, so a mid-quiz sync/month-data change can't
  /// swap questions out from under the answers. Empty until Start (and
  /// cleared on month change), which is also what lets the previewScore
  /// path fall back to live questions.
  @State private var frozenQuestions: [QuizQuestion] = []

  // NOTE(focus): `@AccessibilityFocusState`/`accessibilityFocused` was
  // tried here first, but in the CPU ImageRenderer the focused element
  // (and, on a container, its whole subtree) renders blank — verified
  // with the screenshot harness. Announcements (house pattern,
  // DeviceEnrollmentView.announceToVoiceOver) orient VO users at the
  // swap without touching rendering; traversal order puts Q1/result
  // right where the activated button was.

  public init(
    monthKey: String, month: BudgetMonth, transactions: [BudgetTransaction],
    previewScore: Int? = nil, expungedUnassignedCents: Int = 0
  ) {
    self.monthKey = monthKey
    self.month = month
    self.transactions = transactions
    self.previewScore = previewScore
    self.expungedUnassignedCents = expungedUnassignedCents
  }

  private var liveQuestions: [QuizQuestion] {
    AwarenessQuiz.questions(
      month: month, transactions: transactions,
      expungedUnassignedCents: expungedUnassignedCents)
  }

  /// Frozen snapshot once started; live derivation before Start (and for
  /// the previewScore result path, which never starts).
  private var questions: [QuizQuestion] {
    frozenQuestions.isEmpty ? liveQuestions : frozenQuestions
  }

  private var correct: Int { AwarenessQuiz.score(questions: questions, answers: answers) }
  private var answered: Int { answers.compactMap { $0 }.count }

  /// Viewed month is the current month ⇒ runs are labelled "so far".
  private var isLiveMonth: Bool { monthKey == currentMonthKey() }

  /// Same inputs as Q1: the perfect-score "under budget" line may only
  /// claim that when the month actually is within plan. Shared helper —
  /// identical formula (incl. expunged) to Q1's, by construction.
  private var isWithinPlan: Bool {
    AwarenessQuiz.isWithinPlan(
      month: month, transactions: transactions,
      expungedUnassignedCents: expungedUnassignedCents)
  }

  /// Header streak: stored run only while live (last pass is the current
  /// month or its predecessor); older runs read 0 and the header falls
  /// back to best-only copy.
  private var effectiveStreak: Int {
    AwarenessQuiz.effectiveCurrent(
      current: streak, lastPassMonth: lastPassMonth,
      currentMonthKey: currentMonthKey())
  }

  // Small-text accent colors: system green/orange/blue on the card are
  // ≈2–3.4:1 in light mode (donut-amber precedent, InsightsView). Darker
  // light-mode variants pass ≥4.5:1; dark mode keeps the system colors.
  private var quizGreen: Color {
    colorScheme == .dark ? .green : Color(red: 0.02, green: 0.42, blue: 0.16)
  }

  private var quizOrange: Color {
    colorScheme == .dark ? .orange : Color(red: 0.72, green: 0.33, blue: 0.0)
  }

  private var quizBlue: Color {
    colorScheme == .dark ? .blue : Color(red: 0.0, green: 0.32, blue: 0.75)
  }

  public var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("Finance Awareness Quiz")
          .font(.headline)
          .accessibilityAddTraits(.isHeader)
        Spacer()
        if best > 0 {
          if effectiveStreak > 0 {
            Text("🔥 \(effectiveStreak)-month streak")
              .font(.caption.bold())
              .foregroundStyle(quizOrange)
              .accessibilityLabel("Streak, \(effectiveStreak) months. Best \(best).")
          } else {
            // Reset streak: show the best-ever without a "0-month streak".
            Text("Best streak: \(best) months")
              .font(.caption.bold())
              .foregroundStyle(quizOrange)
              .accessibilityLabel("Best streak, \(best) months.")
          }
        }
      }
      if let preview = previewScore {
        quizResult(score: preview, streak: 3)
      } else if !started {
        Text(
          isLiveMonth
            ? "Three quick questions about your month so far — build the streak, Duolingo-style."
            : "Three quick questions about your month — build the streak, Duolingo-style.")
          .font(.footnote)
          .foregroundStyle(.secondary)
        Button {
          // Freeze this run's questions: later register/month changes
          // must not re-derive questions under the user's answers.
          frozenQuestions = liveQuestions
          answers = [nil, nil, nil]
          started = true
          if let first = frozenQuestions.first {
            announceToVoiceOver("Quiz started. Question 1: \(first.prompt)")
          }
        } label: {
          Text("Start month-end quiz")
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .font(.footnote.bold())
        .buttonStyle(.plain)
        .foregroundStyle(quizGreen)
        .accessibilityHint("Starts the three-question quiz")
      } else if !done {
        ForEach(questions, id: \.id) { question in
          quizQuestion(question)
          if question.id != questions.last?.id { Divider() }
        }
        Button {
          done = true
          let result = AwarenessQuiz.recordCompletion(
            monthKey: monthKey, correct: correct,
            currentMonthKey: currentMonthKey())
          streak = result.streak
          best = result.best
          lastPassMonth = result.lastPassMonth
          // Haptic is not motion: fires on a perfect score even with
          // Reduce Motion on (only the confetti burst is gated on it).
          if correct == questions.count {
            BudgetHaptics.success()
          }
          announceToVoiceOver(resultAccessibilityLabel(score: correct, streak: result.streak))
        } label: {
          Text("Check score")
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .font(.footnote.bold())
        .buttonStyle(.plain)
        .foregroundStyle(answered == questions.count ? quizGreen : .secondary)
        .disabled(answered < questions.count)
        .accessibilityLabel("Check score, \(answered) of \(questions.count) answered")
      } else {
        quizResult(score: correct, streak: streak)
      }
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.denCard)
    )
    .onAppear {
      let loaded = AwarenessQuiz.loadStreak()
      streak = loaded.streak
      best = loaded.best
      lastPassMonth = loaded.lastMonth
    }
    .onChange(of: monthKey) { _, _ in
      // A different month invalidates any in-flight run: drop the frozen
      // snapshot with the answers so the new month starts clean.
      started = false
      done = false
      answers = [nil, nil, nil]
      frozenQuestions = []
    }
  }

  /// One-shot VoiceOver announcement for the start/finish swaps (house
  /// pattern, DeviceEnrollmentView). No-op off iOS / in the renderer.
  private func announceToVoiceOver(_ message: String) {
    #if canImport(UIKit)
      UIAccessibility.post(notification: .announcement, argument: message)
    #endif
  }

  private func quizQuestion(_ question: QuizQuestion) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(question.prompt)
        .font(.subheadline.bold())
        .accessibilityAddTraits(.isHeader)
        .accessibilityLabel("Question \(question.id + 1): \(question.prompt)")
      ForEach(question.options.indices, id: \.self) { index in
        Button {
          answers[question.id] = index
        } label: {
          HStack {
            Image(
              systemName: answers[question.id] == index
                ? "largecircle.fill.circle" : "circle")
              .foregroundStyle(answers[question.id] == index ? quizGreen : .secondary)
              .accessibilityHidden(true)
            Text(question.options[index])
              .font(.subheadline)
              .foregroundStyle(.primary)
              .monospacedDigit()
            Spacer()
          }
          .frame(minHeight: 44)
          .padding(.vertical, 4)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(answers[question.id] == index ? .isSelected : [])
        .accessibilityLabel("\(question.options[index])")
      }
    }
    .accessibilityElement(children: .contain)
  }

  @ViewBuilder
  private func quizResult(score: Int, streak: Int) -> some View {
    let perfect = score == questions.count
    VStack(alignment: .leading, spacing: 6) {
      if perfect, !reduceMotion {
        ConfettiBurst()
          .frame(height: 64)
          .clipped()
          .accessibilityHidden(true)
      } else if perfect {
        Text("🎉")
          .font(.largeTitle)
          .accessibilityLabel("Celebration")
      }
      // Text sub-stack combines into one announcement; Retake stays a
      // separate element below so VoiceOver can activate it (combining
      // the whole stack would swallow the button — BudgetComponents
      // hero precedent).
      VStack(alignment: .leading, spacing: 6) {
        Text("Score: \(score) of \(questions.count)")
          .font(.headline)
          .foregroundStyle(perfect ? quizGreen : .primary)
        Text(resultCopy(score: score))
          .font(.footnote)
          .foregroundStyle(.secondary)
        if perfect {
          Text(perfectLine(streak: streak))
            .font(.footnote)
            .foregroundStyle(quizGreen)
        }
      }
      .accessibilityElement(children: .combine)
      .accessibilityLabel(resultAccessibilityLabel(score: score, streak: streak))
      Button {
        answers = [nil, nil, nil]
        done = false
      } label: {
        Text("Retake")
          .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
          .contentShape(Rectangle())
      }
      .font(.footnote.bold())
      .buttonStyle(.plain)
      .foregroundStyle(quizBlue)
    }
  }

  /// "Under budget" is only claimed when the month actually is within
  /// plan (a perfect score can be earned while over plan — Q1's correct
  /// answer is then "No, over plan").
  private func perfectLine(streak: Int) -> String {
    let streakText = "Streak: \(streak) month\(streak == 1 ? "" : "s")."
    return isWithinPlan
      ? "Perfect — and under budget, confetti earned. \(streakText)"
      : "Perfect score — confetti earned. \(streakText)"
  }

  private func resultAccessibilityLabel(score: Int, streak: Int) -> String {
    var label = "Quiz score, \(score) out of \(questions.count). \(resultCopy(score: score))"
    if score == questions.count {
      label += " Perfect score. \(perfectLine(streak: streak))"
    }
    return label
  }

  private func resultCopy(score: Int) -> String {
    switch score {
    case 3: return "Perfect — you clearly kept an eye on this month."
    case 2: return "Solid — one more glance at the breakdown seals it."
    default: return "Worth a peek at Spend pace and Where it went, then retry."
    }
  }
}

/// Lightweight confetti burst (no third-party dependency): deterministic
/// pieces from the seed, static shapes so the CPU screenshot renderer sees
/// the same frame. Animated only when the caller allows (the quiz gates on
/// Reduce Motion before mounting this at all).
public struct ConfettiBurst: View {
  public var seed: Int

  // Belt-and-braces alongside the caller's gate: never animate (or scatter)
  // when Reduce Motion is on — the burst stays a static cluster.
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorScheme) private var colorScheme
  @State private var scattered = false

  public init(seed: Int = 42) {
    self.seed = seed
  }

  public var body: some View {
    GeometryReader { proxy in
      let pieces = ConfettiBurst.pieces(seed: seed, count: 24, palette: palette)
      ZStack {
        ForEach(pieces.indices, id: \.self) { index in
          let piece = pieces[index]
          RoundedRectangle(cornerRadius: 1.5)
            .fill(piece.color)
            .frame(width: 7, height: 10)
            .rotationEffect(.degrees(piece.rotation + (scattered ? 180 : 0)))
            // Scatter stays inside the burst frame (was ±0.45w/±0.9h from
            // centre, spilling over the card header and score text).
            .offset(
              x: scattered ? piece.dx * proxy.size.width * 0.38 : 0,
              y: scattered ? piece.dy * proxy.size.height * 0.38 : 0)
            .opacity(scattered ? 0.9 : 1)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .clipped()
      .onAppear {
        guard !reduceMotion else { return }
        withAnimation(.easeOut(duration: 0.9)) { scattered = true }
      }
    }
    .clipped()
  }

  /// Light mode drops the near-invisible-on-white yellows/pastels for
  /// saturated equivalents; dark mode keeps the bright palette.
  private var palette: [Color] {
    if colorScheme == .dark {
      return [.green, .blue, .orange, .pink, .purple, .yellow]
    }
    return [
      Color(red: 0.05, green: 0.45, blue: 0.18),
      Color(red: 0.0, green: 0.35, blue: 0.85),
      Color(red: 0.85, green: 0.4, blue: 0.0),
      Color(red: 0.8, green: 0.1, blue: 0.45),
      Color(red: 0.45, green: 0.2, blue: 0.85),
      Color(red: 0.72, green: 0.45, blue: 0.0),
    ]
  }

  struct Piece {
    var dx: Double
    var dy: Double
    var rotation: Double
    var color: Color
  }

  /// Deterministic pseudo-random pieces (LCG off the seed) — tests pin the
  /// count + bounds, screenshots get a stable frame.
  static func pieces(
    seed: Int, count: Int,
    palette: [Color] = [.green, .blue, .orange, .pink, .purple, .yellow]
  ) -> [Piece] {
    var state = UInt64(bitPattern: Int64(seed &* 0x9E3779B1 &+ 0x85EBCA6B))
    func next() -> Double {
      state = state &* 6364136223846793005 &+ 1442695040888963407
      return Double((state >> 33) & 0xFFFF) / Double(0xFFFF)
    }
    let palette = palette.isEmpty ? [Color.green] : palette
    return (0 ..< count).map { i in
      Piece(
        dx: next() * 2 - 1, dy: next() * 2 - 1,
        rotation: next() * 360,
        color: palette[i % palette.count])
    }
  }
}

/// `monthTitle` / `dollarsText` live in MonthlyPlanView.swift (shared
/// file-scope helpers) and are reused here — not redeclared, so this lane
/// adds no duplicate symbols.
