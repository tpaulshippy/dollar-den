import Foundation

// MARK: - Quick-add inbox + Siri intent (plan 03 §micro-interactions 1–2)
//
// "Log coffee" without opening the app: the Siri / App Intent and the
// home-icon quick action both drop an amount + category name into the
// inbox; the app claims it on launch/activate and creates the transaction
// through `BudgetStore.addTransaction` (so envelope math, payee linking,
// and sync stay on the one true path).
//
// The inbox is a small queue in the shared App Group defaults (P0-3), so
// the Siri App Intent — which can run outside the app process — and the app
// read the same store. Per-device, never synced, never leaves the device.
// Falls back to `.standard` when the group suite is unavailable (tests,
// macOS builds). Best-effort and bounded (cap 20, oldest dropped first) so
// a stuck intent can never grow storage.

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

  /// The shared-group defaults both the intent and the app use. Exposed so
  /// the app's activate path and the intent read the same store.
  public static var sharedDefaults: UserDefaults { DollarDenGroups.sharedDefaults }

  /// Queue a request (intent side). Amounts must be positive; anything else
  /// is refused so the register can never gain a negative quick-add.
  /// Returns whether the request was queued.
  @discardableResult
  public static func save(
    _ request: QuickAddRequest, defaults: UserDefaults? = nil
  ) -> Bool {
    let store = defaults ?? sharedDefaults
    guard request.amountCents > 0,
      !request.categoryName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return false }
    var queue = pending(defaults: store)
    queue.append(request)
    if queue.count > cap {
      queue.removeFirst(queue.count - cap)
    }
    guard let data = try? JSONEncoder().encode(queue) else { return false }
    store.set(data, forKey: key)
    return true
  }

  /// Unclaimed requests, oldest first (app side).
  public static func pending(defaults: UserDefaults? = nil) -> [QuickAddRequest] {
    let store = defaults ?? sharedDefaults
    guard let data = store.data(forKey: key) else { return [] }
    return (try? JSONDecoder().decode([QuickAddRequest].self, from: data)) ?? []
  }

  /// Claim everything (app side claims on activate, then creates the rows).
  /// Returns the claimed requests; the inbox clears atomically.
  @discardableResult
  public static func claimAll(defaults: UserDefaults? = nil) -> [QuickAddRequest] {
    let store = defaults ?? sharedDefaults
    let queue = pending(defaults: store)
    store.removeObject(forKey: key)
    return queue
  }
}

/// Result of materializing the Siri/quick-action inbox into the store.
public struct QuickAddClaimResult: Equatable {
  public var succeeded: Int
  public var failed: [QuickAddRequest]

  public init(succeeded: Int, failed: [QuickAddRequest] = []) {
    self.succeeded = succeeded
    self.failed = failed
  }
}

/// Resolve a Siri category name to a category id: exact match
/// (case-insensitive, expense categories first), then `contains` in either
/// direction, then the payee default for the raw text. Nil when nothing
/// resolves — the caller reports the request as failed instead of guessing.
/// Resolves are MainActor-bound (the store is); callers are the activate
/// and sheet-appear paths, both MainActor.
@MainActor
public func resolveQuickAddCategory(name: String, in store: BudgetStore) -> UUID? {
  let needle = name.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !needle.isEmpty else { return nil }
  let all = store.month.groups.flatMap(\.categories)
  guard !all.isEmpty else { return nil }
  let expense = store.month.groups
    .filter { !CategoryGroup.isIncomeGroupName($0.name) }
    .flatMap(\.categories)
  let liveIDs = Set(all.map(\.id))
  if let hit = expense.first(where: { $0.name.compare(needle, options: .caseInsensitive) == .orderedSame }) {
    return hit.id
  }
  if let hit = all.first(where: { $0.name.compare(needle, options: .caseInsensitive) == .orderedSame }) {
    return hit.id
  }
  let folded = needle.lowercased()
  if let hit = expense.first(where: {
    $0.name.lowercased().contains(folded) || folded.contains($0.name.lowercased())
  }) {
    return hit.id
  }
  if let hit = all.first(where: {
    $0.name.lowercased().contains(folded) || folded.contains($0.name.lowercased())
  }) {
    return hit.id
  }
  if let payeeDefault = store.matchPayee(raw: needle)?.defaultCategoryID,
    liveIDs.contains(payeeDefault)
  {
    return payeeDefault
  }
  return nil
}

/// Claim every queued quick-add request and create the rows through
/// `BudgetStore.addTransaction` — the one creation path, so envelope math,
/// payee linking, and sync stay correct. Runs on activate (belt) and on
/// QuickAddSheet appear (suspenders); claiming is atomic, so a second call
/// finds an empty inbox and is a no-op.
@MainActor
@discardableResult
public func claimQuickAddInbox(
  into store: BudgetStore,
  defaults: UserDefaults? = nil,
  date: Date = Date()
) -> QuickAddClaimResult {
  let requests = QuickAddInbox.claimAll(defaults: defaults)
  guard !requests.isEmpty else { return QuickAddClaimResult(succeeded: 0) }
  var succeeded = 0
  var failed: [QuickAddRequest] = []
  for request in requests {
    guard request.amountCents > 0,
      let categoryID = resolveQuickAddCategory(name: request.categoryName, in: store)
    else {
      failed.append(request)
      continue
    }
    let payee =
      request.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? request.categoryName.trimmingCharacters(in: .whitespacesAndNewlines)
      : request.note.trimmingCharacters(in: .whitespacesAndNewlines)
    store.addTransaction(
      BudgetTransaction(
        date: date, payee: payee, categoryID: categoryID,
        amountCents: request.amountCents,
        accountID: store.defaultAccountID()))
    succeeded += 1
  }
  return QuickAddClaimResult(succeeded: succeeded, failed: failed)
}

#if canImport(AppIntents)
  import AppIntents

  /// Siri: "Log coffee in Dollar Den". Amount + category name; the request
  /// lands in `QuickAddInbox` and the app materializes it on next activate
  /// (no store access from the intent process — one creation path only).
  ///
  /// Two Siri surfaces: this iOS 17+ intent files SILENTLY (rows appear on
  /// next launch, unresolvable names surface via the sheet's inbox notice);
  /// the iOS 16+ `LogCoffeeIntent` instead PREFILLS the visible amount-first
  /// sheet for on-screen confirm. They coexist (independent transports) —
  /// see the precedence note on `LogCoffeeIntent`.
  @available(iOS 17, *)
  public struct LogExpenseIntent: AppIntent {
    public static var title: LocalizedStringResource = "Log expense"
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
      // Half-up (`.toNearestOrAwayFromZero`, same as `Money.parseCents` /
      // `centsFromCanonical`) so $x.xx5 rounds the way the register does.
      let cents = Int((amount * 100).rounded(.toNearestOrAwayFromZero))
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
        dialog: "Logged \(request.categoryName) — I will add it when you open Dollar Den.")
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
