import Foundation

// MARK: - Quick-add inbox + Siri intent (plan 03 §micro-interactions 1–2)
//
// "Log coffee" without opening the app: the Siri / App Intent drops an
// amount + category name into the inbox; the app claims it on launch/activate
// (`QuickAddInbox.drain(into:)` in this file) and creates the transaction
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

  /// First-expense-category match for an intent category name
  /// (case-insensitive, mirroring the QuickAddSheet grid which hides
  /// income-group and hidden categories). Nil when the name doesn't
  /// resolve — the caller falls back to an unassigned row.
  @MainActor
  public static func resolveCategory(
    named name: String, in store: BudgetStore
  ) -> BudgetCategory? {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    return store.month.groups
      .filter { !CategoryGroup.isIncomeGroupName($0.name) }
      .flatMap(\.categories)
      .filter { !$0.isHidden }
      .first {
        $0.name.localizedCaseInsensitiveCompare(trimmed) == .orderedSame
      }
  }

  /// Clamp a date into the store's open month (mirrors QuickAddSheet.save):
  /// intents carry no date, so "today" is the only sane default and the
  /// sheet never writes outside its month either.
  @MainActor
  public static func clampedToday(for store: BudgetStore, now: Date = Date()) -> Date {
    let parts = store.month.monthKey.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 2 else { return now }
    var comps = DateComponents()
    comps.year = parts[0]
    comps.month = parts[1]
    comps.day = 1
    let calendar = Calendar.current
    guard let start = calendar.date(from: comps),
      let next = calendar.date(byAdding: .month, value: 1, to: start)
    else { return now }
    return min(max(now, start), next.addingTimeInterval(-1))
  }
}

extension QuickAddInbox {
  /// Claim everything and materialize one transaction per request on `store`
  /// (the launch/activate path in `DollarDenApp`). Category names resolve
  /// via `resolveCategory(named:in:)`; an unresolvable name falls back to an
  /// unassigned row (`categoryID == nil`) with the raw name as payee —
  /// exactly what the sheet produces when no category is picked, and
  /// `addTransaction`'s payee-default fill can still attach a category.
  /// Returns the created transactions, oldest request first.
  @MainActor
  @discardableResult
  public static func drain(
    into store: BudgetStore, defaults: UserDefaults = .standard
  ) -> [BudgetTransaction] {
    let requests = claimAll(defaults: defaults)
    var created: [BudgetTransaction] = []
    for request in requests {
      let match = resolveCategory(named: request.categoryName, in: store)
      // Sheet parity: an explicit note wins as payee, else the category name.
      let note = request.note.trimmingCharacters(in: .whitespacesAndNewlines)
      let tx = BudgetTransaction(
        date: clampedToday(for: store, now: request.requestedAt),
        payee: note.isEmpty ? request.categoryName : note,
        categoryID: match?.id,
        amountCents: request.amountCents,
        accountID: store.defaultAccountID())
      store.addTransaction(tx)
      created.append(tx)
    }
    return created
  }
}

#if canImport(AppIntents)
  import AppIntents

  /// Siri: "Log coffee in Dollar Den". Amount + category name; the request
  /// lands in `QuickAddInbox` and the app materializes it via
  /// `QuickAddInbox.drain(into:)` on launch/activate (no store access from
  /// the intent process — one creation path only). Anything still queued
  /// when the quick-add sheet appears is claimed there for prefill instead,
  /// so the same request is never added twice.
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
