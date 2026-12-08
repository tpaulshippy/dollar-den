import SwiftUI

#if canImport(UIKit)
  import UIKit
#endif

// MARK: - Trust polish tokens (lane E: true-black, motion, sheets)
//
// Pure polish: no behaviour change. Central home for the three lane-E
// concerns so every card/picker reads the same values:
// - True-black dark theme: elevated opaque cards over the pure-black
//   system base (semantic `secondary.opacity` washes out to gray on
//   black; opaque elevated tokens hold contrast in both schemes).
// - Full-card sheets: every picker sheet expands to `.large` so XXXL
//   Dynamic Type scrolls instead of clipping.
// - Reduce Motion: one gate for the programmatic scroll animation.

#if canImport(UIKit)
  extension UIColor {
    /// Elevated card: white light, #1C1C1E dark (opaque, true-black safe).
    public static var denCard: UIColor {
      UIColor { traits in
        traits.userInterfaceStyle == .dark
          ? UIColor(white: 0.11, alpha: 1) : .white
      }
    }

    /// Subtle inset fill: secondary grouped light, near-black dark.
    public static var denCardSubtle: UIColor {
      UIColor { traits in
        traits.userInterfaceStyle == .dark
          ? UIColor(white: 0.06, alpha: 1) : .secondarySystemGroupedBackground
      }
    }
  }
#endif

extension Color {
  #if canImport(UIKit)
    /// Elevated card fill — true-black safe (opaque in dark mode).
    public static var denCard: Color { Color(uiColor: .denCard) }
    /// Subtle inset fill — true-black safe.
    public static var denCardSubtle: Color { Color(uiColor: .denCardSubtle) }
  #else
    public static var denCard: Color { Color.white }
    public static var denCardSubtle: Color { Color.gray.opacity(0.15) }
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

  /// Programmatic scroll honoring Reduce Motion: jumps when the user
  /// asks for reduced motion, animates otherwise. Use for the one
  /// `ScrollViewReader.scrollTo` in the budget home.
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
}
