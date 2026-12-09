import Foundation

// MARK: - "Log coffee" Siri / Shortcuts intent (plan 03, micro-interaction 2)
//
// Pure parsing lives here so `QuickAddTests` covers it on every platform; the
// `AppIntent` itself compiles only where AppIntents exists (iOS 16+). The
// intent opens the app when run, then stages a `LogCoffeeRequest` in the
// `QuickAddLaunchInbox` — the visible-tab host claims it and presents the
// same amount-first sheet prefilled. No Budget-math changes.
//
// Two Siri surfaces: this iOS 16+ intent PREFILLS the visible sheet (user
// confirms on screen); the iOS 17+ `LogExpenseIntent` stages silently into
// `QuickAddInbox` and the app materializes rows on next activate with no
// sheet. They coexist (independent transports): if both fire, the silent
// rows land AND the sheet prefills — the sheet path never double-creates,
// because it saves only on an explicit Save tap.

/// Parse a spoken/typed amount ("4.50", "$4.50", "4 dollars 50", "50 cents")
/// into cents. Currency symbols and the words dollar(s)/cent(s) are stripped
/// before delegating to the locale-aware `Money.parseCents`; anything
/// unparseable returns nil.
///
/// Two bare numbers after stripping ("4 dollars 50" → "4 50") read as
/// dollars.cents — without this the space collapses in `Money.parseCents`
/// and $4.50 misparses as $450. A lone cents phrasing ("50 cents") returns
/// the number directly (it is already cents, not dollars).
public func parseLogCoffeeAmount(_ text: String) -> Int? {
  var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !s.isEmpty else { return nil }
  s = s.replacingOccurrences(of: "$", with: "")
  s = s.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !s.isEmpty else { return nil }
  // "50 cents" / "1 cent": the bare number is already cents.
  if let caps = fullMatch(#"^(\d+)\s*cents?$"#, in: s),
    let n = Int(caps[0]), n <= maxAmountCents
  {
    return n
  }
  s = s.replacingOccurrences(of: "dollars", with: " ", options: .caseInsensitive)
  s = s.replacingOccurrences(of: "dollar", with: " ", options: .caseInsensitive)
  s = s.replacingOccurrences(of: "cents", with: " ", options: .caseInsensitive)
  s = s.replacingOccurrences(of: "cent", with: " ", options: .caseInsensitive)
  s = s.trimmingCharacters(in: .whitespacesAndNewlines)
  // "4 dollars 50" / "4 dollars 50 cents" → "4 50": dollars.cents.
  if let caps = fullMatch(#"^(\d+)\s+(\d{1,2})$"#, in: s) {
    s = "\(caps[0]).\(caps[1])"
  }
  return Money.parseCents(s)
}

/// Full-string regex match returning the capture groups, or nil (including a
/// bad pattern — never traps on device Siri input).
private func fullMatch(_ pattern: String, in s: String) -> [String]? {
  guard let re = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else {
    return nil
  }
  let range = NSRange(s.startIndex..., in: s)
  guard let m = re.firstMatch(in: s, options: [], range: range),
    m.range == range
  else { return nil }
  return (1..<m.numberOfRanges).map { i in
    let r = m.range(at: i)
    guard r.location != NSNotFound, let sr = Range(r, in: s) else { return "" }
    return String(s[sr])
  }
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
      // Half-up (`.toNearestOrAwayFromZero`, same as `Money.parseCents` /
      // `centsFromCanonical`) so $x.xx5 always rounds the way the register does.
      let cents: Int?
      if let amount {
        let rounded = Int((amount * 100).rounded(.toNearestOrAwayFromZero))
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
