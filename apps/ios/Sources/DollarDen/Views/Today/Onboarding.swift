import Foundation

// MARK: - Trust onboarding (lane A)
//
// First-run trust: no login wall, straight into tracking. The welcome card
// on Today offers three exits — fund-your-first-envelope (one tap),
// a sample-household preview (reversible), or skip — and a UserDefaults
// seen-flag makes the dismissal stick. Pure store-API calls only: no
// Budget math, rules, import, reflect, or debt logic lives here.

/// Onboarding state + one-tap actions over `BudgetStore`'s public API.
/// `UserDefaults`-backed (never synced, never leaves the device).
/// Main-actor because every action touches the `@MainActor` store.
@MainActor
public enum Onboarding {
  /// Set once the user funds, samples, or skips — the welcome card never
  /// shows again on this device.
  public static let seenKey = "den.dollar.onboardingSeen"
  /// Seeded sample group ids (JSON `[UUID]`) for reversible discard.
  public static let sampleGroupsKey = "den.dollar.sampleGroupIDs"
  /// Seeded sample transaction ids (JSON `[UUID]`) for reversible discard.
  public static let sampleTransactionsKey = "den.dollar.sampleTransactionIDs"

  public static var defaults: UserDefaults { .standard }

  public static var hasSeen: Bool {
    defaults.bool(forKey: seenKey)
  }

  public static func markSeen() {
    defaults.set(true, forKey: seenKey)
  }

  /// Reset for tests/previews only.
  public static func resetForTesting() {
    defaults.removeObject(forKey: seenKey)
    defaults.removeObject(forKey: sampleGroupsKey)
    defaults.removeObject(forKey: sampleTransactionsKey)
  }

  /// Whether the welcome card should show for this store: a brand-new
  /// household whose owner has not yet funded, sampled, or skipped.
  public static func shouldShow(for store: BudgetStore) -> Bool {
    !hasSeen && store.month.groups.isEmpty && store.month.plannedIncome == 0
      && store.transactions.allSatisfy({ $0.deletedAt != nil })
  }

  public static var hasSample: Bool {
    !sampleGroupIDs.isEmpty || !sampleTransactionIDs.isEmpty
  }

  // MARK: - One-tap: fund your first envelope

  /// One-tap starter plan: $3,000 planned income with a single $400
  /// Groceries envelope in an Essentials group. Fills blanks only —
  /// never overwrites existing income, groups, or planned amounts —
  /// then marks onboarding seen.
  public static func fundFirstEnvelope(store: BudgetStore) {
    if store.month.plannedIncome == 0 {
      store.setPlannedIncome(300_000)
    }
    if store.month.groups.isEmpty {
      if let groupID = store.addGroup(name: "Essentials") {
        store.addCategory(groupID: groupID, name: "Groceries", planned: 40_000)
      }
    }
    markSeen()
  }

  // MARK: - Sample household preview (reversible)

  /// Static preview rows for the sample card — display only, no store
  /// writes until `loadSample` runs.
  public static let samplePreviewIncome = 320_000
  public static let samplePreviewRows: [(name: String, planned: Int, spent: Int)] = [
    ("Rent", 140_000, 140_000),
    ("Groceries", 60_000, 42_000),
    ("Dining out", 15_000, 8_500),
    ("Bus pass", 12_000, 6_000),
  ]
  public static let samplePreviewTransactions: [(payee: String, amount: Int)] = [
    ("Whole Foods", 8_642),
    ("Monthly rent", 140_000),
    ("Corner deli", 1_275),
  ]

  /// Seed the sample household into the store (idempotent: no-op while a
  /// seeded sample exists) and remember the seeded ids for `discardSample`.
  /// Marks onboarding seen — the user chose a path, not a blank slate.
  public static func loadSample(store: BudgetStore) {
    guard !hasSample else { return }
    var groupIDs: [UUID] = []
    var txIDs: [UUID] = []
    if store.month.plannedIncome == 0 {
      store.setPlannedIncome(samplePreviewIncome)
    }
    if let housing = store.addGroup(name: "Sample · Housing") {
      groupIDs.append(housing)
      store.addCategory(groupID: housing, name: "Rent", planned: 140_000)
    }
    if let food = store.addGroup(name: "Sample · Food") {
      groupIDs.append(food)
      if let groceries = store.addCategory(
        groupID: food, name: "Groceries", planned: 60_000)
      {
        let tx = BudgetTransaction(
          payee: "Whole Foods", categoryID: groceries, amountCents: 8_642,
          note: "Sample — discard anytime")
        store.addTransaction(tx)
        txIDs.append(tx.id)
      }
      store.addCategory(groupID: food, name: "Dining out", planned: 15_000)
    }
    if let going = store.addGroup(name: "Sample · Getting around") {
      groupIDs.append(going)
      store.addCategory(groupID: going, name: "Bus pass", planned: 12_000)
    }
    saveIDs(groupIDs, key: sampleGroupsKey)
    saveIDs(txIDs, key: sampleTransactionsKey)
    markSeen()
  }

  /// Remove the seeded sample: trash seeded transactions, delete seeded
  /// groups, clear the id ledger. Leaves anything the user added themselves
  /// untouched. Does not clear the seen-flag — discarding is itself a
  /// choice, and the card must not nag back.
  public static func discardSample(store: BudgetStore) {
    for id in sampleTransactionIDs {
      store.trashTransaction(id: id)
    }
    for id in sampleGroupIDs {
      store.deleteGroup(id: id)
    }
    defaults.removeObject(forKey: sampleGroupsKey)
    defaults.removeObject(forKey: sampleTransactionsKey)
  }

  // MARK: - Private ledger

  static var sampleGroupIDs: [UUID] { loadIDs(key: sampleGroupsKey) }
  static var sampleTransactionIDs: [UUID] { loadIDs(key: sampleTransactionsKey) }

  private static func saveIDs(_ ids: [UUID], key: String) {
    let raw = ids.map(\.uuidString)
    if let data = try? JSONEncoder().encode(raw) {
      defaults.set(data, forKey: key)
    }
  }

  private static func loadIDs(key: String) -> [UUID] {
    guard let data = defaults.data(forKey: key),
      let raw = try? JSONDecoder().decode([String].self, from: data)
    else { return [] }
    return raw.compactMap(UUID.init(uuidString:))
  }
}
