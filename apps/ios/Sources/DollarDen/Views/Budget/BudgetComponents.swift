import Foundation
import SwiftUI

// MARK: - Budget tab shared components (plan 11)
//
// Small, reusable pieces for the monthly planning surface: hero, lens,
// progress, and the locale-aware money field. All amounts derive from
// stores — views never cache money state.

// MARK: Lens memory (per-device)

/// Per-device lens memory (plan 11 §6): the lens defaults to Planned
/// globally; after the first switch it sticks per month on this device.
/// UserDefaults only — never synced, never leaves the device.
public enum LensMemory {
  private static func key(for monthKey: String) -> String {
    "dd.budgetLens.\(monthKey)"
  }

  public static func load(monthKey: String) -> BudgetLens {
    let raw = UserDefaults.standard.string(forKey: key(for: monthKey)) ?? ""
    return BudgetLens(rawValue: raw) ?? .planned
  }

  public static func save(_ lens: BudgetLens, monthKey: String) {
    UserDefaults.standard.set(lens.rawValue, forKey: key(for: monthKey))
  }
}

// MARK: Left-to-assign hero

/// Persistent hero (plan 11 §2): always visible, three states — empty
/// (nothing planned yet), fully placed (celebrate), and over budget
/// (warn + guide). One-tap guidance: empty jumps to add-income, over jumps
/// to the overspent card via the cover action.
public struct LeftToAssignHero: View {
  public var left: Int
  public var hasPlan: Bool
  /// Visual-only masking (salvaged from #10): the eye toggle hides the
  /// hero amount on screen; VoiceOver always hears real amounts.
  public var discreet: Bool
  public var onAddIncome: () -> Void
  public var onFixOverspend: () -> Void

  public init(
    left: Int, hasPlan: Bool, discreet: Bool = false,
    onAddIncome: @escaping () -> Void = {},
    onFixOverspend: @escaping () -> Void = {}
  ) {
    self.left = left
    self.hasPlan = hasPlan
    self.discreet = discreet
    self.onAddIncome = onAddIncome
    self.onFixOverspend = onFixOverspend
  }

  public enum HeroState: Equatable {
    case empty
    case assigned
    case unassigned
    case over
  }

  public var state: HeroState {
    if !hasPlan { return .empty }
    if left == 0 { return .assigned }
    if left > 0 { return .unassigned }
    return .over
  }

  public var body: some View {
    VStack(spacing: 4) {
      // The text stack combines into one announcement; the CTA button
      // below stays a separate element so VoiceOver can activate it
      // (a container-level `.combine` would swallow it).
      VStack(spacing: 4) {
        Text("Ready to place")
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .accessibilityAddTraits(.isHeader)
        Text(discreetAmount(Money.string(cents: left), redacted: discreet))
          .font(.largeTitle.bold())
          .monospacedDigit()
          .foregroundStyle(heroColor)
          .accessibilityLabel("Ready to place, \(Money.string(cents: left))")
        Text(message(discreet: discreet))
          .font(.footnote)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
      }
      .accessibilityElement(children: .combine)
      .accessibilityLabel(
        "Ready to place, \(Money.string(cents: left)). \(message(discreet: false))")
      if state == .empty || state == .over {
        Button(state == .empty ? "Add income" : "Fix overspending") {
          if state == .empty { onAddIncome() } else { onFixOverspend() }
        }
        .font(.footnote.bold())
        .buttonStyle(.plain)
        .foregroundStyle(state == .empty ? .green : .red)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .padding(.top, 2)
        .accessibilityHint(
          state == .empty
            ? "Add your first expected paycheck"
            : "Jump to the overspent list")
      }
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 20)
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.secondary.opacity(0.12))
    )
  }

  private var heroColor: Color {
    switch state {
    case .empty: return .secondary
    case .assigned: return .green
    case .unassigned: return .orange
    case .over: return .red
    }
  }

  private var heroMessage: String { message(discreet: discreet) }

  /// VoiceOver always hears real amounts (masking is visual only); the
  /// visible string masks when discreet is on.
  private func message(discreet: Bool) -> String {
    switch state {
    case .empty:
      return "Set your planned income, then put every dollar somewhere."
    case .assigned:
      return "Every dollar's spoken for 🎉"
    case .unassigned:
      return "\(discreetAmount(Money.string(cents: left), redacted: discreet)) still looking for a home"
    case .over:
      return "Over by \(discreetAmount(Money.string(cents: -left), redacted: discreet)) — trim a plan or cover the gap"
    }
  }
}

// MARK: Lens toggle

/// Budgeted / Spent / On hand segmented control (plan 11 §2). View-local
/// selection; the caller persists via `LensMemory`.
public struct LensToggle: View {
  @Binding public var lens: BudgetLens

  public init(lens: Binding<BudgetLens>) {
    self._lens = lens
  }

  public var body: some View {
    HStack(spacing: 0) {
      ForEach(BudgetLens.allCases, id: \.self) { option in
        Button {
          lens = option
        } label: {
          Text(lensTitle(option))
            .font(.subheadline.bold())
            .foregroundStyle(lens == option ? .white : .primary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(
              RoundedRectangle(cornerRadius: 8)
                .fill(lens == option ? Color.accentColor : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(lens == option ? .isSelected : [])
        .accessibilityLabel("Budget lens, \(lensTitle(option))")
      }
    }
    .padding(2)
    .background(
      RoundedRectangle(cornerRadius: 10)
        .fill(Color.secondary.opacity(0.15))
    )
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Budget lens")
    .accessibilityHint(
      "Budgeted edits your goals, Spent shows actuals, On hand shows what is left"
    )
  }

  private func lensTitle(_ lens: BudgetLens) -> String {
    switch lens {
    case .planned: return "Budgeted"
    case .spent: return "Spent"
    case .remaining: return "On hand"
    }
  }
}

// MARK: Progress bar

/// Thin rounded progress bar with semantic tint. Custom shapes (not
/// `ProgressView`) so completed/remaining render identically on-device and
/// in the CPU screenshot renderer, with no animation to gate for Reduce
/// Motion (the value just renders).
///
/// Plan 01+03: pass `pace` (0...1 fraction of the month elapsed) to draw
/// the triangular "optimal pace" marker — where spending *should* be if it
/// ran evenly. Amber at 85%+ (nudge before breach), red when over.
public struct BudgetProgressBar: View {
  public var progress: Double
  public var tint: Color
  public var pace: Double?

  public init(progress: Double, tint: Color = .green, pace: Double? = nil) {
    self.progress = progress
    self.tint = tint
    self.pace = pace
  }

  public var body: some View {
    GeometryReader { proxy in
      let clamped = min(max(progress, 0), 1)
      ZStack(alignment: .leading) {
        RoundedRectangle(cornerRadius: 3)
          .fill(Color.secondary.opacity(0.2))
          .frame(height: 6)
        RoundedRectangle(cornerRadius: 3)
          .fill(tint)
          .frame(width: proxy.size.width * clamped, height: 6)
        if let pace {
          let x = proxy.size.width * min(max(pace, 0), 1)
          PaceTriangle()
            .fill(Color.primary.opacity(0.75))
            .frame(width: 9, height: 7)
            .offset(x: x - 4.5, y: -9)
            .accessibilityHidden(true)
        }
      }
      .frame(height: 6)
    }
    .frame(height: 6)
    .padding(.top, pace == nil ? 0 : 9)
    .accessibilityHidden(true)
  }
}

/// Downward triangle marking optimal pace on a progress bar (Dime-style).
/// Renderer-safe: plain `Shape`, no animation, no blur.
public struct PaceTriangle: Shape {
  public init() {}

  public func path(in rect: CGRect) -> Path {
    var p = Path()
    p.move(to: CGPoint(x: rect.midX, y: rect.maxY))
    p.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
    p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
    p.closeSubpath()
    return p
  }
}

// MARK: Plan 01+03 — envelope pace math (pure, testable)
//
// All money math stays in integer cents; fractions are only for drawing.
// Views never cache these — they derive per render from the store.

/// Pure pace reading for one envelope row: actual burn vs the even-pace
/// line for today. `progress` may exceed 1 (overspent); `pace` is the
/// fraction of the month elapsed, 0...1.
public struct EnvelopePace: Equatable {
  public var progress: Double
  public var pace: Double

  public init(spent: Int, planned: Int, pace: Double) {
    self.progress = planned > 0 ? Double(spent) / Double(planned) : (spent > 0 ? 1 : 0)
    self.pace = min(max(pace, 0), 1)
  }

  /// Over plan — red fill + gentle (never scolding) copy.
  public var isOver: Bool { progress > 1 }
  /// At 85%+ of plan while the month isn't — amber nudge before breach.
  public var isNearing: Bool { !isOver && progress >= 0.85 }

  public var tint: Color {
    if isOver { return .red }
    if isNearing { return .orange }
    return .green
  }

  /// "$24 over — adjust or roll over?" — warm, actionable, never scolding.
  public static func gentleOverCopy(overCents: Int) -> String {
    "\(Money.string(cents: overCents)) over — adjust or roll over?"
  }

  /// "85% of $300 — almost there" nudge line.
  public static func nudgeCopy(spent: Int, planned: Int) -> String {
    let pct = planned > 0 ? Int((Double(spent) / Double(planned) * 100).rounded()) : 0
    return "\(pct)% of \(Money.string(cents: planned)) — almost there, easy does it"
  }
}

/// Fraction of the month elapsed, 0...1 (pure). Other months pin: past
/// months read 1, future months read 0. The pace card reads "today" only
/// for the live month.
public func monthElapsedFraction(monthKey: String, now: Date = Date(), calendar: Calendar = .current) -> Double {
  let parts = monthKey.split(separator: "-").compactMap { Int($0) }
  guard parts.count == 2,
    let start = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: 1)),
    let range = calendar.range(of: .day, in: .month, for: start)
  else { return 0 }
  let days = range.count
  let comps = calendar.dateComponents([.year, .month, .day], from: now)
  guard comps.year == parts[0], comps.month == parts[1], let day = comps.day else {
    // Pin: past months fully elapsed, future months not started.
    if now < start { return 0 }
    return 1
  }
  return Double(min(max(day, 1), days)) / Double(days)
}

/// Sum still needed across overspent expense envelopes (pure): the
/// "Underfunded $X" header number. Income groups never count (over-receiving
/// is good news, not a gap).
public func underfundedTotal(month: BudgetMonth) -> Int {
  month.groups.filter { !$0.isIncomeGroup }.flatMap(\.categories)
    .reduce(0) { $0 + max(0, $1.spent - $1.planned) }
}

/// Due countdown label (pure): "today", "tomorrow", "in 9d", "due Fri 12",
/// or "overdue 3d". Past-due always reads overdue (never "due"). Far-out
/// dates keep the exact day ("due Fri 12") so the chip never hides when a
/// bill actually lands.
public func dueLabel(due: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
  let startOfToday = calendar.startOfDay(for: now)
  let startOfDue = calendar.startOfDay(for: due)
  let days = calendar.dateComponents([.day], from: startOfToday, to: startOfDue).day ?? 0
  if days < 0 {
    let n = -days
    return n == 1 ? "overdue 1d" : "overdue \(n)d"
  }
  if days == 0 { return "due today" }
  if days == 1 { return "due tomorrow" }
  if days <= 9 { return "in \(days)d" }
  let fmt = DateFormatter()
  fmt.locale = Locale.current
  fmt.dateFormat = "EEE d"
  return "due \(fmt.string(from: due))"
}

/// Spoken form of `dueLabel`: the on-screen chip stays terse ("in 9d"),
/// VoiceOver reads the long form ("due in 9 days").
public func dueAccessibilityLabel(due: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
  let short = dueLabel(due: due, now: now, calendar: calendar)
  if short.hasPrefix("in "), short.hasSuffix("d") {
    let n = short.dropFirst(3).dropLast()
    return "due in \(n) days"
  }
  if short.hasPrefix("due ") { return short }
  if short.hasPrefix("overdue ") {
    let rest = short.dropFirst("overdue ".count)
    if rest.hasSuffix("d") { return "overdue by \(rest.dropLast()) days" }
  }
  return short
}

// MARK: Due chip + target donut + SafeSpend badge

/// Quiet countdown chip next to the envelope name (plan 11 §2 upgraded):
/// "in 9d", "due Fri", "due today", "overdue 3d". Overdue reads red,
/// this-week reads amber, later reads blue.
public struct DueChip: View {
  public var dueDate: Date
  public var now: Date

  public init(dueDate: Date, now: Date = Date()) {
    self.dueDate = dueDate
    self.now = now
  }

  public var body: some View {
    Text(dueLabel(due: dueDate, now: now))
      .font(.caption2.bold())
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(
        RoundedRectangle(cornerRadius: 6)
          .fill(chipColor.opacity(0.15))
      )
      .foregroundStyle(chipColor)
      .accessibilityLabel(dueAccessibilityLabel(due: dueDate, now: now))
  }

  private var chipColor: Color {
    let days = Calendar.current.dateComponents(
      [.day],
      from: Calendar.current.startOfDay(for: now),
      to: Calendar.current.startOfDay(for: dueDate)
    ).day ?? 0
    if days < 0 { return .red }
    if days <= 1 { return .red }
    if days <= 7 { return .orange }
    return .blue
  }
}

/// Small progress ring for targeted envelopes: funded-vs-target (on-hand
/// `remaining` over the fund goal) — not leftover-vs-plan. Renderer-safe:
/// plain `Circle` trims, no animation.
public struct TargetDonut: View {
  public var progress: Double
  public var tint: Color

  public init(progress: Double, tint: Color = .green) {
    self.progress = progress
    self.tint = tint
  }

  public var body: some View {
    ZStack {
      Circle()
        .stroke(Color.secondary.opacity(0.25), lineWidth: 3)
      Circle()
        .trim(from: 0, to: min(max(progress, 0), 1))
        .stroke(tint, style: StrokeStyle(lineWidth: 3, lineCap: .round))
        .rotationEffect(.degrees(-90))
    }
    .frame(width: 22, height: 22)
    .accessibilityHidden(true)
  }
}

/// "Safe to spend $X" pill for a paycheck (EveryDollar killer framing).
public struct SafeSpendBadge: View {
  public var cents: Int

  public init(cents: Int) {
    self.cents = cents
  }

  public var body: some View {
    Text("Safe to spend \(discreetAmount(Money.string(cents: cents)))")
      .font(.caption.bold())
      .monospacedDigit()
      .padding(.horizontal, 8)
      .padding(.vertical, 4)
      .background(
        RoundedRectangle(cornerRadius: 8)
          .fill((cents < 0 ? Color.red : Color.green).opacity(0.15))
      )
      .foregroundStyle(cents < 0 ? .red : .green)
      .accessibilityLabel(safeSpendLabel)
  }

  private var safeSpendLabel: String {
    if cents < 0 {
      "Safe to spend, over by \(Money.string(cents: -cents))"
    } else {
      "Safe to spend, \(Money.string(cents: cents))"
    }
  }
}

// MARK: Envelopes / Paychecks segment (renderer-safe)
//
// A custom two-button segment (not `Picker(.segmented)`): `NSSegmentedControl`
// neither renders in the CPU screenshot harness nor respects XXXL Dynamic
// Type without clipping — plain buttons do both, on-device and in shots.

/// Envelopes-vs-paychecks section switch. View-local selection.
public struct PlanSectionSegment: View {
  @Binding public var selection: Int

  public init(selection: Binding<Int>) {
    self._selection = selection
  }

  public var body: some View {
    HStack(spacing: 0) {
      ForEach([0, 1], id: \.self) { option in
        Button {
          selection = option
        } label: {
          Text(option == 0 ? "Envelopes" : "Paychecks")
            .font(.subheadline.bold())
            .foregroundStyle(selection == option ? .white : .primary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(
              RoundedRectangle(cornerRadius: 8)
                .fill(selection == option ? Color.accentColor : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selection == option ? .isSelected : [])
        .accessibilityLabel(option == 0 ? "Envelopes section" : "Paychecks section")
      }
    }
    .padding(2)
    .background(
      RoundedRectangle(cornerRadius: 10)
        .fill(Color.secondary.opacity(0.15))
    )
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Budget section")
    .accessibilityHint("Switch between envelopes and the paycheck timeline")
  }
}

// MARK: Discreet mode (eye toggle)

///
/// Amounts render as "•••" while redacted (visual masking only).
/// VoiceOver always announces the real amounts (audio is private) — call
/// sites must NOT branch labels on `redacted`; pass through `Money.string`
/// for `.accessibilityLabel`s.
public func discreetAmount(_ text: String, redacted: Bool = DiscreetMode.isOn) -> String {
  redacted ? "•••" : text
}

/// Per-device discreet flag (plan 03): eye toggle, UserDefaults only —
/// never synced, never leaves the device.
public enum DiscreetMode {
  private static let key = "dd.discreetAmounts"

  public static var isOn: Bool {
    get { UserDefaults.standard.bool(forKey: key) }
    set { UserDefaults.standard.set(newValue, forKey: key) }
  }
}

// MARK: Plan header — Left to Assign + Underfunded + Auto-Assign

/// Budget header card (plan 01 §UI + plan 03 shell): the `LeftToAssignHero`
/// plus an `Underfunded $X` line and a one-tap `Auto-Assign` button that
/// opens the balancer preview. The hero stays pinned across all three lens
/// readings.
public struct PlanHeaderCard: View {
  public var left: Int
  public var hasPlan: Bool
  public var underfunded: Int
  public var discreet: Bool
  public var onAddIncome: () -> Void
  public var onFixOverspend: () -> Void
  public var onAutoAssign: () -> Void

  public init(
    left: Int, hasPlan: Bool, underfunded: Int, discreet: Bool = false,
    onAddIncome: @escaping () -> Void = {},
    onFixOverspend: @escaping () -> Void = {},
    onAutoAssign: @escaping () -> Void = {}
  ) {
    self.left = left
    self.hasPlan = hasPlan
    self.underfunded = underfunded
    self.discreet = discreet
    self.onAddIncome = onAddIncome
    self.onFixOverspend = onFixOverspend
    self.onAutoAssign = onAutoAssign
  }

  public var body: some View {
    VStack(spacing: 10) {
      LeftToAssignHero(
        left: left, hasPlan: hasPlan, discreet: discreet,
        onAddIncome: onAddIncome, onFixOverspend: onFixOverspend
      )
      if hasPlan {
        Divider()
        HStack {
          if underfunded > 0 {
            Label(
              "Underfunded \(discreetAmount(Money.string(cents: underfunded)))",
              systemImage: "exclamationmark.circle"
            )
            .font(.footnote.bold())
            .monospacedDigit()
            .foregroundStyle(.orange)
            .accessibilityLabel(
              "Underfunded, \(Money.string(cents: underfunded))")
          } else {
            Label("Fully funded", systemImage: "checkmark.circle")
              .font(.footnote.bold())
              .foregroundStyle(.green)
          }
          Spacer()
          Button {
            onAutoAssign()
          } label: {
            Label("Auto-Assign", systemImage: "wand.and.stars")
              .font(.footnote.bold())
          }
          .buttonStyle(.plain)
          .foregroundStyle(.green)
          .disabled(left <= 0)
          .accessibilityLabel("Auto-assign, preview before applying")
          .accessibilityHint("Preview the waterfall funding plan before applying")
        }
      }
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.secondary.opacity(0.12))
    )
  }
}

// MARK: Waterfall auto-assign preview (pure, view-local)
//
// Order: overspent cash → due-this-week targets → scheduled bills →
// remaining targets. Never overdraws To Assign: suggestions stop when the
// running budget hits zero. Pure so the preview list and the apply step
// share one computation with no I/O.

/// One auto-assign suggestion: fund `categoryID` with `cents`.
public struct WaterfallSuggestion: Identifiable, Equatable {
  public var id: UUID { categoryID }
  public var categoryID: UUID
  public var name: String
  public var cents: Int
  public var reason: WaterfallReason

  public init(categoryID: UUID, name: String, cents: Int, reason: WaterfallReason) {
    self.categoryID = categoryID
    self.name = name
    self.cents = cents
    self.reason = reason
  }
}

public enum WaterfallReason: String, Equatable {
  case overspent
  case dueThisWeek
  case scheduledBill
  case remainingTarget

  public var label: String {
    switch self {
    case .overspent: return "Cover overspending first"
    case .dueThisWeek: return "Due this week"
    case .scheduledBill: return "Scheduled bill"
    case .remainingTarget: return "Top up target"
    }
  }
}

/// Waterfall preview over the live month. `fundDues` maps categoryID →
/// due date for fund/scheduled rows (the view reads `fundState`s); `now`
/// anchors "this week". Stops before overdrawing `leftToAssign`.
// TODO(plan 01 §2): confirm the waterfall basis with product — need is
// currently `planned − spent` (absorbing Ready-to-Place), so confirm that
// absorbing definition before changing any row math here.
public func waterfallSuggestions(
  month: BudgetMonth,
  fundDues: [UUID: Date],
  leftToAssign: Int,
  now: Date = Date(),
  calendar: Calendar = .current
) -> [WaterfallSuggestion] {
  guard leftToAssign > 0 else { return [] }
  var out: [WaterfallSuggestion] = []
  var budget = leftToAssign
  func take(_ cents: Int) -> Int {
    let give = min(max(cents, 0), budget)
    budget -= give
    return give
  }

  let expense = month.groups.filter { !$0.isIncomeGroup }.flatMap(\.categories)
  // 1. Overspent cash first.
  for cat in expense.filter(\.isOverspent).sorted(by: { $0.spent - $0.planned > $1.spent - $1.planned }) {
    let need = cat.spent - cat.planned
    let give = take(need)
    if give > 0 { out.append(WaterfallSuggestion(categoryID: cat.id, name: cat.name, cents: give, reason: .overspent)) }
    if budget <= 0 { return out }
  }
  let weekAhead = calendar.date(byAdding: .day, value: 7, to: calendar.startOfDay(for: now)) ?? now
  // 2. Targets due this week.
  for cat in expense {
    guard let due = fundDues[cat.id], due <= weekAhead else { continue }
    guard !cat.isOverspent else { continue }
    let need = max(0, cat.planned - cat.spent)
    if need <= 0 { continue }
    let give = take(need)
    if give > 0 { out.append(WaterfallSuggestion(categoryID: cat.id, name: cat.name, cents: give, reason: .dueThisWeek)) }
    if budget <= 0 { return out }
  }
  // 3. Scheduled bills (any dated fund row past this week), then 4. the
  // remaining under-planned targets.
  for pass: WaterfallReason in [.scheduledBill, .remainingTarget] {
    for cat in expense {
      let hasDue = fundDues[cat.id] != nil
      if pass == .scheduledBill, !hasDue { continue }
      if pass == .remainingTarget, hasDue { continue }
      guard !cat.isOverspent else { continue }
      if out.contains(where: { $0.categoryID == cat.id }) { continue }
      let need = max(0, cat.planned - cat.spent)
      if need <= 0 { continue }
      let give = take(need)
      if give > 0 { out.append(WaterfallSuggestion(categoryID: cat.id, name: cat.name, cents: give, reason: pass)) }
      if budget <= 0 { return out }
    }
  }
  return out
}

// MARK: Money field

/// Locale-aware cents field (plan 11 §3): parses via `centsFromDollars`,
/// shows an inline error instead of blocking, and exposes a validated
/// value. `allowZero` gates $0 saves (starting balances allow it, planned
/// amounts allow it, paychecks don't).
public struct MoneyField: View {
  public var label: String
  public var placeholder: String
  @Binding public var text: String
  public var allowZero: Bool
  public var allowNegative: Bool

  public init(
    label: String, placeholder: String = "0.00", text: Binding<String>,
    allowZero: Bool = true, allowNegative: Bool = false
  ) {
    self.label = label
    self.placeholder = placeholder
    self._text = text
    self.allowZero = allowZero
    self.allowNegative = allowNegative
  }

  /// Validated cents, or `nil` with an inline `error` explaining why.
  public var cents: Int? {
    guard
      let value = centsFromDollars(
        text, signed: allowNegative)
    else { return nil }
    if !allowZero, value <= 0 { return nil }
    if !allowNegative, value < 0 { return nil }
    return value
  }

  public var error: String? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return "Enter an amount." }
    guard centsFromDollars(text, signed: allowNegative) != nil else {
      return "That amount didn't parse — try like 125.50."
    }
    if !allowZero, let value = centsFromDollars(text, signed: allowNegative),
      value <= 0
    {
      return "Enter an amount greater than zero."
    }
    return nil
  }

  public var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      TextField(placeholder, text: $text)
        .decimalKeyboard()
        .monospacedDigit()
        .accessibilityLabel(label)
      if let error {
        Text(error)
          .font(.footnote)
          .foregroundStyle(.red)
          .accessibilityLabel("\(label) error: \(error)")
      }
    }
  }
}
