import Foundation
import XCTest

@testable import DollarDen

/// Plan 03 validation: safe-to-spend math, heatmap helpers, recency order,
/// upcoming bills, widget snapshot parity (widget == hero numbers),
/// quick-add inbox, and the Today deep-link one-shot.
@MainActor
final class TodayHeroTests: XCTestCase {
  private var calendar: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    return calendar
  }

  private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
    calendar.date(from: DateComponents(year: year, month: month, day: day))!
  }

  private func monthWith(categories: [(name: String, planned: Int, spent: Int)]) -> BudgetMonth {
    var month = BudgetMonth(monthKey: "2026-12")
    month.groups = [
      CategoryGroup(
        name: "Bills",
        categories: categories.map {
          BudgetCategory(name: $0.name, planned: $0.planned, spent: $0.spent)
        })
    ]
    return month
  }

  // MARK: - Safe spend

  func testSafeSpendSplitsRemainingAcrossDaysLeft() {
    // Dec 2026, 31 days. On Dec 10, 22 days left (incl today).
    let hero = safeSpend(
      planned: 3100_00, spent: 900_00, monthKey: "2026-12",
      now: date(2026, 12, 10), calendar: calendar)
    XCTAssertEqual(hero.remaining, 2200_00)
    XCTAssertEqual(hero.daysLeft, 22)
    XCTAssertEqual(hero.day, 100_00)
    XCTAssertEqual(hero.week, 700_00)
  }

  func testSafeSpendOverFloorsAtZero() {
    let hero = safeSpend(
      planned: 100_00, spent: 150_00, monthKey: "2026-12",
      now: date(2026, 12, 10), calendar: calendar)
    XCTAssertEqual(hero.day, 0)
    XCTAssertEqual(hero.week, 0)
    XCTAssertEqual(spendStatus(progress: hero.progress), .over)
  }

  func testSafeSpendWeekNeverExceedsRemainingAtMonthEnd() {
    // Dec 31: 1 day left. day == remaining, so an uncapped day*7 would show
    // 7x the money actually left (P1-2).
    let hero = safeSpend(
      planned: 3100_00, spent: 900_00, monthKey: "2026-12",
      now: date(2026, 12, 31), calendar: calendar)
    XCTAssertEqual(hero.remaining, 2200_00)
    XCTAssertEqual(hero.daysLeft, 1)
    XCTAssertEqual(hero.day, 2200_00)
    XCTAssertEqual(hero.week, 2200_00)
  }

  func testSpendStatusNudgeAt85() {
    XCTAssertEqual(spendStatus(progress: 0.849), .onTrack)
    XCTAssertEqual(spendStatus(progress: 0.85), .nudge)
    XCTAssertEqual(spendStatus(progress: 0.99), .nudge)
    XCTAssertEqual(spendStatus(progress: 1.0), .over)
  }

  // MARK: - Heatmap

  func testDailySpendDeltasFromCurve() {
    let curve = [
      PacePoint(day: 1, spentCumulative: 100, paceCumulative: 50, daysInMonth: 3),
      PacePoint(day: 2, spentCumulative: 100, paceCumulative: 100, daysInMonth: 3),
      PacePoint(day: 3, spentCumulative: 350, paceCumulative: 150, daysInMonth: 3),
    ]
    XCTAssertEqual(
      dailySpend(curve: curve),
      [DaySpend(day: 1, cents: 100), DaySpend(day: 2, cents: 0), DaySpend(day: 3, cents: 250)])
  }

  func testHeatBuckets() {
    XCTAssertEqual(heatBucket(cents: 0, maxCents: 100), 0)
    XCTAssertEqual(heatBucket(cents: 10, maxCents: 100), 1)
    XCTAssertEqual(heatBucket(cents: 30, maxCents: 100), 2)
    XCTAssertEqual(heatBucket(cents: 60, maxCents: 100), 3)
    XCTAssertEqual(heatBucket(cents: 90, maxCents: 100), 4)
  }

  // MARK: - Recency order

  func testRecentCategoryOrderPutsLastUsedFirst() {
    let month = monthWith(categories: [
      (name: "Old", planned: 100_00, spent: 50_00),
      (name: "New", planned: 100_00, spent: 1_00),
    ])
    let cats = month.groups[0].categories
    let txs = [
      BudgetTransaction(
        date: date(2026, 12, 1), payee: "A", categoryID: cats[0].id,
        amountCents: 100),
      BudgetTransaction(
        date: date(2026, 12, 20), payee: "B", categoryID: cats[1].id,
        amountCents: 100),
    ]
    let ordered = recentCategoryOrder(categories: cats, transactions: txs)
    XCTAssertEqual(ordered.map(\.name), ["New", "Old"])
  }

  func testRecentCategoryOrderFallsBackToSpend() {
    let month = monthWith(categories: [
      (name: "Quiet", planned: 100_00, spent: 1_00),
      (name: "Hot", planned: 100_00, spent: 90_00),
    ])
    let ordered = recentCategoryOrder(
      categories: month.groups[0].categories, transactions: [])
    XCTAssertEqual(ordered.map(\.name), ["Hot", "Quiet"])
  }

  // MARK: - Upcoming

  func testUpcomingSurfacesPaycheckAndFundDue() {
    let incomeID = UUID()
    let fundID = UUID()
    let expectations = [
      IncomeExpectation(
        incomeCategoryID: incomeID, monthKey: "2026-12", name: "Paycheck",
        expectedAmount: 2000_00, expectedDate: date(2026, 12, 12))
    ]
    let cat = BudgetCategory(id: fundID, name: "Holiday", planned: 500_00, spent: 100_00)
    let funds = [
      (category: cat, state: FundState(
        id: fundID, isFund: true, targetAmount: 500_00, dueDate: date(2026, 12, 20)))
    ]
    let items = upcomingItems(
      expectations: expectations,
      received: { _ in 0 },
      funds: funds,
      now: date(2026, 12, 10), calendar: calendar)
    XCTAssertEqual(items.count, 2)
    XCTAssertTrue(items[0].detail.contains("still to come"))
  }

  func testUpcomingSkipsFullyReceived() {
    let incomeID = UUID()
    let expectations = [
      IncomeExpectation(
        incomeCategoryID: incomeID, monthKey: "2026-12", name: "Paycheck",
        expectedAmount: 2000_00, expectedDate: date(2026, 12, 12))
    ]
    let items = upcomingItems(
      expectations: expectations,
      received: { _ in 2000_00 },
      funds: [],
      now: date(2026, 12, 10), calendar: calendar)
    XCTAssertTrue(items.isEmpty)
  }

  func testUpcomingSkipsHeldAndFullyReceived() {
    let incomeID = UUID()
    let expectations = [
      IncomeExpectation(
        incomeCategoryID: incomeID, monthKey: "2026-12", name: "Held",
        expectedAmount: 1000_00, heldForNextMonth: true),
      IncomeExpectation(
        incomeCategoryID: incomeID, monthKey: "2026-12", name: "Done",
        expectedAmount: 1000_00),
    ]
    let items = upcomingItems(
      expectations: expectations,
      received: { row in row.name == "Done" ? 1000_00 : 0 },
      funds: [],
      now: date(2026, 12, 10),
      calendar: calendar)
    XCTAssertTrue(items.isEmpty)
  }

  func testUpcomingSortsByDueDateAcrossKinds() {
    // P2-1: the rail reads as a timeline — a later paycheck must not outrank
    // an earlier fund due just because paychecks are collected first.
    let incomeID = UUID()
    let fundID = UUID()
    let expectations = [
      IncomeExpectation(
        incomeCategoryID: incomeID, monthKey: "2026-12", name: "Paycheck",
        expectedAmount: 2000_00, expectedDate: date(2026, 12, 20))
    ]
    let cat = BudgetCategory(id: fundID, name: "Holiday", planned: 500_00, spent: 100_00)
    let funds = [
      (category: cat, state: FundState(
        id: fundID, isFund: true, targetAmount: 500_00, dueDate: date(2026, 12, 12)))
    ]
    let items = upcomingItems(
      expectations: expectations,
      received: { _ in 0 },
      funds: funds,
      now: date(2026, 12, 10), calendar: calendar)
    XCTAssertEqual(items.count, 2)
    XCTAssertEqual(items[0].title, "Holiday")
    XCTAssertEqual(items[1].title, "Paycheck")
  }

  func testMaskedAmountsHidesBareDecimalsKeepsDayCounts() {
    // P2-2: bare decimal amounts ("1,234.00") are money and must mask even
    // with no currency symbol; day counts ("in 3d") stay readable.
    XCTAssertEqual("••• still to come — expected in 3d".maskedAmounts, "••• still to come — expected in 3d")
    let detail = "$1,234.00 still to come — expected in 3d"
    let masked = detail.maskedAmounts
    XCTAssertFalse(masked.contains("1,234.00"))
    XCTAssertTrue(masked.contains("in 3d"))
    XCTAssertTrue(masked.hasPrefix("•••"))
  }

  // MARK: - Widget snapshot parity

  func testWidgetSnapshotMatchesHero() {
    let month = monthWith(categories: [(name: "Rent", planned: 1000_00, spent: 400_00)])
    let txs: [BudgetTransaction] = []
    // ONE digest feeds both sides: the hero's `spent` comes from the same
    // `makeMonthDigest` the tab renders, so the widget and the tab can never
    // disagree even if the fixture's category spend changes.
    let digest = makeMonthDigest(
      month: month, transactions: txs, expungedUnassignedCents: 0,
      unassignedFundNames: [], rolloverDraftKey: nil)
    let snapshot = makeTodayWidgetSnapshot(
      month: month, transactions: txs, expungedUnassignedCents: 0,
      now: date(2026, 12, 10), calendar: calendar)
    let hero = safeSpend(
      planned: digest.assigned, spent: digest.spent, monthKey: "2026-12",
      now: date(2026, 12, 10), calendar: calendar)
    XCTAssertEqual(snapshot.todayLeft, hero.day)
    XCTAssertEqual(snapshot.weekLeft, hero.week)
    XCTAssertEqual(snapshot.daysLeft, hero.daysLeft)
    XCTAssertEqual(snapshot.spentMonth, digest.spent)
    XCTAssertEqual(snapshot.plannedMonth, digest.assigned)
  }

  func testSnapshotRoundTripsThroughStore() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let snapshot = TodayWidgetSnapshot(
      monthKey: "2026-12", todayLeft: 100_00, weekLeft: 700_00,
      spentMonth: 200_00, plannedMonth: 1000_00, daysLeft: 22)
    TodaySnapshotStore.write(snapshot, to: dir)
    XCTAssertEqual(TodaySnapshotStore.read(from: dir), snapshot)
  }

  // MARK: - Quick-add inbox

  func testQuickAddInboxCapsAndClaims() {
    let suite = "dd.todayHero.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    for i in 0..<25 {
      XCTAssertTrue(QuickAddInbox.save(
        QuickAddRequest(amountCents: 100 + i, categoryName: "Coffee"),
        defaults: defaults))
    }
    XCTAssertEqual(QuickAddInbox.pending(defaults: defaults).count, 20)
    let claimed = QuickAddInbox.claimAll(defaults: defaults)
    XCTAssertEqual(claimed.count, 20)
    XCTAssertTrue(QuickAddInbox.pending(defaults: defaults).isEmpty)
  }

  func testQuickAddInboxRefusesBadInput() {
    let suite = "dd.todayHero.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    // Zero/blank requests are refused and never touch the queue…
    XCTAssertFalse(QuickAddInbox.save(
      QuickAddRequest(amountCents: 0, categoryName: "Coffee"), defaults: defaults))
    XCTAssertFalse(QuickAddInbox.save(
      QuickAddRequest(amountCents: 100, categoryName: "  "), defaults: defaults))
    XCTAssertTrue(QuickAddInbox.pending(defaults: defaults).isEmpty)
    // …while a valid request queues and claims atomically: one claim drains
    // everything, and a second claim sees an empty inbox.
    XCTAssertTrue(
      QuickAddInbox.save(
        QuickAddRequest(amountCents: 450, categoryName: "Coffee"), defaults: defaults))
    XCTAssertEqual(QuickAddInbox.claimAll(defaults: defaults).count, 1)
    XCTAssertTrue(QuickAddInbox.pending(defaults: defaults).isEmpty)
    XCTAssertTrue(QuickAddInbox.claimAll(defaults: defaults).isEmpty)
  }

  func testDrainMaterializesClaimedRequests() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    // Seed the month file directly (same harness as BudgetStructureTests):
    // one expense category the intent name resolves against.
    let coffee = BudgetCategory(name: "Coffee", planned: 10_000, spent: 0)
    let seeded = BudgetMonth(
      monthKey: "2026-12",
      groups: [CategoryGroup(name: "Food", categories: [coffee])])
    struct DrainSnap: Codable { var month: BudgetMonth; var transactions: [BudgetTransaction] }
    try JSONEncoder().encode(DrainSnap(month: seeded, transactions: [])).write(
      to: dir.appendingPathComponent("budget-2026-12.json"), options: .atomic)
    let outbox = OutboxStore(directory: dir)
    let store = BudgetStore(monthKey: "2026-12", directory: dir, outbox: outbox)

    let suite = "dd.todayHero.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    XCTAssertTrue(QuickAddInbox.save(
      QuickAddRequest(amountCents: 450, categoryName: "coffee", note: "Oat latte"),
      defaults: defaults))
    // An unresolvable name still materializes — as an unassigned row.
    XCTAssertTrue(QuickAddInbox.save(
      QuickAddRequest(amountCents: 200, categoryName: "Mystery"), defaults: defaults))

    let created = QuickAddInbox.drain(into: store, defaults: defaults)
    XCTAssertEqual(created.count, 2)
    XCTAssertTrue(QuickAddInbox.pending(defaults: defaults).isEmpty)

    let txs = store.transactions
    XCTAssertEqual(txs.count, 2)
    let latte = try XCTUnwrap(txs.first(where: { $0.payee == "Oat latte" }))
    XCTAssertEqual(latte.amountCents, 450)
    XCTAssertEqual(latte.categoryID, coffee.id)
    let mystery = try XCTUnwrap(txs.first(where: { $0.payee == "Mystery" }))
    XCTAssertEqual(mystery.amountCents, 200)
    XCTAssertNil(mystery.categoryID)
  }

  // MARK: - Router quick-add one-shot

  func testQuickAddOneShotConsumesExactlyOnce() {
    let router = DenRouter()
    router.requestQuickAdd()
    XCTAssertEqual(router.tab, .today)
    XCTAssertTrue(router.quickAddRequested)
    XCTAssertTrue(router.consumeQuickAdd())
    XCTAssertFalse(router.quickAddRequested)
    XCTAssertFalse(router.consumeQuickAdd())
  }
}
