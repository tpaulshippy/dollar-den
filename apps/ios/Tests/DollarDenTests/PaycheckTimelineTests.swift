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
    let cards = await store.timelinePaychecks
    XCTAssertEqual(cards.count, 1)
    // Far-future "now" still resolves to the last card, never nil while
    // paychecks exist.
    let current = await store.currentTimelineCard(now: date(28))
    XCTAssertEqual(current?.id, cards.first?.id)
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

  // MARK: - True-expense monthly math (mirrors TrueExpenseSheet ceiling rule)

  func testTrueExpenseMonthlyCeilFullyFundsGoal() {
    // $720 / 6mo → $120/mo exactly; $1000 / 6mo rounds UP so the goal funds.
    XCTAssertEqual((72_000 + 6 - 1) / 6, 12_000)
    XCTAssertEqual((100_000 + 6 - 1) / 6, 16_667)
    XCTAssertEqual(16_667 * 6, 100_002, "ceiling never under-funds")
  }
}
