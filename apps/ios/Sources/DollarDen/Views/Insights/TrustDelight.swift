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
  /// wage is missing or non-positive (never divide by zero).
  public static func hours(cents: Int, hourlyWageCents: Int?) -> Double? {
    guard let wage = hourlyWageCents, wage > 0 else { return nil }
    return Double(cents) / Double(wage)
  }

  /// "2.4h" (one decimal, locale-independent); "—" when there is no usable wage.
  public static func formatted(cents: Int, hourlyWageCents: Int?) -> String {
    guard let h = hours(cents: cents, hourlyWageCents: hourlyWageCents) else { return "—" }
    return String(format: "%.1fh", locale: Locale(identifier: "en_US_POSIX"), h)
  }

  /// "Spent $48.00 = 2.4h of work" or `nil` when no wage is set.
  public static func costLine(label: String, cents: Int, hourlyWageCents: Int?) -> String? {
    guard hours(cents: cents, hourlyWageCents: hourlyWageCents) != nil else { return nil }
    return "\(label) \(Money.string(cents: cents)) = \(formatted(cents: cents, hourlyWageCents: hourlyWageCents)) of work"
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
  /// max day (1: ≤25%, 2: ≤50%, 3: ≤75%, 4: above). Deterministic; pinned
  /// by `TrustDelightTests`.
  public static func levels(curve: [PacePoint]) -> [HeatDay] {
    let sorted = curve.sorted(by: { $0.day < $1.day })
    let daily = daySpend(curve: sorted)
    let maxDay = daily.max() ?? 0
    return zip(sorted, daily).map { point, spend in
      HeatDay(day: point.day, spend: spend, level: level(spend: spend, maxDay: maxDay))
    }
  }

  public static func level(spend: Int, maxDay: Int) -> Int {
    guard spend > 0, maxDay > 0 else { return 0 }
    let frac = Double(spend) / Double(maxDay)
    if frac <= 0.25 { return 1 }
    if frac <= 0.50 { return 2 }
    if frac <= 0.75 { return 3 }
    return 4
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
  /// Three month-aware questions built read-only from the month + register:
  /// within-plan, biggest category, ready-to-place. Option order rotates
  /// deterministically off the month key so the answer isn't always first.
  /// Falls back to envelope-literacy questions when the month has fewer
  /// than two expense categories.
  public static func questions(
    month: BudgetMonth, transactions: [BudgetTransaction]
  ) -> [QuizQuestion] {
    let planned = EnvelopeMath.totalPlanned(month)
    let spent = EnvelopeMath.totalSpentIncludingUnassigned(
      month, transactions: transactions)
    let expenseCats = month.groups.filter { !$0.isIncomeGroup }.flatMap(\.categories)
    guard expenseCats.count >= 2 else { return literacyFallback() }
    let tops = expenseCats.sorted(by: { $0.spent > $1.spent }).prefix(3).map { $0 }
    // Distinct names only: duplicate category names would render identical
    // options (one tap right, its twin wrong). Fall back when fewer than
    // two unique names remain.
    var seenNames = Set<String>()
    let uniqueTops = tops.filter { seenNames.insert($0.name).inserted }
    guard uniqueTops.count >= 2 else { return literacyFallback() }
    let left = month.plannedIncome - planned
    // Stable rotation seed (FNV-1a over the month key): `String.hashValue`
    // is per-process randomized, so it would reshuffle options every launch.
    let rotation = Self.rotationSeed(monthKey: month.monthKey)

    // Q1 — within plan?
    let within = spent <= planned
    let q1Options = ["Yes, within plan", "No, over plan"]
    let q1 = QuizQuestion(
      id: 0,
      prompt: "You planned \(Money.string(cents: planned)) and spent \(Money.string(cents: spent)). Are you within plan?",
      options: rotated(q1Options, by: rotation),
      correctIndex: (within ? q1Options.firstIndex(of: "Yes, within plan")! : q1Options.firstIndex(of: "No, over plan")!)
        .advancedForRotation(count: q1Options.count, by: rotation))

    // Q2 — biggest category.
    let names = uniqueTops.map(\.name)
    let correctName = uniqueTops.first?.name ?? names[0]
    let q2 = QuizQuestion(
      id: 1,
      prompt: "Which category spent the most this month?",
      options: rotated(names, by: rotation &+ 1),
      correctIndex: names.firstIndex(of: correctName)!
        .advancedForRotation(count: names.count, by: rotation &+ 1))

    // Q3 — ready to place. Distractors are sorted (a Set's order is
    // nondeterministic) and options sort numerically pre-format (formatted
    // strings would sort lexicographically: "$1,000" < "$950").
    let distractors = Array(
      Set([
        left + 5_000, left - 3_000, left + 10_000, left - 1_000, left + 1_000,
      ]).subtracting([left]).sorted().prefix(2))
    // Defensive: tiny months can collapse distractors — top up so there
    // are always 3 distinct values.
    var q3Values = Array(Set([left] + distractors))
    var pad = 2_000
    while q3Values.count < 3 {
      let candidate = left + pad
      if !q3Values.contains(candidate) { q3Values.append(candidate) }
      pad += 1_000
    }
    let q3Options = Array(q3Values.sorted().prefix(3)).map { Money.string(cents: $0) }
    let q3 = QuizQuestion(
      id: 2,
      prompt: "How much is still ready to place?",
      options: rotated(q3Options, by: rotation &+ 2),
      correctIndex: q3Options.firstIndex(of: Money.string(cents: left))!
        .advancedForRotation(count: q3Options.count, by: rotation &+ 2))
    return [q1, q2, q3]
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

  /// Pure streak step (Duolingo-style): only a month's first PASSING
  /// completion extends the streak — a failing attempt never consumes the
  /// month, and replays (pass or fail) never move it, so a bad retry can't
  /// wipe progress. A first completion with 2+ correct extends; below 2
  /// resets to zero. Returns `(streak, best)`.
  public static func nextStreak(
    current: Int, best: Int, lastMonth: String?, monthKey: String, correct: Int
  ) -> (streak: Int, best: Int) {
    if lastMonth == monthKey { return (current, max(best, current)) }
    guard correct >= 2 else { return (0, best) }
    let streak = current + 1
    return (streak, max(best, streak))
  }

  public static func loadStreak(defaults: UserDefaults = .standard) -> (streak: Int, best: Int, lastMonth: String?) {
    (
      defaults.integer(forKey: streakKey()),
      defaults.integer(forKey: bestKey()),
      defaults.string(forKey: lastMonthKey()))
  }

  /// Record a completion; returns the new `(streak, best)`.
  @discardableResult
  public static func recordCompletion(
    monthKey: String, correct: Int, defaults: UserDefaults = .standard
  ) -> (streak: Int, best: Int) {
    let (current, best, last) = loadStreak(defaults: defaults)
    let next = nextStreak(
      current: current, best: best, lastMonth: last, monthKey: monthKey,
      correct: correct)
    defaults.set(next.streak, forKey: streakKey())
    defaults.set(next.best, forKey: bestKey())
    if correct >= 2 { defaults.set(monthKey, forKey: lastMonthKey()) }
    return next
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
    }
    .buttonStyle(.plain)
    .accessibilityLabel(label)
    .accessibilityValue(isOn ? "On" : "Off")
    .accessibilityHint("Shows amounts as hours of work at your hourly wage")
  }
}

/// Work-hours toggle (plan 03 §10.5): a per-device hourly wage plus a
/// toggle that reframes totals as "X.Xh of work". Persisted per device
/// (wage + toggle), never synced. Wage entry is preset chips (renderer-safe,
/// no keyboard) — six common rates plus Clear.
public struct WorkHoursCard: View {
  public var spent: Int
  public var planned: Int

  /// Screenshot-harness overrides (same precedent as `previewScore`):
  /// render as if the toggle/wage were set without touching defaults.
  public var previewEnabled: Bool? = nil
  public var previewWageCents: Int? = nil

  // Per-device memory via `WorkHours` (same precedent as `LensMemory`):
  // loaded once, saved on every change — never synced, never cached.
  @State private var enabled = WorkHours.loadEnabled()
  @State private var wageCents = WorkHours.loadWageCents() ?? 0

  public init(spent: Int, planned: Int) {
    self.spent = spent
    self.planned = planned
  }

  /// Harness/preview init: render as if the toggle/wage were set without
  /// touching defaults (taps become no-ops).
  public init(spent: Int, planned: Int, previewEnabled: Bool, previewWageCents: Int?) {
    self.spent = spent
    self.planned = planned
    self.previewEnabled = previewEnabled
    self.previewWageCents = previewWageCents
  }

  private var effectiveEnabled: Bool { previewEnabled ?? enabled }
  private var wage: Int? {
    let raw = previewWageCents ?? wageCents
    return raw > 0 ? raw : nil
  }

  /// Common US hourly rates for the preset chips (cents/hour).
  public static let wagePresets = [15_00, 20_00, 25_00, 30_00, 40_00, 50_00]

  public var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("Work-hours view")
          .font(.headline)
          .accessibilityAddTraits(.isHeader)
        Spacer()
        DelightSwitch(
          isOn: Binding(
            get: { effectiveEnabled },
            set: { newValue in
              guard previewEnabled == nil else { return }
              enabled = newValue
              WorkHours.saveEnabled(newValue)
            }),
          label: "Show amounts as hours of work")
      }
      if effectiveEnabled {
        if let wage {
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
        } else {
          Text("Pick your hourly wage to see costs as hours of work.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
          ForEach(Self.wagePresets, id: \.self) { preset in
            Button {
              guard previewWageCents == nil else { return }
              wageCents = preset
              WorkHours.saveWageCents(preset)
            } label: {
              Text(Money.string(cents: preset) + "/h")
                .font(.subheadline.bold())
                .monospacedDigit()
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(
                  RoundedRectangle(cornerRadius: 8)
                    .fill(wage == preset ? Color.green : Color.secondary.opacity(0.15))
                )
                .foregroundStyle(wage == preset ? .white : .primary)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(wage == preset ? .isSelected : [])
            .accessibilityLabel("Set hourly wage to \(Money.string(cents: preset)) per hour")
          }
        }
        if wage != nil {
          Button("Clear wage") {
            guard previewWageCents == nil else { return }
            wageCents = 0
            WorkHours.saveWageCents(nil)
          }
          .font(.footnote)
          .buttonStyle(.plain)
          .foregroundStyle(.secondary)
          .accessibilityLabel("Clear hourly wage")
        }
      } else {
        Text("Flip the switch to read every total as hours of work — “this = 2.4h”.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.secondary.opacity(0.12))
    )
  }
}

// MARK: Heatmap card

/// GitHub-style month heatmap over the read-only `paceCurve` daily spend.
/// Visual grid is VoiceOver-hidden; the same data renders as an accessible
/// daily table below it. Dark mode uses a true-black card with glowing
/// greens; light mode stays calm white/green.
public struct SpendHeatmapCard: View {
  public var monthKey: String
  public var points: [PacePoint]

  @Environment(\.colorScheme) private var colorScheme

  public init(monthKey: String, points: [PacePoint]) {
    self.monthKey = monthKey
    self.points = points
  }

  private var days: [HeatDay] { SpendHeatmap.levels(curve: points) }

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
      Text(heatmapSummary)
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .accessibilityLabel(heatmapSummary)
      if columns.isEmpty {
        Text("No days yet — the grid fills in as the month loads.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      } else {
        HStack(alignment: .top, spacing: 3) {
          ForEach(columns.indices, id: \.self) { week in
            VStack(spacing: 3) {
              ForEach(0 ..< 7, id: \.self) { weekday in
                if weekday < columns[week].count, let day = columns[week][weekday] {
                  RoundedRectangle(cornerRadius: 3)
                    .fill(cellColor(level: day.level))
                    .frame(width: 16, height: 16)
                    .shadow(
                      color: glowColor(level: day.level), radius: glowRadius(level: day.level))
                } else {
                  RoundedRectangle(cornerRadius: 3)
                    .fill(Color.clear)
                    .frame(width: 16, height: 16)
                }
              }
            }
          }
        }
        .accessibilityHidden(true)
        // VoiceOver table: the same days as real rows.
        VStack(alignment: .leading, spacing: 2) {
          ForEach(days, id: \.day) { day in
            Text("Day \(day.day): \(Money.string(cents: day.spend))")
              .font(.caption)
              .foregroundStyle(.secondary)
              .monospacedDigit()
              .accessibilityLabel("Day \(day.day), spent \(Money.string(cents: day.spend))")
          }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Daily spending table, \(monthTitle(monthKey)). \(days.count) days.")
      }
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(colorScheme == .dark ? Color.black : Color.secondary.opacity(0.12))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 12)
        .stroke(
          colorScheme == .dark ? Color.green.opacity(0.25) : Color.clear, lineWidth: 1)
    )
  }

  private var heatmapSummary: String {
    let total = days.reduce(0) { $0 + $1.spend }
    let active = days.filter { $0.spend > 0 }.count
    return "\(Money.string(cents: total)) across \(active) active day\(active == 1 ? "" : "s")"
  }

  private func cellColor(level: Int) -> Color {
    if colorScheme == .dark {
      switch level {
      case 0: return Color.white.opacity(0.08)
      case 1: return Color.green.opacity(0.35)
      case 2: return Color.green.opacity(0.55)
      case 3: return Color.green.opacity(0.8)
      default: return Color.green
      }
    } else {
      switch level {
      case 0: return Color.secondary.opacity(0.15)
      case 1: return Color.green.opacity(0.3)
      case 2: return Color.green.opacity(0.5)
      case 3: return Color.green.opacity(0.7)
      default: return Color.green.opacity(0.9)
      }
    }
  }

  private func glowColor(level: Int) -> Color {
    guard colorScheme == .dark, level >= 3 else { return Color.clear }
    return Color.green.opacity(level >= 4 ? 0.8 : 0.45)
  }

  private func glowRadius(level: Int) -> CGFloat {
    guard colorScheme == .dark else { return 0 }
    switch level {
    case 4: return 6
    case 3: return 3
    default: return 0
    }
  }
}

// MARK: Quiz card + confetti

/// Month-end Finance Awareness Quiz: 3 questions, a score, and a
/// Duolingo-style streak (UserDefaults, per device). A perfect score
/// celebrates with a Reduce-Motion-gated confetti burst + success haptic;
/// with Reduce Motion on the win path renders a static 🎉 and skips the
/// haptic.
public struct AwarenessQuizCard: View {
  public var monthKey: String
  public var month: BudgetMonth
  public var transactions: [BudgetTransaction]
  /// Screenshot-harness override (same precedent as InsightsView's
  /// `preloadedTrend`): when non-nil the card renders the result state
  /// with this score instead of the interactive flow.
  public var previewScore: Int?

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var started = false
  @State private var answers: [Int?] = [nil, nil, nil]
  @State private var done = false
  @State private var streak = 0
  @State private var best = 0

  public init(
    monthKey: String, month: BudgetMonth, transactions: [BudgetTransaction],
    previewScore: Int? = nil
  ) {
    self.monthKey = monthKey
    self.month = month
    self.transactions = transactions
    self.previewScore = previewScore
  }

  private var questions: [QuizQuestion] {
    AwarenessQuiz.questions(month: month, transactions: transactions)
  }

  private var correct: Int { AwarenessQuiz.score(questions: questions, answers: answers) }
  private var answered: Int { answers.compactMap { $0 }.count }

  public var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("Finance Awareness Quiz")
          .font(.headline)
          .accessibilityAddTraits(.isHeader)
        Spacer()
        if best > 0 {
          Text("🔥 \(streak)-month streak")
            .font(.caption.bold())
            .foregroundStyle(.orange)
            .accessibilityLabel("Streak, \(streak) months. Best \(best).")
        }
      }
      if let preview = previewScore {
        quizResult(score: preview, streak: 3)
      } else if !started {
        Text("Three quick questions about your month — build the streak, Duolingo-style.")
          .font(.footnote)
          .foregroundStyle(.secondary)
        Button("Start month-end quiz") { started = true }
          .font(.footnote.bold())
          .buttonStyle(.plain)
          .foregroundStyle(.green)
          .accessibilityHint("Starts the three-question quiz")
      } else if !done {
        ForEach(questions, id: \.id) { question in
          quizQuestion(question)
          if question.id != questions.last?.id { Divider() }
        }
        Button("Check score") {
          done = true
          let result = AwarenessQuiz.recordCompletion(monthKey: monthKey, correct: correct)
          streak = result.streak
          best = result.best
          if correct == questions.count, !reduceMotion {
            BudgetHaptics.success()
          }
        }
        .font(.footnote.bold())
        .buttonStyle(.plain)
        .foregroundStyle(answered == questions.count ? .green : .secondary)
        .disabled(answered < questions.count)
        .accessibilityLabel("Check score, \(answered) of \(questions.count) answered")
      } else {
        quizResult(score: correct, streak: streak)
      }
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.secondary.opacity(0.12))
    )
    .onAppear {
      let loaded = AwarenessQuiz.loadStreak()
      streak = loaded.streak
      best = loaded.best
    }
  }

  private func quizQuestion(_ question: QuizQuestion) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(question.prompt)
        .font(.subheadline.bold())
        .accessibilityLabel("Question \(question.id + 1): \(question.prompt)")
      ForEach(question.options.indices, id: \.self) { index in
        Button {
          answers[question.id] = index
        } label: {
          HStack {
            Image(
              systemName: answers[question.id] == index
                ? "largecircle.fill.circle" : "circle")
              .foregroundStyle(answers[question.id] == index ? .green : .secondary)
              .accessibilityHidden(true)
            Text(question.options[index])
              .font(.subheadline)
              .foregroundStyle(.primary)
              .monospacedDigit()
            Spacer()
          }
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
          .accessibilityHidden(true)
      } else if perfect {
        Text("🎉")
          .font(.largeTitle)
          .accessibilityLabel("Celebration")
      }
      Text("Score: \(score) of \(questions.count)")
        .font(.headline)
        .foregroundStyle(perfect ? .green : .primary)
        .accessibilityLabel("Quiz score, \(score) out of \(questions.count)")
      Text(resultCopy(score: score))
        .font(.footnote)
        .foregroundStyle(.secondary)
      if perfect {
        Text("Under budget and aware — confetti earned. Streak: \(streak) month\(streak == 1 ? "" : "s").")
          .font(.footnote)
          .foregroundStyle(.green)
          .accessibilityLabel("Perfect score. Streak \(streak) months.")
      }
      Button("Retake") {
        answers = [nil, nil, nil]
        done = false
      }
      .font(.footnote.bold())
      .buttonStyle(.plain)
      .foregroundStyle(.blue)
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel("Quiz score, \(score) out of \(questions.count). \(resultCopy(score: score))")
  }

  private func resultCopy(score: Int) -> String {
    switch score {
    case 3: return "Perfect — you know exactly where the money went."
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
  @State private var scattered = false

  public init(seed: Int = 42) {
    self.seed = seed
  }

  public var body: some View {
    GeometryReader { proxy in
      let pieces = ConfettiBurst.pieces(seed: seed, count: 24)
      ZStack {
        ForEach(pieces.indices, id: \.self) { index in
          let piece = pieces[index]
          RoundedRectangle(cornerRadius: 1.5)
            .fill(piece.color)
            .frame(width: 7, height: 10)
            .rotationEffect(.degrees(piece.rotation + (scattered ? 180 : 0)))
            .offset(
              x: scattered ? piece.dx * proxy.size.width * 0.45 : 0,
              y: scattered ? piece.dy * proxy.size.height * 0.9 + 12 : 0)
            .opacity(scattered ? 0.9 : 1)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .onAppear {
        guard !reduceMotion else { return }
        withAnimation(.easeOut(duration: 0.9)) { scattered = true }
      }
    }
  }

  struct Piece {
    var dx: Double
    var dy: Double
    var rotation: Double
    var color: Color
  }

  /// Deterministic pseudo-random pieces (LCG off the seed) — tests pin the
  /// count + bounds, screenshots get a stable frame.
  static func pieces(seed: Int, count: Int) -> [Piece] {
    var state = UInt64(bitPattern: Int64(seed &* 0x9E3779B1 &+ 0x85EBCA6B))
    func next() -> Double {
      state = state &* 6364136223846793005 &+ 1442695040888963407
      return Double((state >> 33) & 0xFFFF) / Double(0xFFFF)
    }
    let palette: [Color] = [.green, .blue, .orange, .pink, .purple, .yellow]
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
