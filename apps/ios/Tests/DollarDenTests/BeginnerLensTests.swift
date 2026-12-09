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
}
