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

// MARK: Card surfaces (true-black dark-first)

/// Card surface tokens (plan 03: true-black dark is first-class, not an
/// afterthought). Light stays white/grouped; dark gets pure black with a
/// hairline border instead of a grey wash.
public struct BudgetCard: ViewModifier {
  public var style: Style
  @Environment(\.colorScheme) private var colorScheme

  public enum Style {
    case primary
    case subtle
  }

  public init(style: Style = .primary) {
    self.style = style
  }

  public func body(content: Content) -> some View {
    content
      .background(
        RoundedRectangle(cornerRadius: 12)
          .fill(cardFill)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 12)
          .strokeBorder(borderColor, lineWidth: borderWidth)
      )
  }

  private var cardFill: Color {
    if colorScheme == .dark {
      // True black surfaces: primary cards lift slightly, subtle ones sit
      // directly on black so hierarchy reads without grey boxes.
      return style == .primary ? Color(white: 0.11) : Color(white: 0.06)
    }
    return style == .primary ? .white : Color.secondary.opacity(0.12)
  }

  private var borderColor: Color {
    if colorScheme == .dark {
      return Color.white.opacity(style == .primary ? 0.12 : 0.07)
    }
    return Color.clear
  }

  private var borderWidth: CGFloat {
    colorScheme == .dark ? 0.5 : 0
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

// MARK: Category identity (emoji + color, both optional)

// Dime gripe fix: emoji is optional, never required.
public extension BudgetCategory {
  /// Leading emoji, if the user set one. Single-grapheme enforced at write.
  var displayEmoji: String? {
    guard let emoji, !emoji.isEmpty else { return nil }
    return emoji
  }

  /// Resolved accent color from `colorHex`, falling back to green.
  var accentColor: Color {
    CategoryIdentity.color(hex: colorHex)
  }
}

/// Identity helpers: emoji validation + a fixed palette so colors stay
/// harmonious in both themes (never neon-on-black).
public enum CategoryIdentity {
  /// Small curated palette (hex). Warm default first, Dime-calm throughout.
  public static let palette: [String] = [
    "34C759", "0A84FF", "FF9F0A", "FF375F", "BF5AF2",
    "64D2FF", "FFD60A", "FF6482", "30B0C7", "AC8E68",
  ]

  /// Normalize an emoji entry: trims, keeps the first grapheme cluster,
  /// blank → nil. Never required — nil just means "no emoji".
  public static func normalizeEmoji(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let first = trimmed.first else { return nil }
    return String(first)
  }

  /// Validate a hex string (`RRGGBB`, optional leading `#`). Nil/blank →
  /// nil (falls back to default green, not an error).
  public static func normalizeHex(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let hex = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: "#", with: "").uppercased()
    guard !hex.isEmpty else { return nil }
    guard hex.count == 6, hex.allSatisfy(\.isHexDigit) else { return nil }
    return hex
  }

  /// Resolve a hex string to a SwiftUI color. Invalid/nil → default green.
  public static func color(hex: String?) -> Color {
    guard let hex = normalizeHex(hex),
      let value = UInt32(hex, radix: 16)
    else { return .green }
    let r = Double((value >> 16) & 0xFF) / 255
    let g = Double((value >> 8) & 0xFF) / 255
    let b = Double(value & 0xFF) / 255
    return Color(red: r, green: g, blue: b)
  }
}
