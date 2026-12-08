import Foundation

// MARK: - Quick-add inbox + Siri intent (plan 03 §micro-interactions 1–2)
//
// "Log coffee" without opening the app: the Siri / App Intent and the
// home-icon quick action both drop an amount + category name into the
// inbox; the app claims it on launch/activate and creates the transaction
// through `BudgetStore.addTransaction` (so envelope math, payee linking,
// and sync stay on the one true path).
//
// The inbox is a small UserDefaults queue (standard, per-device — never
// synced, never leaves the device). Best-effort and bounded (cap 20, oldest
// dropped first) so a stuck intent can never grow storage.

/// One unclaimed quick-add request from an intent or quick action.
public struct QuickAddRequest: Codable, Equatable {
  public var amountCents: Int
  public var categoryName: String
  public var note: String
  public var requestedAt: Date

  public init(amountCents: Int, categoryName: String, note: String = "", requestedAt: Date = Date()) {
    self.amountCents = amountCents
    self.categoryName = categoryName
    self.note = note
    self.requestedAt = requestedAt
  }
}

public enum QuickAddInbox {
  private static let key = "dd.quickAddInbox.v1"
  private static let cap = 20

  /// Queue a request (intent side). Amounts must be positive; anything else
  /// is refused so the register can never gain a negative quick-add.
  /// Returns whether the request was queued.
  @discardableResult
  public static func save(
    _ request: QuickAddRequest, defaults: UserDefaults = .standard
  ) -> Bool {
    guard request.amountCents > 0,
      !request.categoryName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return false }
    var queue = pending(defaults: defaults)
    queue.append(request)
    if queue.count > cap {
      queue.removeFirst(queue.count - cap)
    }
    guard let data = try? JSONEncoder().encode(queue) else { return false }
    defaults.set(data, forKey: key)
    return true
  }

  /// Unclaimed requests, oldest first (app side).
  public static func pending(defaults: UserDefaults = .standard) -> [QuickAddRequest] {
    guard let data = defaults.data(forKey: key) else { return [] }
    return (try? JSONDecoder().decode([QuickAddRequest].self, from: data)) ?? []
  }

  /// Claim everything (app side claims on activate, then creates the rows).
  /// Returns the claimed requests; the inbox clears atomically.
  @discardableResult
  public static func claimAll(defaults: UserDefaults = .standard) -> [QuickAddRequest] {
    let queue = pending(defaults: defaults)
    defaults.removeObject(forKey: key)
    return queue
  }
}

#if canImport(AppIntents)
  import AppIntents

  /// Siri: "Log coffee in Dollar Den". Amount + category name; the request
  /// lands in `QuickAddInbox` for the app to materialize on next activate
  /// (no store access from the intent process — one creation path only).
  /// NOTE: the activate-side `claimAll` hook is a follow-up (it lives in the
  /// app entry, outside the Today/Router/Widgets lane), so the dialog below
  /// deliberately promises only what this PR delivers: the request is saved
  /// and waiting in the app. Do NOT reword it to promise auto-adding until
  /// the claim hook lands.
  @available(iOS 17, *)
  public struct LogExpenseIntent: AppIntent {
    // Title doubles as the Shortcuts action name: "Log spending" matches
    // the hero button and stays clear of Dime's "Log Expense" label.
    public static var title: LocalizedStringResource = "Log spending"
    public static var description = IntentDescription(
      "Log spending to a budget category without opening the app.")

    @Parameter(title: "Amount", description: "Dollars spent, e.g. 4.50")
    public var amount: Double

    @Parameter(title: "Category", description: "Budget category name, e.g. Coffee")
    public var category: String

    @Parameter(title: "Note", description: "Optional note")
    public var note: String?

    public init() {}

    public init(amount: Double, category: String, note: String? = nil) {
      self.amount = amount
      self.category = category
      self.note = note
    }

    public func perform() async throws -> some IntentResult & ProvidesDialog {
      let cents = Int((amount * 100).rounded())
      let request = QuickAddRequest(
        amountCents: cents,
        categoryName: category.trimmingCharacters(in: .whitespacesAndNewlines),
        note: (note ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
      guard cents > 0,
        !request.categoryName.isEmpty,
        QuickAddInbox.save(request)
      else {
        throw IntentError.message("Say an amount and a category, like “log 4.50 coffee”.")
      }
      return .result(
        dialog: "Saved for \(request.categoryName) — open Dollar Den to add it to your budget.")
    }
  }

  private enum IntentError: Error, CustomLocalizedStringResourceConvertible {
    case message(String)

    var localizedStringResource: LocalizedStringResource {
      switch self {
      case .message(let text): return LocalizedStringResource(stringLiteral: text)
      }
    }
  }
#endif
