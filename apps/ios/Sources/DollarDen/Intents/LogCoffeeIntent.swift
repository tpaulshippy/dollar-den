import Foundation

// MARK: - "Log coffee" Siri / Shortcuts intent (plan 03, micro-interaction 2)
//
// Pure parsing lives here so `QuickAddTests` covers it on every platform; the
// `AppIntent` itself compiles only where AppIntents exists (iOS 16+). The
// intent opens the app when run, then stages a `LogCoffeeRequest` in the
// `QuickAddLaunchInbox` — the visible-tab host claims it and presents the
// same amount-first sheet prefilled. No Budget-math changes.

/// Parse a spoken/typed amount ("4.50", "$4.50", "4 dollars 50") into cents.
/// Currency symbols and the word "dollars" are stripped before delegating to
/// the locale-aware `Money.parseCents`; anything unparseable returns nil.
public func parseLogCoffeeAmount(_ text: String) -> Int? {
  var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !s.isEmpty else { return nil }
  s = s.replacingOccurrences(of: "$", with: "")
  s = s.replacingOccurrences(of: "dollars", with: " ", options: .caseInsensitive)
  s = s.replacingOccurrences(of: "dollar", with: " ", options: .caseInsensitive)
  s = s.trimmingCharacters(in: .whitespacesAndNewlines)
  return Money.parseCents(s)
}

#if canImport(AppIntents)
  import AppIntents

  /// Siri + Shortcuts action: "log coffee". Optional amount and shop;
  /// the app opens onto the amount-first sheet prefilled so the <10s target
  /// holds even hands-free. VoiceOver-friendly title and summary.
  @available(iOS 16, *)
  public struct LogCoffeeIntent: AppIntent {
    public static var title: LocalizedStringResource = "Log coffee"
    public static var description = IntentDescription(
      "Log a coffee purchase with the amount-first quick-add sheet.")
    public static var openAppWhenRun: Bool = true

    @Parameter(title: "Amount", description: "How much the coffee cost.")
    public var amount: Double?

    @Parameter(title: "Shop", description: "Which coffee shop.")
    public var shop: String?

    public init() {}

    public init(amount: Double?, shop: String?) {
      self.amount = amount
      self.shop = shop
    }

    public static var parameterSummary: some ParameterSummary {
      Summary("Log \(\.$shop) coffee \(\.$amount)")
    }

    public func perform() async throws -> some IntentResult & ProvidesDialog {
      // Round to whole cents at the boundary (P2): `String(Double)` can print
      // float dust ("19.989999…") that mis-parses; integer cents never do.
      let cents: Int?
      if let amount {
        let rounded = Int((amount * 100).rounded())
        cents = (rounded > 0 && rounded <= maxAmountCents) ? rounded : nil
      } else {
        cents = nil
      }
      let request = LogCoffeeRequest(
        payee: (shop?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
          $0.isEmpty ? nil : $0
        } ?? "Coffee",
        cents: cents)
      await MainActor.run {
        QuickAddLaunchInbox.post(request)
      }
      if let cents {
        return .result(
          dialog: "Opening quick-add for \(request.payee), \(Money.string(cents: cents)).")
      }
      return .result(dialog: "Opening quick-add for \(request.payee).")
    }
  }

  /// Shortcuts gallery surface: the intent donates automatically; this groups
  /// the phrase so "log coffee" resolves without opening Shortcuts first.
  @available(iOS 16, *)
  public struct DollarDenShortcuts: AppShortcutsProvider {
    public static var appShortcuts: [AppShortcut] {
      AppShortcut(
        intent: LogCoffeeIntent(),
        phrases: ["Log coffee with \(.applicationName)"],
        shortTitle: "Log coffee",
        systemImageName: "cup.and.saucer")
    }
  }
#endif
