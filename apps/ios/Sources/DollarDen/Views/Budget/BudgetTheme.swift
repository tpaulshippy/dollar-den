import Foundation
import SwiftUI

// MARK: - Envelope grid 2.0 theme (plan 03 + plan 01 UI spec)
//
// Dime-clean envelope cards: true-black dark surfaces, semantic spend tints
// with an 85% amber nudge, triangular optimal-pace markers, optional emoji +
// color identity per category, discreet masking, and compact rows. All pure
// view-layer helpers — no store math changes.

// MARK: Spend style (semantic tint)

/// Semantic spend tint (plan 03): calm by default, amber at 85% as a gentle
/// nudge, red once over. Never scolding — the copy stays warm.
public enum EnvelopeSpendStyle: Equatable {
  /// Calm: comfortably under budget.
  case onTrack
  /// Gentle nudge at 85% burn — amber, not red.
  case nudge
  /// Over budget — red, paired with warm "adjust or roll over?" copy.
  case over

  /// Style for a burn ratio (`spent / planned`). Overspent always reads
  /// over, even when `planned` is zero.
  public static func style(progress: Double, overspent: Bool) -> EnvelopeSpendStyle {
    if overspent || progress >= 1 { return .over }
    if progress >= 0.85 { return .nudge }
    return .onTrack
  }

  /// Convenience for views: style → color in one call.
  public static func tint(progress: Double, overspent: Bool) -> Color {
    style(progress: progress, overspent: overspent).color
  }

  /// The display color for this style.
  public var color: Color {
    switch self {
    case .onTrack: return .green
    case .nudge: return .orange
    case .over: return .red
    }
  }
}

// MARK: Month pace (optimal-burn marker)

/// Fraction of the current month elapsed (0...1), in the device calendar.
/// The triangle marker sits here: spend left of it is ahead of pace, right
/// of it is burning fast. Pure + testable; the view passes `Date()` in.
public func monthPaceFraction(on date: Date = Date(), calendar: Calendar = .current) -> Double {
  guard let interval = calendar.dateInterval(of: .month, for: date) else { return 0 }
  let total = interval.end.timeIntervalSince(interval.start)
  guard total > 0 else { return 0 }
  let elapsed = date.timeIntervalSince(interval.start)
  return min(max(elapsed / total, 0), 1)
}

// MARK: Pace triangle marker

/// Small downward triangle marking optimal pace on a progress bar.
public struct PaceTriangle: View {
  public var color: Color

  public init(color: Color = .primary) {
    self.color = color
  }

  public var body: some View {
    TriangleShape()
      .fill(color)
      .frame(width: 9, height: 7)
      .accessibilityHidden(true)
  }
}

/// Downward-pointing triangle used by `PaceTriangle`.
public struct TriangleShape: Shape {
  public init() {}

  public func path(in rect: CGRect) -> Path {
    var path = Path()
    path.move(to: CGPoint(x: rect.midX, y: rect.maxY))
    path.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
    path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
    path.closeSubpath()
    return path
  }
}

// MARK: Card surfaces (thin alias over DenA11y tokens)

/// Envelope card shorthand over the shared `denCard` / `denCardSubtle`
/// tokens (`DenA11y.swift`, PR #3 lane E): one token family, no fork. Kept
/// as a thin alias (not deleted) so budget call sites keep a single terse
/// spelling; the fills are identical to using the tokens directly.
public struct BudgetCard: ViewModifier {
  public var style: Style

  public init(style: Style = .primary) {
    self.style = style
  }

  public enum Style {
    case primary
    case subtle
  }

  public func body(content: Content) -> some View {
    content
      .background(
        RoundedRectangle(cornerRadius: 12)
          .fill(style == .primary ? Color.denCard : Color.denCardSubtle)
      )
  }
}

public extension View {
  /// Envelope card surface: white in light mode, true-black family in dark.
  func budgetCard(_ style: BudgetCard.Style = .primary) -> some View {
    modifier(BudgetCard(style: style))
  }
}

// MARK: Due countdown label

/// Relative due label for fund chips: "in 9d" far out, "due Fri" inside the
/// week, "due today" / "overdue" when it matters most. Pure + testable; the
/// view passes `Date()` as today.
public func envelopeDueLabel(due: Date, today: Date = Date()) -> String {
  let calendar = Calendar.current
  let startToday = calendar.startOfDay(for: today)
  let startDue = calendar.startOfDay(for: due)
  let days = calendar.dateComponents([.day], from: startToday, to: startDue).day ?? 0
  if days < 0 { return "overdue" }
  if days == 0 { return "due today" }
  if days <= 7 {
    let weekday = due.formatted(.dateTime.weekday(.abbreviated))
    return "due \(weekday)"
  }
  return "in \(days)d"
}

// MARK: Discreet mode (eye-toggle)

/// Per-device discreet flag (plan 03): masks every money figure as •••.
/// UserDefaults only — never synced, never leaves the device. Views read it
/// via `@AppStorage(DiscreetMode.key)` so toggling re-renders live; masking
/// is visual only (VoiceOver still hears real amounts).
public enum DiscreetMode {
  public static let key = "dd.discreetMode"

  /// Masked or real money text. Discreet keeps digit width roughly stable
  /// so rows don't jump when toggled.
  public static func string(cents: Int, discreet: Bool) -> String {
    discreet ? "•••" : Money.string(cents: cents)
  }
}

// MARK: Compact rows

/// Per-device compact-row flag (plan 03): denser envelope rows for big
/// budgets. UserDefaults only.
public enum CompactRows {
  public static let key = "dd.compactRows"
}

