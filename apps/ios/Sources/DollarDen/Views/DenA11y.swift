import SwiftUI

#if canImport(UIKit)
  import UIKit
#endif

// MARK: - Trust polish tokens (lane E: true-black, motion, sheets)
//
// Pure polish: no behaviour change. Central home for the three lane-E
// concerns so every card/picker reads the same values:
// - Grouped palette: `denBase` (system grouped background — gray light,
//   pure black dark) under elevated opaque `denCard`s. The pairing is
//   load-bearing: white cards need the grouped base beneath them or they
//   vanish on systemBackground hosts, so every plain-ScrollView screen
//   that uses `denCard` must also paint `denBase`. `denCardSubtle` is the
//   inset/groove token (pills, fields, tiles) that sits ON cards.
// - Full-card sheets: picker sheets expand to `.large` so XXXL Dynamic
//   Type scrolls instead of clipping.
// - Reduce Motion: one gate for the programmatic scroll animation.
//
// Semantic colors (not manual white-alpha values) so Increase Contrast
// and future system tuning come along for free.

#if canImport(UIKit)
  extension UIColor {
    /// Grouped base: #F2F2F7 light, pure black dark.
    public static var denBase: UIColor { .systemGroupedBackground }

    /// Elevated card: white light, #1C1C1E dark.
    public static var denCard: UIColor { .secondarySystemGroupedBackground }

    /// Inset groove on cards: #F2F2F7 light, #2C2C2E dark.
    public static var denCardSubtle: UIColor { .tertiarySystemGroupedBackground }
  }
#endif

extension Color {
  #if canImport(UIKit)
    /// Grouped base background — pair with `denCard` hosts.
    public static var denBase: Color { Color(uiColor: .denBase) }
    /// Elevated card fill — true-black safe (opaque in dark mode).
    public static var denCard: Color { Color(uiColor: .denCard) }
    /// Inset groove fill for pills/fields/tiles sitting on cards.
    public static var denCardSubtle: Color { Color(uiColor: .denCardSubtle) }
  #else
    public static var denBase: Color { Color.gray.opacity(0.12) }
    public static var denCard: Color { Color.white }
    public static var denCardSubtle: Color { Color.gray.opacity(0.22) }
  #endif
}

extension View {
  /// Full-card sheet content (lane E XXXL pass): every picker sheet
  /// expands to `.large` with a grabber so XXXL Dynamic Type scrolls
  /// instead of clipping. Apply to the sheet's root (inside the
  /// NavigationStack content — `presentationDetents` only takes effect
  /// on the presented content).
  @ViewBuilder
  public func denFullCard() -> some View {
    #if os(iOS)
      self
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    #else
      self
    #endif
  }
}

/// Programmatic scroll honoring Reduce Motion: jumps when the user asks
/// for reduced motion, animates otherwise. Free function (no `self`):
/// the one animated `ScrollViewReader.scrollTo` in the budget home.
/// (Debt's harness-only scroll is unanimated and stays as-is.)
public func denScroll(
  _ proxy: ScrollViewProxy, to id: String, reduceMotion: Bool
) {
  if reduceMotion {
    proxy.scrollTo(id, anchor: .top)
  } else {
    withAnimation {
      proxy.scrollTo(id, anchor: .top)
    }
  }
}
