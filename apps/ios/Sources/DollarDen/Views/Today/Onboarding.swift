import Foundation

// MARK: - Trust onboarding (lane A)
//
// First-run trust: no login wall, straight into tracking. The welcome card
// on Today offers three exits — fund-your-first-envelope (one tap),
// a sample-household preview (reversible), or skip — and a scoped
// UserDefaults seen-flag makes the dismissal stick per household. Pure
// store-API calls only: no Budget math, rules, import, reflect, or debt
// logic lives here.
//
// Sync honesty (documented, not hidden): the sample is seeded through the
// ordinary `BudgetStore` APIs (groups, categories, transactions, income),
// so it syncs to enrolled peers as ordinary household/month data — there
// is no sample-only sync lane. `discardSample` removes it through the same
// APIs (trash / recategorize / move / delete group), so the removal syncs
// too. Trashed seeded transactions remain ordinary restorable trash rows
// until the user empties trash. Seeding creates the canonical "Whole
// Foods" payee via `addTransaction`'s payee link; discarding the sample
// leaves that deterministic payee residue behind because there is no
// tombstone-payee API in scope here — accepted, and named rather than
// papered over.

/// Onboarding state + one-tap actions over `BudgetStore`'s public API.
/// `UserDefaults`-backed (never synced, never leaves the device).
/// Main-actor because every action touches the `@MainActor` store.
@MainActor
public enum Onboarding {
  /// Base key strings. The keys actually used are scoped variants derived
  /// from the store (see the `scoped*Key(for:)` helpers): global keys would
  /// leak one household's dismissal / sample ledger into another household
  /// or month sharing this device.
  public static let seenKey = "den.dollar.onboardingSeen"
  /// Seeded sample group ids (JSON `[UUID]`) for reversible discard.
  public static let sampleGroupsKey = "den.dollar.sampleGroupIDs"
  /// Seeded sample transaction ids (JSON `[UUID]`) for reversible discard.
  public static let sampleTransactionsKey = "den.dollar.sampleTransactionIDs"
  /// Seeded sample category ids (JSON `[UUID]`): distinguishes seeded
  /// categories from user-added categories inside a seeded group, which
  /// `discardSample` rescues instead of deleting.
  public static let sampleCategoriesKey = "den.dollar.sampleCategoryIDs"
  /// Month the sample was seeded into (`yyyy-MM`); `discardSample` refuses
  /// to act (and refuses to clear the ledger) on any other month's store.
  public static let sampleSeededMonthKey = "den.dollar.sampleSeededMonth"
  /// Pre-sample planned income, recorded ONLY when a load set income from
  /// 0 (presence of the key = "this load set income"). Absent = the load
  /// did not touch income, so discard must never roll income back.
  public static let samplePreIncomeKey = "den.dollar.samplePreIncome"

  /// Seeded groups carry this name prefix (also the peer-device recognition
  /// marker: a peer that synced the sample has no local ledger, but the
  /// prefix-matched groups are still recognisable — and discardable).
  static let sampleGroupPrefix = "Sample · "
  /// Exact note stamped on the one seeded transaction. In the peer case
  /// (no ledger ids) this note is the trash marker — see `discardSample`.
  static let sampleNote = "Sample — discard anytime"

  public static var defaults: UserDefaults { .standard }

  // MARK: - Scoped keys
  //
  // Household scope = `store.directoryURL.lastPathComponent` (the household
  // directory owns `budget-<monthKey>.json`; its last component is stable
  // per household and changes when a different household directory is
  // opened). The seen-flag is household-scoped only — dismissal is not
  // month-bound, so returning next month should not nag again. The sample
  // ledger is household + month scoped — seeding lands in one month file,
  // so Dec's ledger must neither block Jan's `hasSample` nor be cleared or
  // acted on from a Jan store.

  static func householdScope(for store: BudgetStore) -> String {
    let last = store.directoryURL.lastPathComponent
    return last.isEmpty || last == "/" ? store.directoryURL.path : last
  }

  static func scopedSeenKey(for store: BudgetStore) -> String {
    "\(seenKey).\(householdScope(for: store))"
  }

  static func scopedSampleGroupsKey(for store: BudgetStore) -> String {
    "\(sampleGroupsKey).\(householdScope(for: store)).\(store.month.monthKey)"
  }

  static func scopedSampleTransactionsKey(for store: BudgetStore) -> String {
    "\(sampleTransactionsKey).\(householdScope(for: store)).\(store.month.monthKey)"
  }

  static func scopedSampleCategoriesKey(for store: BudgetStore) -> String {
    "\(sampleCategoriesKey).\(householdScope(for: store)).\(store.month.monthKey)"
  }

  static func scopedSampleSeededMonthKey(for store: BudgetStore) -> String {
    "\(sampleSeededMonthKey).\(householdScope(for: store)).\(store.month.monthKey)"
  }

  static func scopedSamplePreIncomeKey(for store: BudgetStore) -> String {
    "\(samplePreIncomeKey).\(householdScope(for: store)).\(store.month.monthKey)"
  }

  // MARK: - Seen flag (household-scoped)

  /// Whether onboarding was already dismissed/confirmed for this store's
  /// household. Set once the user funds, samples, or skips — the welcome
  /// card never shows again for that household on this device.
  public static func hasSeen(for store: BudgetStore) -> Bool {
    defaults.bool(forKey: scopedSeenKey(for: store))
  }

  public static func markSeen(for store: BudgetStore) {
    defaults.set(true, forKey: scopedSeenKey(for: store))
  }

  /// Reset for tests/previews only. Clears the base keys AND every scoped
  /// variant by prefix scan over `dictionaryRepresentation()` — tests use
  /// fresh temp household directories (hence fresh scopes) per case, so a
  /// registry of used keys would need bookkeeping the scan gets for free.
  public static func resetForTesting() {
    let bases = [
      seenKey, sampleGroupsKey, sampleTransactionsKey, sampleCategoriesKey,
      sampleSeededMonthKey, samplePreIncomeKey,
    ]
    for key in defaults.dictionaryRepresentation().keys
    where bases.contains(where: { key == $0 || key.hasPrefix("\($0).") }) {
      defaults.removeObject(forKey: key)
    }
    for base in bases { defaults.removeObject(forKey: base) }
  }

  // MARK: - New-household predicate (single source)

  /// The one newness predicate: no groups, no planned income, and no alive
  /// transactions (a register holding only trashed rows still counts as
  /// new — e.g. right after discarding a sample). Callers combine this
  /// with `hasSeen(for:)`; there is no separate seen-aware variant.
  public static func isNewHousehold(for store: BudgetStore) -> Bool {
    store.month.groups.isEmpty && store.month.plannedIncome == 0
      && store.transactions.allSatisfy({ $0.deletedAt != nil })
  }

  /// Whether a seeded sample is present in this store: scoped ledger ids
  /// intersecting the store's actual contents (stale ledger ids that are
  /// no longer in the store do not count), OR — peer recognition — any
  /// group named with the `Sample · ` prefix (a peer device that received
  /// the sample via sync has an empty local ledger). A ledger recorded
  /// for a different month never counts.
  public static func hasSample(for store: BudgetStore) -> Bool {
    let seededMonth = defaults.string(forKey: scopedSampleSeededMonthKey(for: store))
    if seededMonth == nil || seededMonth == store.month.monthKey {
      let storeGroupIDs = Set(store.month.groups.map(\.id))
      let ledgerGroupIDs = loadIDs(key: scopedSampleGroupsKey(for: store))
      if !ledgerGroupIDs.isEmpty, !Set(ledgerGroupIDs).intersection(storeGroupIDs).isEmpty {
        return true
      }
      let storeCategoryIDs = Set(store.month.groups.flatMap(\.categories).map(\.id))
      let ledgerCategoryIDs = loadIDs(key: scopedSampleCategoriesKey(for: store))
      if !ledgerCategoryIDs.isEmpty,
        !Set(ledgerCategoryIDs).intersection(storeCategoryIDs).isEmpty
      {
        return true
      }
      let storeTransactionIDs = Set(store.transactions.map(\.id))
      let ledgerTransactionIDs = loadIDs(key: scopedSampleTransactionsKey(for: store))
      if !ledgerTransactionIDs.isEmpty,
        !Set(ledgerTransactionIDs).intersection(storeTransactionIDs).isEmpty
      {
        return true
      }
    }
    return store.month.groups.contains(where: { $0.name.hasPrefix(sampleGroupPrefix) })
  }

  // MARK: - One-tap: fund your first envelope

  /// One-tap starter plan: $3,000 planned income with a single $400
  /// Groceries envelope. Fills blanks only — never overwrites existing
  /// income or planned amounts — then marks onboarding seen for this
  /// household. Partial setups are completed: a Groceries category found
  /// anywhere (any group) is kept as-is; if absent it lands in the first
  /// group, or in a freshly created Essentials group on an empty budget.
  /// Closed months are a complete no-op (not even `markSeen`).
  public static func fundFirstEnvelope(store: BudgetStore) {
    guard !store.isClosed else { return }
    if store.month.plannedIncome == 0 {
      store.setPlannedIncome(300_000)
    }
    let groceriesExists = store.month.groups.flatMap(\.categories).contains {
      $0.name.trimmingCharacters(in: .whitespacesAndNewlines)
        .localizedCaseInsensitiveCompare("Groceries") == .orderedSame
    }
    if !groceriesExists {
      let target = store.month.groups.first?.id ?? store.addGroup(name: "Essentials")
      if let target {
        store.addCategory(groupID: target, name: "Groceries", planned: 40_000)
      }
    }
    markSeen(for: store)
  }

  // MARK: - Sample household preview (reversible)

  /// Static preview rows for the sample card — display only, no store
  /// writes until `loadSample` runs. Kept exactly equal to what
  /// `loadSample` seeds (amounts AND spent), so the preview never promises
  /// rows the seed does not create.
  public static let samplePreviewIncome = 320_000
  public static let samplePreviewRows: [(name: String, planned: Int, spent: Int)] = [
    ("Rent", 140_000, 0),
    ("Groceries", 60_000, 8_642),
    ("Dining out", 15_000, 0),
  ]
  public static let samplePreviewTransactions: [(payee: String, amount: Int)] = [
    ("Whole Foods", 8_642),
  ]

  /// Seed the sample household into the store (idempotent: no-op while a
  /// seeded sample is present in this store) and remember the seeded ids
  /// for `discardSample`. Marks onboarding seen — the user chose a path,
  /// not a blank slate. Closed months are a complete no-op.
  ///
  /// Hardening: the scoped ledger (seeded month, pre-sample income, group /
  /// category / transaction ids) is saved incrementally after every step,
  /// so a crash mid-load leaves a discardable partial sample instead of an
  /// unrecorded one (the `Sample · ` prefix is the backstop — see
  /// `hasSample`). The seeded transaction's date is built inside the
  /// store's month (same day-builder shape as the screenshot seed in
  /// `DollarDenApp`), and its id enters the ledger only once the store
  /// actually holds the row.
  public static func loadSample(store: BudgetStore) {
    guard !store.isClosed else { return }
    guard !hasSample(for: store) else { return }
    var groupIDs: [UUID] = []
    var categoryIDs: [UUID] = []
    var txIDs: [UUID] = []
    func saveLedger() {
      saveIDs(groupIDs, key: scopedSampleGroupsKey(for: store))
      saveIDs(categoryIDs, key: scopedSampleCategoriesKey(for: store))
      saveIDs(txIDs, key: scopedSampleTransactionsKey(for: store))
    }
    defaults.set(store.month.monthKey, forKey: scopedSampleSeededMonthKey(for: store))
    if store.month.plannedIncome == 0 {
      // Recorded BEFORE setting income, so a crash between the two still
      // leaves discard able to roll income back. Presence of this key is
      // the "this load set income" marker; the value is the pre-sample
      // income (0 here, since we only set from 0).
      defaults.set(store.month.plannedIncome, forKey: scopedSamplePreIncomeKey(for: store))
      store.setPlannedIncome(samplePreviewIncome)
    } else {
      defaults.removeObject(forKey: scopedSamplePreIncomeKey(for: store))
    }
    if let housing = store.addGroup(name: "Sample · Housing") {
      groupIDs.append(housing)
      saveLedger()
      if let rent = store.addCategory(groupID: housing, name: "Rent", planned: 140_000) {
        categoryIDs.append(rent)
        saveLedger()
      }
    }
    if let food = store.addGroup(name: "Sample · Food") {
      groupIDs.append(food)
      saveLedger()
      if let groceries = store.addCategory(
        groupID: food, name: "Groceries", planned: 60_000)
      {
        categoryIDs.append(groceries)
        saveLedger()
        let tx = BudgetTransaction(
          date: seededDate(in: store.month.monthKey),
          payee: "Whole Foods", categoryID: groceries, amountCents: 8_642,
          note: sampleNote)
        store.addTransaction(tx)
        if store.transactions.contains(where: { $0.id == tx.id }) {
          txIDs.append(tx.id)
          saveLedger()
        }
      }
      if let dining = store.addCategory(groupID: food, name: "Dining out", planned: 15_000) {
        categoryIDs.append(dining)
        saveLedger()
      }
    }
    markSeen(for: store)
  }

  /// Remove the seeded sample without touching anything the user added:
  ///
  /// 1. Trash the seeded transactions (see peer rule below).
  /// 2. Rescue user-added categories inside seeded groups into the first
  ///    non-seeded group (creating "Essentials" only if a rescue is needed
  ///    and no non-seeded group exists) via `moveCategory`.
  /// 3. Recategorize every remaining alive transaction that references a
  ///    SEEDED category to unassigned (`categoryID: nil`) BEFORE deleting
  ///    groups, so user spend stays visible as unassigned instead of
  ///    vanishing with its envelope.
  /// 4. Delete the seeded groups.
  /// 5. Roll income back ONLY if this load set it from 0 (pre-income key
  ///    present) AND income still equals the sample preview income —
  ///    user-edited income is never clobbered.
  /// 6. Clear the scoped ledger for this month only. The seen-flag is NOT
  ///    cleared — discarding is itself a choice, and the card must not nag
  ///    back.
  ///
  /// Peer rule (no local ledger — the sample synced from another device):
  /// seeded category ids are every category inside the `Sample · `-prefixed
  /// groups, so nothing is "rescued" (user categories on the peer are
  /// indistinguishable from seeded ones; their transactions still survive
  /// step 3 as unassigned). Seeded transaction ids are unknown, so trash
  /// only rows carrying the exact sample note — the one seeded transaction
  /// is stamped with it, and a user edit to that note makes the row read
  /// as user data, which is the safe direction. Everything else alive in
  /// seeded categories is recategorized, never trashed.
  ///
  /// Guards: closed months no-op completely (the store's
  /// `trashTransaction` is unguarded, so this gate is load-bearing). A
  /// ledger recorded for a different month no-ops WITHOUT clearing that
  /// ledger — discarding from Jan must never erase Dec's record.
  public static func discardSample(store: BudgetStore) {
    guard !store.isClosed else { return }
    let monthKey = store.month.monthKey
    let ledgerGroupIDs = loadIDs(key: scopedSampleGroupsKey(for: store))
    let ledgerTransactionIDs = loadIDs(key: scopedSampleTransactionsKey(for: store))
    let ledgerCategoryIDs = loadIDs(key: scopedSampleCategoriesKey(for: store))
    let seededMonth = defaults.string(forKey: scopedSampleSeededMonthKey(for: store))
    let hasPreIncome = defaults.object(forKey: scopedSamplePreIncomeKey(for: store)) != nil
    let hasLedgerRecord =
      seededMonth != nil || hasPreIncome || !ledgerGroupIDs.isEmpty
      || !ledgerTransactionIDs.isEmpty || !ledgerCategoryIDs.isEmpty
    if let seededMonth, seededMonth != monthKey, hasLedgerRecord {
      return
    }
    let isPeerCase =
      ledgerGroupIDs.isEmpty && ledgerTransactionIDs.isEmpty
      && ledgerCategoryIDs.isEmpty && seededMonth == nil && !hasPreIncome
    let seededGroups: [CategoryGroup]
    if isPeerCase {
      seededGroups = store.month.groups.filter { $0.name.hasPrefix(sampleGroupPrefix) }
    } else {
      let ledgerGroupIDSet = Set(ledgerGroupIDs)
      seededGroups = store.month.groups.filter { ledgerGroupIDSet.contains($0.id) }
    }
    let seededCategoryIDs: Set<UUID>
    if isPeerCase || ledgerCategoryIDs.isEmpty {
      // Peer case: every category in a prefixed group. Ledger case with no
      // recorded category ids (partial/legacy ledger): every category
      // currently in a seeded group — no seeded/user distinction exists,
      // so nothing is rescued.
      seededCategoryIDs = Set(seededGroups.flatMap(\.categories).map(\.id))
    } else {
      seededCategoryIDs = Set(ledgerCategoryIDs)
    }
    let seededTransactionIDSet = Set(ledgerTransactionIDs)

    // 1. Trash seeded transactions first (recategorize below skips trash).
    if isPeerCase {
      let noteTransactionIDs = store.transactions
        .filter { $0.deletedAt == nil && $0.note == sampleNote }
        .map(\.id)
      for id in noteTransactionIDs {
        store.trashTransaction(id: id)
      }
    } else {
      for id in ledgerTransactionIDs {
        store.trashTransaction(id: id)
      }
    }

    // 2. Rescue user-added categories (ledger case only) out of seeded
    // groups before deletion, so the rows themselves survive.
    if !isPeerCase {
      let userCategoryIDs = seededGroups.flatMap(\.categories)
        .filter { !seededCategoryIDs.contains($0.id) }
        .map(\.id)
      if !userCategoryIDs.isEmpty {
        let seededGroupIDSet = Set(seededGroups.map(\.id))
        var destinationID = store.month.groups
          .first(where: { !seededGroupIDSet.contains($0.id) })?.id
        if destinationID == nil {
          destinationID = store.addGroup(name: "Essentials")
        }
        if let destinationID {
          for categoryID in userCategoryIDs {
            let destinationCount = store.month.groups
              .first(where: { $0.id == destinationID })?.categories.count ?? 0
            store.moveCategory(id: categoryID, toGroup: destinationID, at: destinationCount)
          }
        }
      }
    }

    // 3. User transactions in seeded categories become unassigned BEFORE
    // their groups are deleted, keeping the spend visible.
    let recategorizeIDs = store.transactions.filter { tx in
      tx.deletedAt == nil
        && !seededTransactionIDSet.contains(tx.id)
        && tx.categoryID.map { seededCategoryIDs.contains($0) } == true
    }.map(\.id)
    if !recategorizeIDs.isEmpty {
      store.bulkRecategorize(ids: recategorizeIDs, categoryID: nil)
    }

    // 4. Delete the seeded groups themselves.
    for group in seededGroups {
      store.deleteGroup(id: group.id)
    }

    // 5. Income rollback — only when this load set income (pre-income key
    // present) and nobody edited it since (still exactly the preview).
    if hasPreIncome, store.month.plannedIncome == samplePreviewIncome {
      store.setPlannedIncome(defaults.integer(forKey: scopedSamplePreIncomeKey(for: store)))
    }

    // 6. Clear this month's scoped ledger only.
    defaults.removeObject(forKey: scopedSampleGroupsKey(for: store))
    defaults.removeObject(forKey: scopedSampleTransactionsKey(for: store))
    defaults.removeObject(forKey: scopedSampleCategoriesKey(for: store))
    defaults.removeObject(forKey: scopedSampleSeededMonthKey(for: store))
    defaults.removeObject(forKey: scopedSamplePreIncomeKey(for: store))
  }

  // MARK: - Private ledger

  /// Day-builder for the seeded transaction: a mid-month date inside the
  /// store's own month (same shape as the `DollarDenApp` screenshot seed),
  /// so the seeded row never lands in another month's file.
  private static func seededDate(in monthKey: String) -> Date {
    let parts = monthKey.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 2 else { return Date() }
    var comps = DateComponents()
    comps.year = parts[0]
    comps.month = parts[1]
    comps.day = 5
    comps.hour = 12
    return Calendar.current.date(from: comps) ?? Date()
  }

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
