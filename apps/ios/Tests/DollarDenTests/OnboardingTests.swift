import Foundation
import XCTest

@testable import DollarDen

/// Lane A trust-onboarding: scoped seen-flag, one-tap fund-your-first-envelope,
/// reversible sample household. View copy lives in `TodayView`/`SettingsView`;
/// this pins the `Onboarding` state machine (UserDefaults + store APIs only —
/// no Budget math, rules, import, reflect, or debt logic beyond reading
/// `EnvelopeMath` totals the way neighbouring suites do).
@MainActor
final class OnboardingTests: XCTestCase {
  /// Scoped UserDefaults snapshot taken before each test (every key under
  /// the onboarding bases, for whatever household/month scopes existed),
  /// restored afterwards so the suites never leak state into the app's
  /// real defaults. `resetForTesting()` clears scoped variants by prefix
  /// scan, including keys for the fresh temp-dir scopes used below.
  private var savedDefaults: [String: Any] = [:]

  private var onboardingBases: [String] {
    [
      Onboarding.seenKey, Onboarding.sampleGroupsKey,
      Onboarding.sampleTransactionsKey, Onboarding.sampleCategoriesKey,
      Onboarding.sampleSeededMonthKey, Onboarding.samplePreIncomeKey,
    ]
  }

  override func setUp() {
    super.setUp()
    savedDefaults = UserDefaults.standard.dictionaryRepresentation().filter { key, _ in
      onboardingBases.contains(where: { key == $0 || key.hasPrefix("\($0).") })
    }
    Onboarding.resetForTesting()
  }

  override func tearDown() {
    Onboarding.resetForTesting()
    for (key, value) in savedDefaults {
      UserDefaults.standard.set(value, forKey: key)
    }
    savedDefaults = [:]
    super.tearDown()
  }

  /// FundsTests idiom: fresh temp household directory per test (the caller
  /// `defer`-removes `dir`), returning the outbox so pending-change counts
  /// can be asserted. Passing `directory`/`outbox` reopens another month
  /// of the SAME household (cross-month cases share one outbox, mirroring
  /// `MonthStore`).
  private func makeStore(
    monthKey: String = "2026-12", directory: URL? = nil, outbox: OutboxStore? = nil
  ) throws -> (store: BudgetStore, outbox: OutboxStore, dir: URL) {
    let dir =
      directory
      ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    if directory == nil {
      try FileManager.default.createDirectory(
        at: dir, withIntermediateDirectories: true)
    }
    let resolvedOutbox = outbox ?? OutboxStore(directory: dir)
    let store = BudgetStore(monthKey: monthKey, directory: dir, outbox: resolvedOutbox)
    return (store, resolvedOutbox, dir)
  }

  private func gregorianDay(_ year: Int, _ month: Int, _ day: Int) -> Date {
    let cal = Calendar(identifier: .gregorian)
    return cal.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
  }

  private func category(
    named name: String, in store: BudgetStore
  ) -> BudgetCategory? {
    store.month.groups.flatMap(\.categories).first(where: { $0.name == name })
  }

  // MARK: - Seen flag scoping

  func testSeenFlagStartsFalseAndSticksPerHousehold() throws {
    let (storeA, _, dirA) = try makeStore()
    defer { try? FileManager.default.removeItem(at: dirA) }
    let (storeB, _, dirB) = try makeStore()
    defer { try? FileManager.default.removeItem(at: dirB) }
    XCTAssertFalse(Onboarding.hasSeen(for: storeA))
    Onboarding.markSeen(for: storeA)
    XCTAssertTrue(Onboarding.hasSeen(for: storeA))
    // A different household directory on the same device is NOT seen.
    XCTAssertFalse(Onboarding.hasSeen(for: storeB))
    // Seen is household-scoped, not month-bound: another month of the same
    // household inherits the dismissal.
    let (janA, _, _) = try makeStore(monthKey: "2027-01", directory: dirA)
    XCTAssertTrue(Onboarding.hasSeen(for: janA))
  }

  // MARK: - Newness predicate

  func testIsNewHouseholdTrueForFreshAndTrashedOnlyRegister() throws {
    let (store, _, dir) = try makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    XCTAssertTrue(Onboarding.isNewHousehold(for: store))
    // Alive transaction -> not new; trashed-only register -> new again.
    let tx = BudgetTransaction(
      date: gregorianDay(2026, 12, 3), payee: "Old", amountCents: 500)
    store.addTransaction(tx)
    XCTAssertFalse(Onboarding.isNewHousehold(for: store))
    store.trashTransaction(id: tx.id)
    XCTAssertTrue(Onboarding.isNewHousehold(for: store))
  }

  func testIsNewHouseholdFalseOnceFunded() throws {
    let (store, _, dir) = try makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    Onboarding.fundFirstEnvelope(store: store)
    XCTAssertFalse(Onboarding.isNewHousehold(for: store))
  }

  // MARK: - Fund first envelope

  func testFundFirstEnvelopeCreatesStarterPlan() throws {
    let (store, _, dir) = try makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    Onboarding.fundFirstEnvelope(store: store)
    XCTAssertEqual(store.month.plannedIncome, 300_000)
    let essentials = store.month.groups.first(where: { $0.name == "Essentials" })
    XCTAssertNotNil(essentials)
    XCTAssertEqual(
      essentials?.categories.first(where: { $0.name == "Groceries" })?.planned,
      40_000)
    XCTAssertTrue(Onboarding.hasSeen(for: store))
  }

  func testFundFirstEnvelopeIsIdempotentAndPreservesExisting() throws {
    let (store, _, dir) = try makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    store.setPlannedIncome(500_000)
    Onboarding.fundFirstEnvelope(store: store)
    Onboarding.fundFirstEnvelope(store: store)
    // Existing income is never overwritten; the starter group lands once.
    XCTAssertEqual(store.month.plannedIncome, 500_000)
    XCTAssertEqual(
      store.month.groups.filter({ $0.name == "Essentials" }).count, 1)
    XCTAssertEqual(
      store.month.groups.flatMap(\.categories)
        .filter({ $0.name == "Groceries" }).count, 1)
  }

  func testFundFirstEnvelopeCompletesPartialSetup() throws {
    let (store, _, dir) = try makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    // Partial setup: an existing group with its own category, income set.
    let home = store.addGroup(name: "Home")
    XCTAssertNotNil(home)
    store.addCategory(groupID: home!, name: "Rent", planned: 90_000)
    // Groceries is absent, so it lands in the FIRST group (not a new
    // duplicate Essentials group).
    Onboarding.fundFirstEnvelope(store: store)
    XCTAssertEqual(store.month.groups.count, 1)
    XCTAssertEqual(
      category(named: "Groceries", in: store)?.planned, 40_000)
    XCTAssertEqual(
      store.month.groups.first(where: { $0.id == home! })?
        .categories.map(\.name), ["Rent", "Groceries"])
    // Income was 0 here, so the starter income lands.
    XCTAssertEqual(store.month.plannedIncome, 300_000)
  }

  func testFundFirstEnvelopeFindsExistingGroceriesAnywhere() throws {
    let (store, _, dir) = try makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    let anywhere = store.addGroup(name: "Anywhere")
    store.addCategory(groupID: anywhere!, name: "Groceries", planned: 12_345)
    Onboarding.fundFirstEnvelope(store: store)
    // Kept as-is wherever it lives — no second Groceries, planned untouched.
    XCTAssertEqual(store.month.groups.count, 1)
    XCTAssertEqual(
      store.month.groups.flatMap(\.categories)
        .filter({ $0.name == "Groceries" }).map(\.planned), [12_345])
  }

  // MARK: - Sample load / discard (ledger case)

  func testSampleLoadsAndDiscardsCleanly() throws {
    let (store, _, dir) = try makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    XCTAssertFalse(Onboarding.hasSample(for: store))
    Onboarding.loadSample(store: store)
    XCTAssertTrue(Onboarding.hasSample(for: store))
    XCTAssertEqual(store.month.groups.count, 2)
    XCTAssertTrue(
      store.month.groups.allSatisfy({ $0.name.hasPrefix("Sample · ") }))
    XCTAssertEqual(store.month.plannedIncome, Onboarding.samplePreviewIncome)
    // Second load is a no-op (no duplicate groups).
    Onboarding.loadSample(store: store)
    XCTAssertEqual(store.month.groups.count, 2)
    // Discard removes seeded groups and trashes seeded transactions,
    // rolling the load-set income back to the pre-sample 0 — and keeps
    // the seen-flag (no nag-back).
    Onboarding.discardSample(store: store)
    XCTAssertFalse(Onboarding.hasSample(for: store))
    XCTAssertTrue(store.month.groups.isEmpty)
    XCTAssertTrue(store.transactions.allSatisfy({ $0.deletedAt != nil }))
    XCTAssertEqual(store.month.plannedIncome, 0)
    XCTAssertTrue(Onboarding.hasSeen(for: store))
  }

  func testSeededTransactionAliveBeforeDiscardAndDatedInMonth() throws {
    let (store, _, dir) = try makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    Onboarding.loadSample(store: store)
    let seeded = store.transactions.first(where: { $0.payee == "Whole Foods" })
    XCTAssertNotNil(seeded)
    XCTAssertEqual(seeded?.deletedAt, nil)
    XCTAssertEqual(seeded?.amountCents, 8_642)
    XCTAssertEqual(seeded?.note, "Sample — discard anytime")
    // Seeded date is clamped inside the store's month (2026-12).
    let comps = Calendar.current.dateComponents(
      [.year, .month], from: seeded!.date)
    XCTAssertEqual(comps.year, 2026)
    XCTAssertEqual(comps.month, 12)
    // Its category is the seeded Groceries, whose spent folded the amount.
    let groceries = category(named: "Groceries", in: store)
    XCTAssertEqual(seeded?.categoryID, groceries?.id)
    XCTAssertEqual(groceries?.planned, 60_000)
    XCTAssertEqual(groceries?.spent, 8_642)
    XCTAssertEqual(
      category(named: "Rent", in: store)?.spent, 0)
  }

  func testDiscardRollsBackOnlyIncomeTheLoadSet() throws {
    let (store, _, dir) = try makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    Onboarding.loadSample(store: store)
    XCTAssertEqual(store.month.plannedIncome, 320_000)
    Onboarding.discardSample(store: store)
    XCTAssertEqual(store.month.plannedIncome, 0)
  }

  func testDiscardPreservesUserEditedIncomeAfterLoad() throws {
    let (store, _, dir) = try makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    Onboarding.loadSample(store: store)
    store.setPlannedIncome(999_000)
    Onboarding.discardSample(store: store)
    // User-edited income is never clobbered by the rollback.
    XCTAssertEqual(store.month.plannedIncome, 999_000)
  }

  func testDiscardLeavesPreExistingIncomeAlone() throws {
    let (store, _, dir) = try makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    store.setPlannedIncome(500_000)
    Onboarding.loadSample(store: store)
    // The load did not set income (non-zero), so discard must not touch it.
    XCTAssertEqual(store.month.plannedIncome, 500_000)
    Onboarding.discardSample(store: store)
    XCTAssertEqual(store.month.plannedIncome, 500_000)
  }

  func testUserTransactionInSeededCategorySurvivesAsUnassigned() throws {
    let (store, _, dir) = try makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    Onboarding.loadSample(store: store)
    let groceriesID = try XCTUnwrap(category(named: "Groceries", in: store)?.id)
    let userTx = BudgetTransaction(
      date: gregorianDay(2026, 12, 10), payee: "Corner Market",
      categoryID: groceriesID, amountCents: 1_234)
    store.addTransaction(userTx)
    Onboarding.discardSample(store: store)
    let surviving = store.transactions.first(where: { $0.id == userTx.id })
    XCTAssertNotNil(surviving)
    XCTAssertEqual(surviving?.deletedAt, nil)
    XCTAssertEqual(surviving?.categoryID, nil as UUID?)
    // Spend is still counted — now as unassigned (seeded tx is trashed and
    // its group is gone, so exactly the user's 1_234 remains visible).
    XCTAssertEqual(
      EnvelopeMath.totalSpentIncludingUnassigned(
        store.month, transactions: store.transactions),
      1_234)
  }

  func testUserCategoryInsideSeededGroupIsRescued() throws {
    let (store, _, dir) = try makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    Onboarding.loadSample(store: store)
    let foodGroupID = try XCTUnwrap(
      store.month.groups.first(where: { $0.name == "Sample · Food" })?.id)
    let petID = try XCTUnwrap(
      store.addCategory(groupID: foodGroupID, name: "Pet supplies", planned: 7_000))
    let userTx = BudgetTransaction(
      date: gregorianDay(2026, 12, 11), payee: "Pet store",
      categoryID: petID, amountCents: 2_000)
    store.addTransaction(userTx)
    Onboarding.discardSample(store: store)
    // No non-seeded group existed, so the rescue created "Essentials" and
    // the user category + its transaction ride along intact.
    let rescuedGroup = store.month.groups.first(where: {
      $0.categories.contains(where: { $0.id == petID })
    })
    XCTAssertNotNil(rescuedGroup)
    XCTAssertEqual(rescuedGroup?.name, "Essentials")
    XCTAssertEqual(rescuedGroup?.categories.first(where: { $0.id == petID })?.spent, 2_000)
    let surviving = store.transactions.first(where: { $0.id == userTx.id })
    XCTAssertEqual(surviving?.deletedAt, nil)
    XCTAssertEqual(surviving?.categoryID, petID)
    XCTAssertTrue(
      store.month.groups.allSatisfy({ !$0.name.hasPrefix("Sample · ") }))
  }

  func testDiscardLeavesUserContentAlone() throws {
    let (store, _, dir) = try makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    Onboarding.loadSample(store: store)
    // User adds their own envelope alongside the sample.
    let ownGroup = store.addGroup(name: "Essentials")
    XCTAssertNotNil(ownGroup)
    Onboarding.discardSample(store: store)
    XCTAssertEqual(store.month.groups.map(\.name), ["Essentials"])
  }

  func testPreviewMatchesSeedExactly() throws {
    let (store, _, dir) = try makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    Onboarding.loadSample(store: store)
    // Rows: same names, planned AND spent as the seeded categories.
    let seededByName = Dictionary(
      uniqueKeysWithValues: store.month.groups.flatMap(\.categories)
        .map { ($0.name, $0) })
    XCTAssertEqual(
      Onboarding.samplePreviewRows.map(\.name).sorted(),
      seededByName.keys.sorted())
    for row in Onboarding.samplePreviewRows {
      XCTAssertEqual(seededByName[row.name]?.planned, row.planned, row.name)
      XCTAssertEqual(seededByName[row.name]?.spent, row.spent, row.name)
    }
    // Transactions: same payees/amounts as the seeded (alive) transactions.
    let seededTransactions = store.transactions
      .filter({ $0.deletedAt == nil })
      .map { "\($0.payee)|\($0.amountCents)" }
      .sorted()
    XCTAssertEqual(
      Onboarding.samplePreviewTransactions.map { "\($0.payee)|\($0.amount)" },
      seededTransactions)
    XCTAssertEqual(store.month.plannedIncome, Onboarding.samplePreviewIncome)
  }

  func testLoadAndDiscardEnqueueOutboxChanges() throws {
    let (store, outbox, dir) = try makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    Onboarding.loadSample(store: store)
    XCTAssertGreaterThan(outbox.pending.count, 0)
    let pendingAfterLoad = outbox.pending.count
    Onboarding.discardSample(store: store)
    // Discard is ordinary store writes (trash/delete/income), so it
    // enqueues removal changes too — nothing is purged locally.
    XCTAssertGreaterThan(outbox.pending.count, pendingAfterLoad)
  }

  // MARK: - Cross-month scoping

  func testDiscardFromAnotherMonthLeavesSeededMonthIntact() throws {
    let (dec, decOutbox, dir) = try makeStore(monthKey: "2026-12")
    defer { try? FileManager.default.removeItem(at: dir) }
    Onboarding.loadSample(store: dec)
    XCTAssertTrue(Onboarding.hasSample(for: dec))
    // January of the SAME household: no sample of its own, and discarding
    // from here must not touch December's groups, income, or ledger.
    let (jan, _, _) = try makeStore(
      monthKey: "2027-01", directory: dir, outbox: decOutbox)
    XCTAssertFalse(Onboarding.hasSample(for: jan))
    Onboarding.discardSample(store: jan)
    XCTAssertTrue(jan.month.groups.isEmpty)
    XCTAssertEqual(dec.month.groups.count, 2)
    XCTAssertTrue(Onboarding.hasSample(for: dec))
    XCTAssertEqual(dec.month.plannedIncome, 320_000)
    XCTAssertTrue(
      dec.transactions.allSatisfy({ $0.deletedAt == nil }))
    // December can still discard its own sample afterwards.
    Onboarding.discardSample(store: dec)
    XCTAssertFalse(Onboarding.hasSample(for: dec))
    XCTAssertTrue(dec.month.groups.isEmpty)
  }

  // MARK: - Closed-month guard

  func testClosedStoreFundAndLoadAreNoOps() throws {
    let (store, _, dir) = try makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    store.setClosedFlag(true)
    Onboarding.fundFirstEnvelope(store: store)
    Onboarding.loadSample(store: store)
    XCTAssertEqual(store.month.plannedIncome, 0)
    XCTAssertTrue(store.month.groups.isEmpty)
    XCTAssertTrue(store.transactions.isEmpty)
    XCTAssertFalse(Onboarding.hasSeen(for: store))
    XCTAssertFalse(Onboarding.hasSample(for: store))
  }

  func testClosedStoreDiscardIsNoOpAndLedgerUntouched() throws {
    let (store, _, dir) = try makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    Onboarding.loadSample(store: store)
    store.setClosedFlag(true)
    Onboarding.discardSample(store: store)
    // Nothing moved: groups, alive seeded tx, load-set income, ledger.
    XCTAssertEqual(store.month.groups.count, 2)
    XCTAssertTrue(store.transactions.allSatisfy({ $0.deletedAt == nil }))
    XCTAssertEqual(store.month.plannedIncome, 320_000)
    XCTAssertTrue(Onboarding.hasSample(for: store))
    // Reopen and the very same discard now works — proof the closed-month
    // attempt left the ledger intact rather than clearing it.
    store.setClosedFlag(false)
    Onboarding.discardSample(store: store)
    XCTAssertFalse(Onboarding.hasSample(for: store))
    XCTAssertTrue(store.month.groups.isEmpty)
    XCTAssertEqual(store.month.plannedIncome, 0)
  }

  // MARK: - Peer recognition (no local ledger)

  func testPeerSampleRecognisedAndDiscardedWithoutLedger() throws {
    let (store, _, dir) = try makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    // Hand-seed exactly what a synced peer would hold: prefix groups, a
    // note-stamped seeded tx (`sampleNote` literal pinned here), plus user
    // content mixed in. No `loadSample`, so no ledger exists for this scope.
    let housing = try XCTUnwrap(store.addGroup(name: "Sample · Housing"))
    _ = store.addCategory(groupID: housing, name: "Rent", planned: 140_000)
    let food = try XCTUnwrap(store.addGroup(name: "Sample · Food"))
    let groceries = try XCTUnwrap(
      store.addCategory(groupID: food, name: "Groceries", planned: 60_000))
    let seededTx = BudgetTransaction(
      date: gregorianDay(2026, 12, 5), payee: "Whole Foods",
      categoryID: groceries, amountCents: 8_642,
      note: "Sample — discard anytime")
    store.addTransaction(seededTx)
    let userTx = BudgetTransaction(
      date: gregorianDay(2026, 12, 6), payee: "Mine",
      categoryID: groceries, amountCents: 1_000)
    store.addTransaction(userTx)
    XCTAssertNil(
      UserDefaults.standard.object(
        forKey: Onboarding.scopedSampleGroupsKey(for: store)))
    XCTAssertTrue(Onboarding.hasSample(for: store))
    Onboarding.discardSample(store: store)
    XCTAssertFalse(Onboarding.hasSample(for: store))
    XCTAssertTrue(store.month.groups.isEmpty)
    // Note-stamped tx trashed; the user's tx in the same seeded category
    // survives as unassigned.
    XCTAssertNotNil(
      store.transactions.first(where: { $0.id == seededTx.id })?.deletedAt)
    let surviving = store.transactions.first(where: { $0.id == userTx.id })
    XCTAssertEqual(surviving?.deletedAt, nil)
    XCTAssertEqual(surviving?.categoryID, nil as UUID?)
  }
}
