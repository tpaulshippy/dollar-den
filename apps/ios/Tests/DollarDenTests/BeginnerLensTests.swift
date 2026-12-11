import Foundation
import XCTest

@testable import DollarDen

/// Beginner lens (#26): pure streak/level/goal math, the first-launch
/// mode default, and store integration proving logged income/spending
/// move the REAL wallet balance (and Undo reverses it).
@MainActor
final class BeginnerLensTests: XCTestCase {
  // Fixed UTC calendar: streak/week math must not depend on the runner's
  // timezone or the wall clock. "Today" is Wed 2026-12-09.
  private var cal: Calendar {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(secondsFromGMT: 0)!
    return c
  }

  private func day(_ d: Int, hour: Int = 12) -> Date {
    cal.date(from: DateComponents(year: 2026, month: 12, day: d, hour: hour))!
  }

  private var today: Date { day(9) }

  private func tx(day d: Int, payee: String = "Log", opening: Bool = false) -> BudgetTransaction {
    BudgetTransaction(
      date: day(d), payee: payee, amountCents: 100, cleared: true,
      isOpeningBalance: opening)
  }

  // MARK: - Streak (forgiving: a miss pauses, never resets the count)

  func testStreakCountsConsecutiveRunEndingToday() {
    let streak = BeginnerMath.streak(
      transactions: [tx(day: 7), tx(day: 8), tx(day: 9)], now: today, calendar: cal)
    XCTAssertEqual(streak, BeginnerStreak(count: 3, isPaused: false, hasLogged: true))
  }

  func testStreakPausesAfterMissedDayWithoutResetting() {
    // Logged Dec 6–8, nothing Dec 9 yet: count intact, paused.
    let streak = BeginnerMath.streak(
      transactions: [tx(day: 6), tx(day: 7), tx(day: 8)], now: today, calendar: cal)
    XCTAssertEqual(streak.count, 3)
    XCTAssertTrue(streak.isPaused)
    XCTAssertTrue(streak.hasLogged)
  }

  func testStreakIgnoresDuplicatesOpeningAndTrash() {
    let trashed = BudgetTransaction(
      date: day(9), payee: "Old", amountCents: 100, deletedAt: day(9))
    let streak = BeginnerMath.streak(
      transactions: [
        tx(day: 8), tx(day: 9), tx(day: 9, payee: "Again"), tx(day: 9, opening: true),
        trashed,
      ],
      now: today, calendar: cal)
    XCTAssertEqual(streak.count, 2)  // Dec 8 + 9 only
  }

  func testStreakEmptyIsZeroNotPaused() {
    let streak = BeginnerMath.streak(transactions: [], now: today, calendar: cal)
    XCTAssertEqual(streak, BeginnerStreak(count: 0, isPaused: false, hasLogged: false))
  }

  func testStreakNewLogAfterGapStartsFreshRun() {
    let streak = BeginnerMath.streak(
      transactions: [tx(day: 2), tx(day: 3), tx(day: 9)], now: today, calendar: cal)
    XCTAssertEqual(streak.count, 1)
    XCTAssertFalse(streak.isPaused)
  }

  // MARK: - Levels / goals / recap / pace

  func testLevelsFollowIssueDefinitions() {
    let none = BeginnerMath.levels(
      hasIncome: false, hasGoal: false, underWeeklyPace: false, streakCount: 0)
    XCTAssertEqual(none.map(\.number), [1, 2, 3, 4])
    XCTAssertTrue(none.allSatisfy { !$0.isUnlocked })

    let all = BeginnerMath.levels(
      hasIncome: true, hasGoal: true, underWeeklyPace: true, streakCount: 7)
    XCTAssertTrue(all.allSatisfy(\.isUnlocked))

    let l4boundary = BeginnerMath.levels(
      hasIncome: true, hasGoal: false, underWeeklyPace: false, streakCount: 6)
    XCTAssertTrue(l4boundary[0].isUnlocked)
    XCTAssertFalse(l4boundary[3].isUnlocked)
  }

  func testGoalProgressClampsAndHandlesMissingTarget() {
    XCTAssertEqual(BeginnerMath.goalProgress(savedCents: 30_000, targetCents: 50_000), 0.6, accuracy: 1e-9)
    XCTAssertEqual(BeginnerMath.goalProgress(savedCents: 90_000, targetCents: 50_000), 1, accuracy: 1e-9)
    XCTAssertEqual(BeginnerMath.goalProgress(savedCents: -5_000, targetCents: 50_000), 0, accuracy: 1e-9)
    XCTAssertEqual(BeginnerMath.goalProgress(savedCents: 5_000, targetCents: nil), 0, accuracy: 1e-9)
    XCTAssertEqual(BeginnerMath.goalProgress(savedCents: 5_000, targetCents: 0), 0, accuracy: 1e-9)
  }

  func testPrimaryGoalPrefersFavoriteThenTargeted() {
    let favorite = BeginnerMath.primaryGoal(funds: [
      (name: "Trip", savedCents: 100, targetCents: 1_000, isFavorite: false),
      (name: "Emergency cushion", savedCents: 30_000, targetCents: 50_000, isFavorite: true),
    ])
    XCTAssertEqual(favorite?.name, "Emergency cushion")
    XCTAssertEqual(favorite?.progress ?? -1, 0.6, accuracy: 1e-9)

    let targeted = BeginnerMath.primaryGoal(funds: [
      (name: "Someday", savedCents: 0, targetCents: nil, isFavorite: false),
      (name: "Bike", savedCents: 250, targetCents: 500, isFavorite: false),
    ])
    XCTAssertEqual(targeted?.name, "Bike")

    XCTAssertNil(BeginnerMath.primaryGoal(funds: []))
  }

  func testWeeklyRecapCountsDistinctDaysInWindow() {
    let recap = BeginnerMath.weeklyRecap(
      transactions: [tx(day: 1), tx(day: 3), tx(day: 3), tx(day: 9)],
      plannedCents: 100_000, spentCents: 40_000, now: today, calendar: cal)
    XCTAssertEqual(recap.loggedDays, 2)  // Dec 3 + 9; Dec 1 is outside the 7-day window
    XCTAssertEqual(recap.underPlanCents, 60_000)
  }

  func testUnderWeeklyPaceRequiresAPlan() {
    XCTAssertFalse(BeginnerMath.isUnderWeeklyPace(plannedCents: 0, spentCents: 0))
    XCTAssertTrue(BeginnerMath.isUnderWeeklyPace(plannedCents: 100, spentCents: 99))
    XCTAssertFalse(BeginnerMath.isUnderWeeklyPace(plannedCents: 100, spentCents: 100))
  }

  func testDaysLeftAndPerDay() {
    XCTAssertEqual(BeginnerMath.daysLeft(monthKey: "2026-12", now: today, calendar: cal), 23)
    XCTAssertEqual(BeginnerMath.daysLeft(monthKey: "2027-01", now: today, calendar: cal), 31)
    XCTAssertEqual(BeginnerMath.daysLeft(monthKey: "2026-11", now: today, calendar: cal), 1)
    XCTAssertEqual(BeginnerMath.perDayCents(totalCents: 2_300, daysLeft: 23), 100)
    XCTAssertEqual(BeginnerMath.perDayCents(totalCents: -500, daysLeft: 23), 0)
    XCTAssertEqual(BeginnerMath.perDayCents(totalCents: 500, daysLeft: 0), 0)
  }

  func testIncomeClassification() {
    let incomeCat = UUID()
    let manual = BudgetTransaction(
      payee: "Employer", categoryID: incomeCat, amountCents: 500)
    let imported = BudgetTransaction(payee: "Employer", amountCents: -500)
    let spend = BudgetTransaction(payee: "Store", amountCents: 500)
    let transferIn = BudgetTransaction(
      payee: "Move", amountCents: -500, transferID: UUID())
    XCTAssertTrue(BeginnerMath.isIncomeTransaction(manual, incomeCategoryIDs: [incomeCat]))
    XCTAssertTrue(BeginnerMath.isIncomeTransaction(imported, incomeCategoryIDs: [incomeCat]))
    XCTAssertFalse(BeginnerMath.isIncomeTransaction(spend, incomeCategoryIDs: [incomeCat]))
    XCTAssertFalse(BeginnerMath.isIncomeTransaction(transferIn, incomeCategoryIDs: [incomeCat]))
  }

  // MARK: - Beginner-mode default

  func testBeginnerModeResolveFreshInstallDefaultsOn() {
    XCTAssertTrue(
      BeginnerMode.resolve(stored: nil, initialized: false, hasAccounts: false, hasHistory: false))
  }

  func testBeginnerModeResolveExistingHouseholdStaysFullApp() {
    XCTAssertFalse(
      BeginnerMode.resolve(stored: nil, initialized: false, hasAccounts: true, hasHistory: false))
    XCTAssertFalse(
      BeginnerMode.resolve(stored: nil, initialized: false, hasAccounts: false, hasHistory: true))
  }

  func testBeginnerModeResolveInitializedFlagWins() {
    // Graduated: stored false wins even though the install looks fresh.
    XCTAssertFalse(
      BeginnerMode.resolve(stored: false, initialized: true, hasAccounts: false, hasHistory: false))
    XCTAssertTrue(
      BeginnerMode.resolve(stored: true, initialized: true, hasAccounts: true, hasHistory: true))
  }

  // MARK: - Onboarding Q0 needs routing

  func testBeginnerOnboardingNeedsEmptySetStaysBeginner() {
    XCTAssertFalse(BeginnerOnboardingNeed.needsFullVersion([]))
  }

  func testBeginnerOnboardingNeedsAnySingleCaseRoutesToFullVersion() {
    for need in BeginnerOnboardingNeed.allCases {
      XCTAssertTrue(BeginnerOnboardingNeed.needsFullVersion([need]), "\(need) should route to full version")
    }
  }

  func testBeginnerOnboardingNeedsTwoCasesRouteToFullVersion() {
    XCTAssertTrue(BeginnerOnboardingNeed.needsFullVersion([.creditCardSpending, .debtPayoff]))
  }

  func testBeginnerOnboardingNeedsChecklistIsComplete() {
    XCTAssertEqual(BeginnerOnboardingNeed.allCases.count, 5)
    let titles = BeginnerOnboardingNeed.allCases.map(\.title)
    XCTAssertEqual(Set(titles).count, titles.count)
    XCTAssertTrue(titles.allSatisfy { !$0.isEmpty })
    // Semantic pins: the capability each case names must stay attached
    // to the case that routes on it.
    XCTAssertTrue(
      BeginnerOnboardingNeed.creditCardSpending.title.contains("credit card"))
    XCTAssertTrue(
      BeginnerOnboardingNeed.recordTransfers.title.contains("transfers"))
    XCTAssertTrue(
      BeginnerOnboardingNeed.importActivity.title.contains("transactions"))
    XCTAssertTrue(
      BeginnerOnboardingNeed.paycheckPlanning.title.contains("paychecks"))
    XCTAssertTrue(BeginnerOnboardingNeed.debtPayoff.title.contains("paying back"))
  }

  // MARK: - Store integration

  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private struct Snap: Codable {
    var month: BudgetMonth
    var transactions: [BudgetTransaction]
  }

  private func seedStore(dir: URL) async throws -> (BudgetStore, OutboxStore) {
    try JSONEncoder().encode(
      Snap(month: BudgetMonth(monthKey: "2026-12"), transactions: [])
    ).write(to: dir.appendingPathComponent("budget-2026-12.json"), options: .atomic)
    let outbox = OutboxStore(directory: dir)
    return (await BudgetStore(monthKey: "2026-12", directory: dir, outbox: outbox), outbox)
  }

  /// Hero truth: income LINKED to a wallet must raise its derived
  /// balance (the #26 fix), spending must lower it, and the 10-second
  /// Undo (single-row expunge) must reverse the spend — not merely hide it.
  func testWalletBalanceReflectsLoggedIncomeAndSpendingWithUndo() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir)

    let walletOpt = await store.addAccount(
      kind: .cash, nickname: "Cash", startingBalance: 10_000)
    let wallet = try XCTUnwrap(walletOpt)
    let incomeCatOpt = await store.ensureIncomeCategory(named: "Paycheck")
    let incomeCat = try XCTUnwrap(incomeCatOpt)

    let income = BudgetTransaction(
      date: day(9), payee: "Employer", categoryID: incomeCat, amountCents: 5_000,
      cleared: true, accountID: wallet)
    await store.addTransaction(income)
    XCTAssertEqual(store.currentBalance(accountID: wallet), 15_000)

    let spend = BudgetTransaction(
      date: day(9), payee: "Groceries", amountCents: 2_000, cleared: true,
      accountID: wallet)
    await store.addTransaction(spend)
    XCTAssertEqual(store.currentBalance(accountID: wallet), 13_000)

    await store.expungeTransaction(id: spend.id)
    XCTAssertEqual(store.currentBalance(accountID: wallet), 15_000)
    let remainingIDs = await store.transactions.map(\.id)
    XCTAssertFalse(remainingIDs.contains(spend.id))
    XCTAssertTrue(remainingIDs.contains(income.id))

    // Expunge refuses system rows: the opening marker can never be undone away.
    let openingIDOpt = (await store.transactions).first(where: { $0.isOpeningBalance })?.id
    let openingID = try XCTUnwrap(openingIDOpt)
    await store.expungeTransaction(id: openingID)
    let afterRefusal = await store.transactions
    XCTAssertTrue(afterRefusal.contains(where: { $0.id == openingID }))
  }

  func testGoalFundProgressFromStore() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir)

    let groupOpt = await store.addGroup(name: "Goals")
    let group = try XCTUnwrap(groupOpt)
    let catOpt = await store.addCategory(
      groupID: group, name: "Emergency cushion", planned: 30_000)
    let cat = try XCTUnwrap(catOpt)
    await store.setFundState(categoryID: cat, isFund: true, targetAmount: 50_000)

    let funds = await store.liveFunds
    XCTAssertEqual(funds.count, 1)
    let saved = await store.fundBalance(categoryID: cat)
    let goal = BeginnerMath.primaryGoal(funds: funds.map {
      (
        name: $0.category.name, savedCents: saved ?? 0,
        targetCents: $0.state.targetAmount, isFavorite: $0.state.isFavorite
      )
    })
    XCTAssertEqual(goal?.savedCents, 30_000)
    XCTAssertEqual(goal?.progress ?? -1, 0.6, accuracy: 1e-9)
  }

  // MARK: - Oracle-review regressions (#28)

  /// Split parents are slice-aware in derived balances: income slices
  /// credit, expense slices debit (parent category is forced nil).
  func testSplitBalanceCreditsIncomeSlicesOnly() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir)

    let walletOpt = await store.addAccount(
      kind: .banking, nickname: "Checking", startingBalance: 0)
    let wallet = try XCTUnwrap(walletOpt)
    let incomeCatOpt = await store.ensureIncomeCategory(named: "Paycheck")
    let incomeCat = try XCTUnwrap(incomeCatOpt)
    let groupOpt = await store.addGroup(name: "Food")
    let group = try XCTUnwrap(groupOpt)
    let foodOpt = await store.addCategory(groupID: group, name: "Groceries")
    let food = try XCTUnwrap(foodOpt)

    await store.addTransaction(BudgetTransaction(
      date: day(9), payee: "Mixed", amountCents: 10_000, cleared: true,
      accountID: wallet,
      splits: [
        TransactionSplit(categoryID: incomeCat, amountCents: 6_000),
        TransactionSplit(categoryID: food, amountCents: 4_000),
      ]))
    XCTAssertEqual(store.currentBalance(accountID: wallet), 2_000)
  }

  /// Expunging a split parent credits only the nil-category children to
  /// the ledger — categorized children stay folded in category spent,
  /// so the summary total is invariant (no double-count).
  func testExpungeSplitCreditsOnlyUncategorizedChildren() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir)

    let groupOpt = await store.addGroup(name: "Food")
    let group = try XCTUnwrap(groupOpt)
    let foodOpt = await store.addCategory(groupID: group, name: "Groceries")
    let food = try XCTUnwrap(foodOpt)

    let parent = BudgetTransaction(
      date: day(9), payee: "Market", amountCents: 10_000, cleared: true,
      splits: [
        TransactionSplit(categoryID: food, amountCents: 6_000),
        TransactionSplit(categoryID: nil, amountCents: 4_000),
      ])
    await store.addTransaction(parent)
    let before =
      EnvelopeMath.totalSpentIncludingUnassigned(store.month, transactions: store.transactions)
      + store.expungedUnassignedCents
    XCTAssertEqual(before, 10_000)

    await store.expungeTransaction(id: parent.id)
    XCTAssertEqual(store.expungedUnassignedCents, 4_000)
    let after =
      EnvelopeMath.totalSpentIncludingUnassigned(store.month, transactions: store.transactions)
      + store.expungedUnassignedCents
    XCTAssertEqual(after, 10_000)
  }

  /// Beginner spending must not inherit a payee's income-category
  /// default (which would credit the wallet for a spend).
  func testBeginnerSpendSkipsPayeeCategoryFill() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir)

    let incomeCatOpt = await store.ensureIncomeCategory(named: "Paycheck")
    let incomeCat = try XCTUnwrap(incomeCatOpt)
    await store.addTransaction(BudgetTransaction(
      date: day(8), payee: "Employer", categoryID: incomeCat,
      amountCents: 100_000, cleared: true))
    let payeeOpt = store.matchPayee(raw: "Employer")
    let payee = try XCTUnwrap(payeeOpt)
    await store.setPayeeDefaultCategory(id: payee.id, categoryID: incomeCat)

    // Default fill (full-app behavior): category is inherited.
    let filled = BudgetTransaction(
      date: day(9), payee: "Employer", amountCents: 500, cleared: true)
    await store.addTransaction(filled)
    let filledRow = store.transactions.first(where: { $0.id == filled.id })
    XCTAssertEqual(filledRow?.categoryID, incomeCat)

    // Beginner opt-out wins: the row saves exactly as picked.
    let picked = BudgetTransaction(
      date: day(9), payee: "Employer", amountCents: 500, cleared: true)
    await store.addTransaction(picked, fillCategoryFromPayee: false)
    let pickedRow = store.transactions.first(where: { $0.id == picked.id })
    XCTAssertNotNil(pickedRow)
    XCTAssertNil(pickedRow?.categoryID)
  }

  /// Structure surgery must not silently reclassify historical income:
  /// once an income category carries transactions, deleting it,
  /// renaming its group away, or moving it (or an expense category
  /// into Income) is refused. Expense categories stay free.
  func testIncomeBoundaryStructureGuards() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir)

    let incomeCatOpt = await store.ensureIncomeCategory(named: "Paycheck")
    let incomeCat = try XCTUnwrap(incomeCatOpt)
    let incomeGroup = try XCTUnwrap(
      store.month.groups.first(where: { $0.isIncomeGroup })?.id)
    let foodGroupOpt = await store.addGroup(name: "Food")
    let foodGroup = try XCTUnwrap(foodGroupOpt)
    let foodOpt = await store.addCategory(groupID: foodGroup, name: "Groceries")
    let food = try XCTUnwrap(foodOpt)

    await store.addTransaction(BudgetTransaction(
      date: day(9), payee: "Employer", categoryID: incomeCat,
      amountCents: 100_000, cleared: true))
    await store.addTransaction(BudgetTransaction(
      date: day(9), payee: "Store", categoryID: food, amountCents: 500, cleared: true))

    // Delete income category: refused, category survives.
    let deletedIncome = store.deleteCategory(id: incomeCat)
    XCTAssertNil(deletedIncome)
    XCTAssertTrue(store.month.groups.contains { $0.categories.contains { $0.id == incomeCat } })

    // Rename income group away: refused.
    store.renameGroup(id: incomeGroup, name: "Pay")
    XCTAssertTrue(
      store.month.groups.first(where: { $0.id == incomeGroup })?.isIncomeGroup == true)

    // Move income category into an expense group: refused.
    store.moveCategory(id: incomeCat, toGroup: foodGroup, at: 0)
    XCTAssertTrue(
      store.month.groups.first(where: { $0.isIncomeGroup })?.categories
        .contains { $0.id == incomeCat } == true)

    // Move a transacted expense category into Income: refused.
    let foodGroupID = foodGroup
    store.moveCategory(id: food, toGroup: incomeGroup, at: 0)
    XCTAssertTrue(
      store.month.groups.first(where: { $0.id == foodGroupID })?.categories
        .contains { $0.id == food } == true)

    // Deleting a transacted EXPENSE category remains allowed.
    let deletedFood = store.deleteCategory(id: food)
    XCTAssertNotNil(deletedFood)
  }

  /// Beginner history delete (same expunge path as Undo): deleting a
  /// logged income or spending row reverses the derived wallet balance
  /// exactly; categorized spend stays in the historical category total
  /// (permanent-delete semantics app-wide), uncategorized spend moves
  /// to the expunge ledger so summary totals are invariant.
  func testBeginnerDeleteReversesWalletForIncomeAndSpending() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir)

    let walletOpt = await store.addAccount(
      kind: .cash, nickname: "Cash", startingBalance: 10_000)
    let wallet = try XCTUnwrap(walletOpt)
    let incomeCatOpt = await store.ensureIncomeCategory(named: "Paycheck")
    let incomeCat = try XCTUnwrap(incomeCatOpt)
    let groupOpt = await store.addGroup(name: "Food")
    let group = try XCTUnwrap(groupOpt)
    let foodOpt = await store.addCategory(groupID: group, name: "Groceries")
    let food = try XCTUnwrap(foodOpt)

    // Mistyped income: delete it, wallet returns to the starting balance.
    let income = BudgetTransaction(
      date: day(9), payee: "Employer", categoryID: incomeCat, amountCents: 5_000,
      cleared: true, accountID: wallet)
    await store.addTransaction(income)
    XCTAssertEqual(store.currentBalance(accountID: wallet), 15_000)
    await store.expungeTransaction(id: income.id)
    XCTAssertEqual(store.currentBalance(accountID: wallet), 10_000)
    XCTAssertFalse(store.transactions.contains { $0.id == income.id })

    // Mistyped categorized spend: wallet reverses, category spent stays
    // historical (matches permanent-delete semantics everywhere).
    let spend = BudgetTransaction(
      date: day(9), payee: "Store", categoryID: food, amountCents: 3_000,
      cleared: true, accountID: wallet)
    await store.addTransaction(spend)
    XCTAssertEqual(store.currentBalance(accountID: wallet), 7_000)
    await store.expungeTransaction(id: spend.id)
    XCTAssertEqual(store.currentBalance(accountID: wallet), 10_000)
    let foodSpent = store.month.groups.flatMap(\.categories)
      .first(where: { $0.id == food })?.spent
    XCTAssertEqual(foodSpent, 3_000)
    XCTAssertEqual(store.expungedUnassignedCents, 0)
  }

  /// Wallet removal (beginner wallets card): only a $0 wallet deletes —
  /// it tombstones (leaves `openAccounts`, drops out of the hero sum),
  /// while a wallet still holding money refuses and stays open. This is
  /// the store contract behind the non-default-wallet trash button.
  func testWalletDeleteOnlyAtZeroBalance() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir)

    let emptyOpt = await store.addAccount(
      kind: .cash, nickname: "Cash", startingBalance: 0)
    let empty = try XCTUnwrap(emptyOpt)
    let fundedOpt = await store.addAccount(
      kind: .banking, subtype: .checking, nickname: "Checking", startingBalance: 5_000)
    let funded = try XCTUnwrap(fundedOpt)

    // Funded wallet refuses (returns false, remains open).
    XCTAssertFalse(store.deleteAccount(id: funded))
    XCTAssertTrue(store.openAccounts.contains { $0.id == funded })

    // $0 wallet deletes and leaves the open set + hero sum.
    XCTAssertTrue(store.deleteAccount(id: empty))
    XCTAssertFalse(store.openAccounts.contains { $0.id == empty })
    XCTAssertNil(store.account(id: empty))
    let hero = store.openAccounts.reduce(0) {
      $0 + (store.currentBalance(accountID: $1.id) ?? 0)
    }
    XCTAssertEqual(hero, 5_000)

    // Deleting twice is a no-op refusal, not a crash.
    XCTAssertFalse(store.deleteAccount(id: empty))
  }
}
