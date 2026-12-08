import Foundation
import XCTest

@testable import DollarDen

/// Plan 01 §3–4: paycheck timeline (grouping, ordering, auto-allocation,
/// SafeSpend) + true-expense monthly math. Pure selectors, no I/O.
final class PaycheckTimelineTests: XCTestCase {
  // MARK: - Harness

  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private struct Snap: Codable { var month: BudgetMonth; var transactions: [BudgetTransaction] }

  private func seedStore(month: BudgetMonth, dir: URL) async throws -> BudgetStore {
    try JSONEncoder().encode(Snap(month: month, transactions: [])).write(
      to: dir.appendingPathComponent("budget-\(month.monthKey).json"), options: .atomic)
    return await BudgetStore(
      monthKey: month.monthKey, directory: dir, outbox: OutboxStore(directory: dir))
  }

  private func month(
    monthKey: String = "2026-12", payID: UUID, bills: [(id: UUID, name: String, planned: Int)]
  ) -> BudgetMonth {
    BudgetMonth(
      monthKey: monthKey, plannedIncome: 0,
      groups: [
        CategoryGroup(
          name: "Income", categories: [BudgetCategory(id: payID, name: "Paycheck", planned: 0)]),
        CategoryGroup(
          name: "Bills",
          categories: bills.map { BudgetCategory(id: $0.id, name: $0.name, planned: $0.planned) }),
      ])
  }

  private func date(_ day: Int) -> Date {
    var comps = DateComponents()
    comps.year = 2026
    comps.month = 12
    comps.day = day
    return Calendar.current.date(from: comps)!
  }

  // MARK: - Grouping

  func testGroupingMergesSplitDepositsIntoOneCard() async throws {
    let payID = UUID()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try await seedStore(month: month(payID: payID, bills: []), dir: dir)
    let sideID = await store.ensureIncomeCategory(named: "Side gig")
    let side = try XCTUnwrap(sideID)
    let group = UUID()
    let first = await store.addIncomeExpectation(
      name: "Paycheck A", incomeCategoryID: payID, expectedAmount: 150_000,
      expectedDate: date(5))
    let rowAID = try XCTUnwrap(first)
    var copyA = await store.expectations.first(where: { $0.id == rowAID })!
    copyA.paycheckGroupingID = group
    await store.updateIncomeExpectation(copyA)
    let second = await store.addIncomeExpectation(
      name: "Paycheck B", incomeCategoryID: side, expectedAmount: 50_000,
      expectedDate: date(5))
    let rowBID = try XCTUnwrap(second)
    var copyB = await store.expectations.first(where: { $0.id == rowBID })!
    copyB.paycheckGroupingID = group
    await store.updateIncomeExpectation(copyB)
    let cards = await store.timelinePaychecks
    XCTAssertEqual(cards.count, 1, "grouped rows render one card")
    XCTAssertEqual(cards.first?.id, group)
    XCTAssertEqual(cards.first?.amountCents, 200_000)
    XCTAssertEqual(Set(cards.first?.expectationIDs ?? []), [rowAID, rowBID])
  }

  // MARK: - Allocation covers 100% of bills

  func testAutoAllocationCovers100PercentOfBills() async throws {
    let payID = UUID()
    let rent = UUID()
    let insurance = UUID()
    let groceries = UUID()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try await seedStore(
      month: month(
        payID: payID,
        bills: [
          (rent, "Rent", 150_000), (insurance, "Insurance", 12_000),
          (groceries, "Groceries", 40_000),
        ]), dir: dir)
    await store.addIncomeExpectation(
      name: "Check 1", incomeCategoryID: payID, expectedAmount: 150_000,
      expectedDate: date(5))
    let sideID = await store.ensureIncomeCategory(named: "Side gig")
    let side = try XCTUnwrap(sideID)
    await store.addIncomeExpectation(
      name: "Check 2", incomeCategoryID: side, expectedAmount: 100_000,
      expectedDate: date(19))
    let cards = await store.timelinePaychecks
    XCTAssertEqual(cards.count, 2)
    let alloc = await store.autoAllocateBills()
    let allocated = alloc.values.flatMap { $0 }.reduce(0) { $0 + $1.amountCents }
    let planned = 150_000 + 12_000 + 40_000
    XCTAssertEqual(allocated, planned, "allocation covers 100% of bills")
    // Every bill appears exactly once across checks.
    let ids = alloc.values.flatMap { $0 }.map(\.categoryID)
    XCTAssertEqual(Set(ids).count, 3)
    // Total SafeSpend == income − bills (conservation, no leakage).
    let perCheck = await store.safeSpendPerCheck()
    let totalSafe = perCheck.values.reduce(0, +)
    XCTAssertEqual(totalSafe, 250_000 - planned)
  }

  func testSafeSpendNegativeSurfacesInsteadOfClamping() async throws {
    let payID = UUID()
    let rent = UUID()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try await seedStore(
      month: month(payID: payID, bills: [(rent, "Rent", 150_000)]), dir: dir)
    await store.addIncomeExpectation(
      name: "Tiny check", incomeCategoryID: payID, expectedAmount: 50_000,
      expectedDate: date(5))
    let perCheck = await store.safeSpendPerCheck()
    XCTAssertEqual(perCheck.count, 1)
    let safe = try XCTUnwrap(perCheck.values.first)
    XCTAssertLessThan(safe, 0, "over-commitment goes negative — never clamped")
    XCTAssertEqual(safe, 50_000 - 150_000)
  }

  // MARK: - Ordering + current check

  func testUndatedChecksSortLastAndCurrentPicksUpcoming() async throws {
    let payID = UUID()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try await seedStore(month: month(payID: payID, bills: []), dir: dir)
    await store.addIncomeExpectation(
      name: "Dated", incomeCategoryID: payID, expectedAmount: 100_000,
      expectedDate: date(20))
    // Actually undated: no expected date at all (second income category —
    // one category backs at most one row).
    let sideID = await store.ensureIncomeCategory(named: "Side gig")
    let side = try XCTUnwrap(sideID)
    let undatedID = await store.addIncomeExpectation(
      name: "Anytime", incomeCategoryID: side, expectedAmount: 50_000,
      expectedDate: nil)
    XCTAssertNotNil(undatedID)
    let cards = await store.timelinePaychecks
    XCTAssertEqual(cards.count, 2)
    XCTAssertEqual(cards[0].name, "Dated", "dated checks sort before undated")
    XCTAssertEqual(cards[1].name, "Anytime")
    XCTAssertNil(cards[1].expectedDate)
    // Far-future "now" (past every dated check) falls back to the last
    // card — the undated one here — never nil while paychecks exist.
    let current = await store.currentTimelineCard(now: date(28))
    XCTAssertEqual(current?.id, cards.last?.id)
    let today = await store.safeToday(now: date(28))
    XCTAssertNotNil(today)
  }

  func testNoPaychecksYieldsEmptyTimelineAndNilSafeToday() async throws {
    let payID = UUID()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try await seedStore(month: month(payID: payID, bills: []), dir: dir)
    let cards = await store.timelinePaychecks
    XCTAssertTrue(cards.isEmpty)
    let today = await store.safeToday()
    XCTAssertNil(today)
    let alloc = await store.autoAllocateBills()
    XCTAssertTrue(alloc.isEmpty)
  }

  // MARK: - Tolerant decode

  func testPreGroupingPayloadDecodesAsStandalone() throws {
    let payID = UUID()
    let legacy = """
      {"id":"\(UUID().uuidString)","incomeCategoryID":"\(payID.uuidString)",\
      "monthKey":"2026-12","name":"Paycheck","expectedAmount":100000,\
      "heldForNextMonth":false,"tombstone":false,\
      "updatedAt":"2026-12-01T00:00:00Z"}
      """.data(using: .utf8)!
    // Dates in this payload are ISO strings, not timestamps — decode with a
    // matching strategy.
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let row = try decoder.decode(IncomeExpectation.self, from: legacy)
    XCTAssertNil(row.paycheckGroupingID, "pre-grouping rows decode standalone")
    XCTAssertTrue(row.isAlive)
  }

  func testGroupingRoundTripsThroughCodable() throws {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    var row = IncomeExpectation(
      incomeCategoryID: UUID(), monthKey: "2026-12", name: "Pay",
      expectedAmount: 10_000)
    let group = UUID()
    row.paycheckGroupingID = group
    let data = try encoder.encode(row)
    let back = try decoder.decode(IncomeExpectation.self, from: data)
    XCTAssertEqual(back.paycheckGroupingID, group)
  }

  // MARK: - True-expense monthly math (production path)

  func testTrueExpenseMonthlyCeilFullyFundsGoal() {
    // Through `TrueExpenseMath.monthlyNeed` — the exact function the sheet's
    // save path calls, not a re-typed formula.
    XCTAssertEqual(TrueExpenseMath.monthlyNeed(totalCents: 72_000, months: 6), 12_000)
    XCTAssertEqual(TrueExpenseMath.monthlyNeed(totalCents: 100_000, months: 6), 16_667)
    XCTAssertEqual(16_667 * 6, 100_002, "ceiling never under-funds")
    XCTAssertNil(TrueExpenseMath.monthlyNeed(totalCents: 0, months: 6))
    XCTAssertNil(TrueExpenseMath.monthlyNeed(totalCents: 100, months: 0))
    XCTAssertNil(TrueExpenseMath.monthlyNeed(totalCents: 100, months: 61))
  }

  /// The sheet's save path writes the fund target + monthly plan through the
  /// existing store APIs: target holds the total, planned holds the monthly
  /// need (replace), due date rides the fund.
  func testTrueExpenseSavePathWritesFundAndPlan() async throws {
    let payID = UUID()
    let billID = UUID()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try await seedStore(
      month: month(payID: payID, bills: [(billID, "Car insurance", 0)]), dir: dir)
    let monthly = try XCTUnwrap(TrueExpenseMath.monthlyNeed(totalCents: 72_000, months: 6))
    let comps = DateComponents(year: 2026, month: 6, day: 1)
    let due = Calendar.current.date(from: comps)!
    await store.setFundState(
      categoryID: billID, isFund: true, targetAmount: 72_000, dueDate: due)
    await store.setPlanned(categoryID: billID, cents: monthly)
    let fund = await store.fundState(for: billID)
    XCTAssertEqual(fund?.targetAmount, 72_000)
    let fundDue = try XCTUnwrap(fund?.dueDate?.timeIntervalSince1970)
    XCTAssertEqual(fundDue, due.timeIntervalSince1970, accuracy: 1)
    let planned = await store.month.groups.flatMap(\.categories)
      .first(where: { $0.id == billID })?.planned
    XCTAssertEqual(planned, 12_000)
    // The bill now appears on the timeline (planned > 0) with its due date.
    let bills = await store.timelineBills
    XCTAssertEqual(bills.count, 1)
    let billDue = try XCTUnwrap(bills.first?.dueDate?.timeIntervalSince1970)
    XCTAssertEqual(billDue, due.timeIntervalSince1970, accuracy: 1)
  }

  // MARK: - Pile-on: over-commitment conservation + warnings

  /// Bills exceeding total income pile onto the last check: its SafeSpend
  /// goes negative (warning — never clamped), the total still conserves
  /// (income − bills), and every bill is allocated exactly once.
  func testLastCheckPileOnWarnsAndConserves() async throws {
    let payID = UUID()
    let rent = UUID()
    let card = UUID()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try await seedStore(
      month: month(
        payID: payID,
        bills: [(rent, "Rent", 150_000), (card, "Card", 100_000)]), dir: dir)
    await store.addIncomeExpectation(
      name: "Only check", incomeCategoryID: payID, expectedAmount: 100_000,
      expectedDate: date(5))
    let perCheck = await store.safeSpendPerCheck()
    XCTAssertEqual(perCheck.count, 1)
    let safe = try XCTUnwrap(perCheck.values.first)
    XCTAssertEqual(safe, 100_000 - 250_000)
    XCTAssertLessThan(safe, 0, "over-commitment surfaces as negative SafeSpend")
    let alloc = await store.autoAllocateBills()
    let ids = alloc.values.flatMap { $0 }.map(\.categoryID)
    XCTAssertEqual(ids.count, 2, "100% of bills allocated")
    XCTAssertEqual(Set(ids).count, 2, "each bill exactly once")
    let totalSafe = perCheck.values.reduce(0, +)
    XCTAssertEqual(totalSafe, 100_000 - 250_000, "conservation: no money created or lost")
  }

  /// Multi-check over-commit: small checks against big bills — the last check
  /// absorbs the overflow and warns while earlier checks stay non-negative.
  func testMultiCheckOverCommitWarnsOnLastOnly() async throws {
    let payID = UUID()
    let rent = UUID()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try await seedStore(
      month: month(payID: payID, bills: [(rent, "Rent", 200_000)]), dir: dir)
    await store.addIncomeExpectation(
      name: "Check 1", incomeCategoryID: payID, expectedAmount: 100_000,
      expectedDate: date(5))
    let sideID = await store.ensureIncomeCategory(named: "Side gig")
    let side = try XCTUnwrap(sideID)
    await store.addIncomeExpectation(
      name: "Check 2", incomeCategoryID: side, expectedAmount: 50_000,
      expectedDate: date(19))
    let perCheck = await store.safeSpendPerCheck()
    XCTAssertEqual(perCheck.count, 2)
    let cards = await store.timelinePaychecks
    let first = try XCTUnwrap(cards.first)
    let last = try XCTUnwrap(cards.last)
    // The oversized bill skips the check it can't fit (bills are atomic) and
    // piles onto the last check: first stays non-negative, last warns.
    let firstSafe = try XCTUnwrap(perCheck[first.id])
    let lastSafe = try XCTUnwrap(perCheck[last.id])
    XCTAssertGreaterThanOrEqual(firstSafe, 0)
    XCTAssertLessThan(lastSafe, 0, "overflow lands on the last check")
    let totalSafe = perCheck.values.reduce(0, +)
    XCTAssertEqual(totalSafe, 150_000 - 200_000)
  }
}
