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
        Text(DiscreetMode.string(cents: left, discreet: discreet))
          .font(.largeTitle.bold())
          .monospacedDigit()
          .foregroundStyle(heroColor)
          .accessibilityLabel("Ready to place, \(Money.string(cents: left))")
        Text(heroMessage)
          .font(.footnote)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
      }
      .accessibilityElement(children: .combine)
      .accessibilityLabel(
        "Ready to place, \(Money.string(cents: left)). \(message(discreet: false))")
      if state == .empty || state == .over {
        Button(state == .empty ? "Add planned income" : "Fix overspending") {
          if state == .empty { onAddIncome() } else { onFixOverspend() }
        }
        .font(.footnote.bold())
        .buttonStyle(.plain)
        .foregroundStyle(state == .empty ? .green : .red)
        .padding(.top, 2)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityHint(
          state == .empty
            ? "Add your first expected paycheck"
            : "Jump to the overspent list")
      }
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 20)
    .budgetCard()
  }

  private var heroColor: Color {
    switch state {
    case .empty: return .orange
    case .assigned: return .green
    case .unassigned: return .orange
    case .over: return .red
    }
  }

  private var heroMessage: String { message(discreet: discreet) }

  /// VoiceOver always hears real amounts (masking is visual only); the
  /// visible string masks when discreet is on.
  private func message(discreet: Bool) -> String {
    let masked = DiscreetMode.string(cents: left, discreet: discreet)
    let absMasked = DiscreetMode.string(cents: -left, discreet: discreet)
    switch state {
    case .empty:
      return "Set your planned income, then put every dollar somewhere."
    case .assigned:
      return "Every dollar's spoken for 🎉"
    case .unassigned:
      return "\(masked) still looking for a home"
    case .over:
      return "Over by \(absMasked) — trim a plan or cover the gap"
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
        .fill(Color.denCardSubtle)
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

/// Thin rounded progress bar with semantic tint + optimal-pace marker.
/// Custom shapes (not `ProgressView`) so completed/remaining render
/// identically on-device and in the CPU screenshot renderer, with no
/// animation to gate for Reduce Motion (the value just renders).
///
/// - `tint`: explicit override (legacy call sites). `nil` (default) uses
///   `EnvelopeSpendStyle` — green, amber at 85% as a gentle nudge, red over.
/// - `pace`: optimal-burn fraction (0...1, e.g. `monthPaceFraction()`).
///   Renders a small downward triangle above the bar. `nil` hides it.
public struct BudgetProgressBar: View {
  public var progress: Double
  public var tint: Color?
  public var pace: Double?
  /// Explicit overspent state (P2 fix): a $0-plan envelope with spend has
  /// `progress` 0 yet IS overspent — the ratio alone can't tell, so callers
  /// pass the category state instead of letting the bar guess.
  public var overspent: Bool

  public init(progress: Double, tint: Color? = nil, pace: Double? = nil, overspent: Bool = false) {
    self.progress = progress
    self.tint = tint
    self.pace = pace
    self.overspent = overspent
  }

  private var resolvedTint: Color {
    if let tint { return tint }
    let clamped = min(max(progress, 0), 1)
    return EnvelopeSpendStyle.tint(progress: clamped, overspent: overspent || progress > 1)
  }

  public var body: some View {
    VStack(spacing: 1) {
      if let pace {
        GeometryReader { proxy in
          let clampedPace = min(max(pace, 0), 1)
          PaceTriangle()
            .position(
              x: markerX(clampedPace, width: proxy.size.width),
              y: 4
            )
        }
        .frame(height: 8)
      }
      GeometryReader { proxy in
        let clamped = min(max(progress, 0), 1)
        ZStack(alignment: .leading) {
          RoundedRectangle(cornerRadius: 3)
            .fill(Color.denCardSubtle)
            .frame(height: 6)
          RoundedRectangle(cornerRadius: 3)
            .fill(resolvedTint)
            .frame(width: proxy.size.width * clamped, height: 6)
        }
        .frame(height: 6)
      }
      .frame(height: 6)
    }
    .accessibilityHidden(true)
  }

  /// Keeps the 9pt triangle fully inside the bar at the 0/1 edges.
  private func markerX(_ pace: Double, width: CGFloat) -> CGFloat {
    let half: CGFloat = 4.5
    guard width > half * 2 else { return width / 2 }
    return half + pace * (width - half * 2)
  }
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
