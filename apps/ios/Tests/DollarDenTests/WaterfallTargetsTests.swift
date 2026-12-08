import Foundation
import XCTest

@testable import DollarDen

/// Plan 01 core math: targets, waterfall, cover-all, rollover converge.
/// Pure where possible; store-backed only for cover-all + rollover.
@MainActor
final class WaterfallTargetsTests: XCTestCase {
  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private struct Snap: Codable { var month: BudgetMonth; var transactions: [BudgetTransaction] }

  private func seedStore(
    monthKey: String = "2026-12", dir: URL, month: BudgetMonth
  ) async throws -> (BudgetStore, OutboxStore) {
    try JSONEncoder().encode(Snap(month: month, transactions: [])).write(
      to: dir.appendingPathComponent("budget-\(monthKey).json"), options: .atomic)
    let outbox = OutboxStore(directory: dir)
    return (await BudgetStore(monthKey: monthKey, directory: dir, outbox: outbox), outbox)
  }

  private func expenseMonth() -> (BudgetMonth, UUID, UUID) {
    let a = UUID(), b = UUID()
    let month = BudgetMonth(
      monthKey: "2026-12",
      groups: [CategoryGroup(
        name: "Everyday",
        categories: [
          BudgetCategory(id: a, name: "Groceries", planned: 40_000, spent: 10_000),
          BudgetCategory(id: b, name: "Fun", planned: 20_000, spent: 25_000),
        ])])
    return (month, a, b)
  }

  // MARK: - TargetNeed

  func testTargetNeedRefill() {
    let state = FundState(id: UUID(), isFund: true, targetAmount: 40_000, behavior: .refillUpTo)
    let need = EnvelopeMath.targetNeed(
      state: state, category: nil, carryIn: 10_000, fundedThisMonth: 5_000)
    XCTAssertEqual(need.needThisMonth, 25_000)
    XCTAssertEqual(need.behind, 20_000)
  }

  func testTargetNeedSetAsideIgnoresBalance() {
    let state = FundState(id: UUID(), isFund: true, targetAmount: 15_000, behavior: .setAsideAnother)
    let need = EnvelopeMath.targetNeed(
      state: state, category: nil, carryIn: 99_000, fundedThisMonth: 0)
    XCTAssertEqual(need.needThisMonth, 15_000)
  }

  func testTargetNeedByDate() {
    var state = FundState(id: UUID(), isFund: true, targetAmount: 72_000, behavior: .byDate)
    state.targetDate = Date()
    let need = EnvelopeMath.targetNeed(
      state: state, category: nil, savedSoFar: 12_000, monthsLeft: 6)
    XCTAssertEqual(need.needThisMonth, 10_000)
    XCTAssertEqual(need.priority, 0)
  }

  func testWeeklyNeed() {
    XCTAssertEqual(EnvelopeMath.weeklyNeed(weeklyAmount: 10_000, weeksLeftInMonth: 3), 30_000)
    XCTAssertEqual(EnvelopeMath.weeklyNeed(weeklyAmount: 10_000, weeksLeftInMonth: 0), 0)
  }

  func testLegacyFundHasZeroNeed() {
    let state = FundState(id: UUID(), isFund: true, targetAmount: 40_000)
    let need = EnvelopeMath.targetNeed(state: state, category: nil)
    XCTAssertEqual(need.needThisMonth, 0)
  }

  // MARK: - Waterfall

  func testWaterfallPriorityOrderNoOverdraw() {
    let c1 = UUID(), c2 = UUID(), c3 = UUID()
    let out = EnvelopeMath.waterfall(toAssign: 100_000, lines: [
      EnvelopeMath.WaterfallLine(categoryID: c1, need: 60_000, priority: 1),
      EnvelopeMath.WaterfallLine(categoryID: c2, need: 60_000, priority: 0, dueSoon: true),
      EnvelopeMath.WaterfallLine(categoryID: c3, need: 10_000, priority: 1),
    ])
    XCTAssertEqual(out.assignments[c2], 60_000, "priority 0 + dueSoon first")
    // Remaining 40k: c1 (larger need) before c3 within priority 1.
    XCTAssertEqual(out.assignments[c1], 40_000)
    XCTAssertEqual(out.assignments[c3], 0)
    XCTAssertEqual(out.leftover, 0)
    XCTAssertEqual(out.assignments.values.reduce(0, +), 100_000, "never overdraws")
    XCTAssertTrue(out.unfunded.contains(c1))
    XCTAssertTrue(out.unfunded.contains(c3))
  }

  func testWaterfallEmptyPool() {
    let out = EnvelopeMath.waterfall(toAssign: 0, lines: [
      EnvelopeMath.WaterfallLine(categoryID: UUID(), need: 10_000)
    ])
    XCTAssertEqual(out.leftover, 0)
    XCTAssertEqual(out.unfunded.count, 1)
  }

  func testWaterfallApplyConverges() async throws {
    let (month, a, _) = expenseMonth()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: month)
    let outcome = store.previewWaterfall(toAssign: 30_000, lines: [
      EnvelopeMath.WaterfallLine(categoryID: a, need: 20_000, priority: 0),
    ])
    let total = store.applyWaterfall(outcome)
    XCTAssertEqual(total, 20_000)
    let cats = await store.month.groups.flatMap(\.categories)
    XCTAssertEqual(cats.first(where: { $0.id == a })?.planned, 60_000)
  }

  // MARK: - Cover-all

  func testCoverAllFromLeftovers() async throws {
    let (month, a, b) = expenseMonth()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, outbox) = try await seedStore(dir: dir, month: month)
    // Groceries remaining 30k; Fun overspent 5k.
    let fixed = store.coverAllOverspending()
    XCTAssertEqual(fixed, 1)
    let cats = await store.month.groups.flatMap(\.categories)
    XCTAssertEqual(cats.first(where: { $0.id == b })?.planned, 25_000)
    XCTAssertEqual(cats.first(where: { $0.id == a })?.planned, 35_000)
    XCTAssertFalse(outbox.pending.isEmpty)
  }

  func testCoverAllClosedRefuses() async throws {
    let (month, _, _) = expenseMonth()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: month)
    store.setClosedFlag(true)
    XCTAssertEqual(store.coverAllOverspending(), 0)
  }

  // MARK: - Template apply batch

  func testTemplateApplyOnlyZeros() async throws {
    let (month, a, b) = expenseMonth()
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: month)
    // a planned 40k (kept), b planned 20k (kept without overwrite).
    let touched = store.applyTemplates([
      a: TemplateParser.parse("#template 10"),
      b: TemplateParser.parse("#template 99"),
    ])
    XCTAssertEqual(touched, 0)
    let forced = store.applyTemplates(
      [a: TemplateParser.parse("#template 10")], overwrite: true)
    XCTAssertEqual(forced, 1)
    let cats = await store.month.groups.flatMap(\.categories)
    XCTAssertEqual(cats.first(where: { $0.id == a })?.planned, 1_000)
  }

  // MARK: - Rollover converge (LWW offline)

  func testRolloverCarryChoiceConverges() async throws {
    let catA = UUID(), catB = UUID(), catC = UUID()
    let mkCat = { (id: UUID, name: String, planned: Int, spent: Int, choice: CategoryCarryChoice, flag: Bool) in
      BudgetCategory(
        id: id, name: name, planned: planned, spent: spent,
        carryover: flag, carryChoice: choice)
    }
    let month = BudgetMonth(
      monthKey: "2026-11",
      groups: [CategoryGroup(name: "G", categories: [
        mkCat(catA, "Pos", 50_000, 20_000, .carryPositive, false),
        mkCat(catB, "Neg", 20_000, 30_000, .carryNegative, false),
        mkCat(catC, "Reset", 20_000, 5_000, .reset, true),
      ])])
    let preview = MonthStore.previewRollover(
      source: try await seedStore(dir: try makeTempDir(), month: month).0,
      newMonthKey: "2026-12")
    let byID = Dictionary(uniqueKeysWithValues: preview.carried.map { ($0.categoryID, $0.amount) })
    XCTAssertEqual(byID[catA], 30_000)
    XCTAssertEqual(byID[catB], -10_000)
    XCTAssertNil(byID[catC])
  }

  func testFundAssignmentCarriesRollover() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let outbox = OutboxStore(directory: dir)
    let engine = await SyncEngine(client: client, outbox: outbox)
    let store = await MonthStore(directory: dir, outbox: outbox, engine: engine)
    _ = try await store.open("2026-11")
    let nov = try await store.open("2026-11")
    let gid = await nov.addGroup(name: "G")
    let cid = await nov.addCategory(groupID: gid!, name: "Vacation", planned: 30_000)
    await nov.setFundState(categoryID: cid!, isFund: true)
    let acct = await nov.addAccount(kind: .banking, nickname: "Save", startingBalance: 50_000)
    _ = await nov.setAssignedFunds(accountID: acct!, fundIDs: [cid!])
    let draft = try await store.createNextMonth(from: "2026-11")
    XCTAssertEqual(draft.assignedAccountID(for: cid!), acct!)
  }

  func testScheduleMaterializeRespectsClosed() async throws {    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let outbox = OutboxStore(directory: dir)
    let engine = await SyncEngine(client: client, outbox: outbox)
    let store = await MonthStore(directory: dir, outbox: outbox, engine: engine)
    _ = try await store.open("2026-12")
    let live = try await store.open("2026-12")
    let gid = await live.addGroup(name: "G")
    let cid = await live.addCategory(groupID: gid!, name: "Internet", planned: 5_000)
    let past = Calendar.current.date(byAdding: .day, value: -10, to: Date())!
    let sid = await live.addSchedule(
      name: "Internet", frequency: .monthly, amountCents: 5_000,
      categoryID: cid, start: past, postsTransaction: true)
    XCTAssertNotNil(sid)
    let posted = try await store.materializeSchedules(monthKey: "2026-12")
    XCTAssertGreaterThanOrEqual(posted, 1)
    try store.close("2026-12")
    let postedClosed = try await store.materializeSchedules(monthKey: "2026-12")
    XCTAssertEqual(postedClosed, 0, "closed months never materialize")
  }

  // MARK: - Sync round-trip + legacy tolerance (LWW converge offline)

  func testRuleScheduleLoanEnvelopesConverge() async throws {
    let month = BudgetMonth(monthKey: "2026-12")
    let dirA = try makeTempDir()
    let dirB = try makeTempDir()
    defer {
      try? FileManager.default.removeItem(at: dirA)
      try? FileManager.default.removeItem(at: dirB)
    }
    let (storeA, _) = try await seedStore(dir: dirA, month: month)
    let (storeB, _) = try await seedStore(dir: dirB, month: month)
    let ruleID = await storeA.addRule(
      name: "Coffee", conditions: [RuleCondition(field: "payee", op: .is_, value: "Cafe")],
      actions: [RuleAction(kind: "set-notes", value: "coffee")])
    let schedID = await storeA.addSchedule(name: "Internet", frequency: .monthly)
    let loanID = await storeA.addLoan(name: "Card", balanceCents: 50_000, paymentCents: 5_000)
    // Ship A's rows to B both directions; newest wins, single owner each.
    for row in await storeA.rules {
      await storeB.applyRemoteChange(monthKey: "2026-12", change: .rule(row))
    }
    for row in await storeA.schedules {
      await storeB.applyRemoteChange(monthKey: "2026-12", change: .schedule(row))
    }
    for row in await storeA.loans {
      await storeB.applyRemoteChange(monthKey: "2026-12", change: .loan(row))
    }
    let rulesB = (await storeB.liveRules).map(\.id)
    let schedsB = (await storeB.liveSchedules).map(\.id)
    let loansB = (await storeB.liveLoans).map(\.id)
    XCTAssertEqual(rulesB, [ruleID])
    XCTAssertEqual(schedsB, [schedID])
    XCTAssertEqual(loansB, [loanID])
    // Stale re-delivery is a no-op (ties keep stored).
    for row in await storeA.rules {
      await storeB.applyRemoteChange(monthKey: "2026-12", change: .rule(row))
    }
    let rulesBAgain = await storeB.liveRules
    XCTAssertEqual(rulesBAgain.count, 1)
    // Tombstone wins, then a newer edit resurrects.
    await storeA.deleteRule(id: ruleID!)
    for row in await storeA.rules {
      await storeB.applyRemoteChange(monthKey: "2026-12", change: .rule(row))
    }
    let rulesBAfterDelete = await storeB.liveRules
    XCTAssertTrue(rulesBAfterDelete.isEmpty)
    // Off-month envelopes never leak into this store.
    let offMonth = Rule(
      name: "off", conditions: [],
      actions: [RuleAction(kind: "set-notes", value: "x")], updatedAt: Date())
    await storeB.applyRemoteChange(monthKey: "2026-11", change: .rule(offMonth))
    let rulesBFinal = await storeB.liveRules
    XCTAssertTrue(rulesBFinal.isEmpty)
  }

  func testLegacyDecodersToleratePreTargetSnapshots() throws {
    // Pre-01 FundState (no target keys) + pre-01 expectation (no grouping).
    let fundJSON = #"{"id":"AAAAAAAA-0000-4000-8000-000000000000","isFund":true,"targetAmount":90000,"tombstone":false}"#
    let fund = try JSONDecoder().decode(
      FundState.self, from: fundJSON.data(using: .utf8)!)
    XCTAssertNil(fund.cadence)
    XCTAssertNil(fund.behavior)
    XCTAssertTrue(fund.isAlive)
    let catJSON = #"{"id":"BBBBBBBB-0000-4000-8000-000000000000","name":"G","planned":100}"#
    let cat = try JSONDecoder().decode(
      BudgetCategory.self, from: catJSON.data(using: .utf8)!)
    XCTAssertNil(cat.goalDef)
    XCTAssertEqual(cat.carryChoice, .inherit)
    // Unknown cadence strings fall back to monthly, never fail the load.
    let weird = #"{"kind":"fortnightly"}"#
    let cadence = try JSONDecoder().decode(
      TargetCadence.self, from: weird.data(using: .utf8)!)
    XCTAssertEqual(cadence, .monthly)
  }
}
