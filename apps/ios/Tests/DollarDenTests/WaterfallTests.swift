import Foundation
import XCTest

@testable import DollarDen

/// Plan 01 §§1–2, 4–5: target needs (refill/set-aside/by-date/weekly),
/// waterfall ordering, cover-all, carry choices, autopilot presets.
final class WaterfallTests: XCTestCase {
  private var utc: Calendar {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(secondsFromGMT: 0)!
    return c
  }

  private func noon(_ y: Int, _ m: Int, _ d: Int) -> Date {
    var c = utc
    c.timeZone = TimeZone(secondsFromGMT: 0)!
    return c.date(from: DateComponents(year: y, month: m, day: d, hour: 12))!
  }

  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private struct Snap: Codable { var month: BudgetMonth; var transactions: [BudgetTransaction] }

  private func seedStore(
    monthKey: String = "2026-12", dir: URL, month: BudgetMonth? = nil
  ) async throws -> (BudgetStore, OutboxStore) {
    try JSONEncoder().encode(
      Snap(month: month ?? BudgetMonth(monthKey: monthKey), transactions: [])
    ).write(
      to: dir.appendingPathComponent("budget-\(monthKey).json"), options: .atomic)
    let outbox = OutboxStore(directory: dir)
    return await (BudgetStore(monthKey: monthKey, directory: dir, outbox: outbox), outbox)
  }

  private func monthWith(_ cats: [BudgetCategory]) -> BudgetMonth {
    BudgetMonth(monthKey: "2026-12", groups: [CategoryGroup(name: "G", categories: cats)])
  }

  // MARK: - TargetNeed math

  func testRefillUpToNeed() {
    let state = FundState(
      id: UUID(), isFund: true, targetAmount: 40_000,
      cadence: .monthly, behavior: .refillUpTo)
    let need = TargetMath.need(
      for: state, categoryID: state.id,
      carryIn: 10_000, fundedThisMonth: 5_000,
      now: noon(2026, 1, 15), calendar: utc)
    XCTAssertEqual(need.needThisMonth, 40_000)
    XCTAssertEqual(need.funded, 15_000)
    XCTAssertEqual(need.behind, 25_000)
    XCTAssertEqual(need.priority, 2)
    XCTAssertFalse(need.dueWithinWeek)
  }

  func testSetAsideIgnoresCarry() {
    // Emergency-fund lane: stacks the full amount regardless of balance.
    let state = FundState(
      id: UUID(), isFund: true, targetAmount: 15_000,
      cadence: .monthly, behavior: .setAsideAnother)
    let need = TargetMath.need(
      for: state, categoryID: state.id,
      carryIn: 100_000, fundedThisMonth: 0,
      now: noon(2026, 1, 15), calendar: utc)
    XCTAssertEqual(need.behind, 15_000)
    // Already stacked this month → nothing behind.
    let done = TargetMath.need(
      for: state, categoryID: state.id,
      carryIn: 100_000, fundedThisMonth: 20_000,
      now: noon(2026, 1, 15), calendar: utc)
    XCTAssertEqual(done.behind, 0)
    XCTAssertEqual(done.priority, 0)
  }

  func testByDatePace() {
    // $720 due Jun 1, starting Jan 15 → Jan..Jun = 6 months → $120/mo.
    let state = FundState(
      id: UUID(), isFund: true, targetAmount: 72_000,
      cadence: .monthly, behavior: .byDate,
      targetDate: noon(2026, 6, 1))
    let need = TargetMath.need(
      for: state, categoryID: state.id,
      carryIn: 0, fundedThisMonth: 0,
      now: noon(2026, 1, 15), calendar: utc)
    XCTAssertEqual(need.needThisMonth, 12_000)
    XCTAssertEqual(need.behind, 12_000)
    XCTAssertEqual(need.priority, 2)
    XCTAssertTrue(need.dueLabel.hasPrefix("due"))

    // Funded the full share → behind is 0 (month-start base excludes it).
    let funded = TargetMath.need(
      for: state, categoryID: state.id,
      carryIn: 0, fundedThisMonth: 12_000, savedSoFar: 12_000,
      now: noon(2026, 1, 15), calendar: utc)
    XCTAssertEqual(funded.behind, 0)

    // Past due → everything now.
    let late = TargetMath.need(
      for: state, categoryID: state.id,
      carryIn: 0, fundedThisMonth: 0,
      now: noon(2026, 8, 15), calendar: utc)
    XCTAssertEqual(late.behind, 72_000)
    XCTAssertEqual(late.priority, 3)
    XCTAssertEqual(late.dueLabel, "overdue")
  }

  func testWeeklyNeed() {
    // $100/week starting Jan 15 (17 days left → ceil(17/7) = 3 weeks).
    let state = FundState(
      id: UUID(), isFund: true, targetAmount: 10_000,
      cadence: .weekly, behavior: .setAsideAnother,
      weeklyAmount: 10_000)
    XCTAssertEqual(TargetMath.weeksLeftInMonth(now: noon(2026, 1, 15), calendar: utc), 3)
    let need = TargetMath.need(
      for: state, categoryID: state.id,
      carryIn: 0, fundedThisMonth: 10_000,
      now: noon(2026, 1, 15), calendar: utc)
    XCTAssertEqual(need.needThisMonth, 30_000)
    XCTAssertEqual(need.behind, 20_000)
  }

  func testDueWithinWeekPriority() {
    let soon = FundState(
      id: UUID(), isFund: true, targetAmount: 50_000,
      cadence: .monthly, behavior: .refillUpTo,
      targetDate: noon(2026, 1, 18))
    let need = TargetMath.need(
      for: soon, categoryID: soon.id,
      now: noon(2026, 1, 15), calendar: utc)
    XCTAssertTrue(need.dueWithinWeek)
    XCTAssertEqual(need.priority, 3)
    XCTAssertEqual(need.dueLabel, "in 3d")
    // Fully funded: nothing to claim, urgency drops to 0.
    let funded = TargetMath.need(
      for: soon, categoryID: soon.id,
      carryIn: 50_000, now: noon(2026, 1, 15), calendar: utc)
    XCTAssertTrue(funded.dueWithinWeek)
    XCTAssertEqual(funded.behind, 0)
    XCTAssertEqual(funded.priority, 0)
  }

  // MARK: - Tolerant decoders

  func testLegacyFundJSONDecodes() throws {
    // Pre-01 snapshot: no target keys at all.
    let json = """
      {"id":"\(UUID().uuidString)","isFund":true,"targetAmount":90000,
       "isFavorite":false,"tombstone":false,"updatedAt":725846400.0}
      """.data(using: .utf8)!
    let row = try JSONDecoder().decode(FundState.self, from: json)
    XCTAssertTrue(row.isFund)
    XCTAssertNil(row.cadence)
    XCTAssertNil(row.behavior)
    XCTAssertNil(row.targetDate)
    XCTAssertNil(row.weeklyAmount)
    // Legacy row behaves as a monthly top-up.
    let need = TargetMath.need(
      for: row, categoryID: row.id,
      carryIn: 20_000, fundedThisMonth: 0,
      now: noon(2026, 1, 15), calendar: utc)
    XCTAssertEqual(need.behind, 70_000)
  }

  func testUnknownCadenceStringsFallBack() throws {
    let id = UUID().uuidString
    for (key, value) in [
      ("cadence", "\"fortnightly\""), ("behavior", "\"quantum\""),
    ] {
      let json = """
        {"id":"\(id)","isFund":true,"\(key)":\(value),"tombstone":false,"updatedAt":725846400.0}
        """.data(using: .utf8)!
      let row = try JSONDecoder().decode(FundState.self, from: json)
      if key == "cadence" {
        // Unknown cadences fall back to the legacy monthly lane (never nil —
        // the decoder recovers so the month file always loads).
        XCTAssertEqual(row.cadence, .monthly)
      } else {
        XCTAssertEqual(row.behavior, .refillUpTo)
      }
    }
    // Custom round-trips; degenerate customs fall back to monthly math.
    let custom = FundState(id: UUID(), isFund: true, targetAmount: 1_000, cadence: .custom(days: 14))
    let data = try JSONEncoder().encode(custom)
    XCTAssertEqual(try JSONDecoder().decode(FundState.self, from: data).cadence, .custom(days: 14))
    // Type-mismatched values (newer schema) never fail the file either —
    // the custom decoders absorb anything non-string into the defaults.
    let hostile = """
      {"id":"\(id)","isFund":true,"cadence":7,"behavior":["x"],"tombstone":false,"updatedAt":725846400.0}
      """.data(using: .utf8)!
    let hostileRow = try JSONDecoder().decode(FundState.self, from: hostile)
    XCTAssertEqual(hostileRow.cadence, .monthly)
    XCTAssertEqual(hostileRow.behavior, .refillUpTo)
  }

  // MARK: - Waterfall ordering

  func testWaterfallOrderAndCaps() {
    let over = BudgetCategory(name: "Over", planned: 10_000, spent: 15_000) // short 5k
    let due = BudgetCategory(name: "Due", planned: 0, spent: 0)
    let tgt = BudgetCategory(name: "Target", planned: 0, spent: 0)
    let bill = BudgetCategory(name: "Bill", planned: 0, spent: 0)
    let last = BudgetCategory(name: "Last", planned: 0, spent: 0)
    let avg = BudgetCategory(name: "Avg", planned: 0, spent: 0)
    let month = monthWith([over, due, tgt, bill, last, avg])
    let needs = [
      TargetNeed(categoryID: due.id, needThisMonth: 3_000, dueLabel: "in 3d",
                 priority: 3, dueWithinWeek: true, dueDate: noon(2026, 1, 18)),
      TargetNeed(categoryID: tgt.id, needThisMonth: 10_000, priority: 2),
    ]
    let allocs = EnvelopeMath.waterfall(
      month: month, needs: needs,
      scheduledBills: [bill.id: 2_000],
      lastMonthAssigned: [last.id: 4_000],
      averageSpent: [avg.id: 1_000],
      available: 10_000)
    // 5k overspent + 3k due-week + 2k bills = 10k exactly.
    XCTAssertEqual(allocs.map(\.amount).reduce(0, +), 10_000)
    XCTAssertEqual(allocs.map(\.bucket), [.overspent, .dueWeek, .bills])
    XCTAssertEqual(allocs[0].categoryID, over.id)
    XCTAssertEqual(allocs[0].amount, 5_000)
    XCTAssertEqual(allocs[1].categoryID, due.id)
    // Leftover lanes wait their turn: with room they fund too.
    let roomy = EnvelopeMath.waterfall(
      month: month, needs: needs,
      scheduledBills: [bill.id: 2_000],
      lastMonthAssigned: [last.id: 4_000],
      averageSpent: [avg.id: 1_000],
      available: 30_000)
    XCTAssertEqual(roomy.map(\.bucket), [.overspent, .dueWeek, .bills, .targets, .lastMonth, .average])
    XCTAssertEqual(roomy.map(\.amount).reduce(0, +), 5_000 + 3_000 + 2_000 + 10_000 + 4_000 + 1_000)
  }

  func testWaterfallNeverOverdrawsAndSkipsUnknown() {
    let over = BudgetCategory(name: "Over", planned: 0, spent: 5_000)
    let month = monthWith([over])
    let allocs = EnvelopeMath.waterfall(
      month: month,
      needs: [TargetNeed(categoryID: UUID(), needThisMonth: 9_999, priority: 2)],
      lastMonthAssigned: [UUID(): 9_999],
      available: 100)
    XCTAssertEqual(allocs.map(\.amount).reduce(0, +), 100)
    XCTAssertEqual(allocs.count, 1)
    XCTAssertEqual(allocs[0].categoryID, over.id)
    // Zero/negative available → empty.
    XCTAssertTrue(EnvelopeMath.waterfall(month: month, available: 0).isEmpty)
  }

  // MARK: - Cover-all

  func testCoverSuggestionsUseCheapestSourceFirst() {
    let debtor = BudgetCategory(name: "Blown", planned: 10_000, spent: 13_000) // −3k
    let cheap = BudgetCategory(name: "Cheap", planned: 10_000, spent: 5_000) // +5k
    let precious = BudgetCategory(name: "Keep", planned: 10_000, spent: 5_000) // +5k
    let month = monthWith([debtor, cheap, precious])
    let moves = EnvelopeMath.coverSuggestions(
      month: month, priority: [cheap.id: 0, precious.id: 5])
    XCTAssertEqual(moves.count, 1)
    XCTAssertEqual(moves[0].from, cheap.id)
    XCTAssertEqual(moves[0].to, debtor.id)
    XCTAssertEqual(moves[0].amount, 3_000)
  }

  func testCoverAllOverspendingSingleBatch() async throws {
    let debtor = BudgetCategory(name: "Blown", planned: 10_000, spent: 13_000)
    let donor = BudgetCategory(name: "Calm", planned: 10_000, spent: 5_000)
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, outbox) = try await seedStore(dir: dir, month: monthWith([debtor, donor]))
    let base = outbox.pending.count
    let moves = await store.coverAllOverspending()
    XCTAssertEqual(moves.map(\.amount).reduce(0, +), 3_000)
    let cats = await store.month.groups.flatMap(\.categories)
    XCTAssertFalse(cats.first(where: { $0.id == debtor.id })?.isOverspent == true)
    // One batch: one .plan envelope per touched category (2), one write.
    XCTAssertEqual(outbox.pending.count - base, 2)
  }

  // MARK: - Apply waterfall

  func testApplyWaterfallSingleBatch() async throws {
    let a = BudgetCategory(name: "A", planned: 0)
    let b = BudgetCategory(name: "B", planned: 1_000)
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, outbox) = try await seedStore(dir: dir, month: monthWith([a, b]))
    let base = outbox.pending.count
    let touched = await store.applyWaterfall([
      EnvelopeMath.WaterfallAllocation(categoryID: a.id, amount: 5_000, bucket: .targets),
      EnvelopeMath.WaterfallAllocation(categoryID: b.id, amount: 2_000, bucket: .lastMonth),
      EnvelopeMath.WaterfallAllocation(categoryID: UUID(), amount: 9_000, bucket: .average),
    ])
    XCTAssertEqual(touched, 2, "unknown ids skipped")
    let cats = await store.month.groups.flatMap(\.categories)
    XCTAssertEqual(cats.first(where: { $0.id == a.id })?.planned, 5_000)
    XCTAssertEqual(cats.first(where: { $0.id == b.id })?.planned, 3_000)
    XCTAssertEqual(outbox.pending.count - base, 2, "one envelope per touched category")
  }

  func testTargetNeedsWaterfallRoundTrip() async throws {
    let groceries = BudgetCategory(name: "Groceries", planned: 5_000)
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: monthWith([groceries]))
    await store.setFundState(
      categoryID: groceries.id, isFund: true, targetAmount: 40_000,
      cadence: .monthly, behavior: .refillUpTo)
    let needs = await store.targetNeeds(now: noon(2026, 1, 15), calendar: utc)
    XCTAssertEqual(needs.count, 1)
    // planned 5k counts twice: 5k carry-in toward the cap + 5k funded.
    XCTAssertEqual(needs[0].funded, 5_000)
    XCTAssertEqual(needs[0].behind, 35_000)
    let snap = await store.month
    let allocs = EnvelopeMath.waterfall(
      month: snap, needs: needs, available: 35_000)
    XCTAssertEqual(allocs.map(\.amount).reduce(0, +), 35_000)
    _ = await store.applyWaterfall(allocs)
    let after = await store.month
    let left = EnvelopeMath.leftToAssign(after)
    XCTAssertEqual(left, after.plannedIncome - 40_000)
  }

  func testSetAsideAndByDateLanesConverge() async throws {
    // setAside: stacks against this month's plan, ignores the balance.
    let stack = BudgetCategory(name: "Stack", planned: 10_000, spent: 0)
    // byDate: paces the dated total; assigning the share zeroes behind.
    let dated = BudgetCategory(name: "Dated", planned: 0, spent: 0)
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: monthWith([stack, dated]))
    await store.setFundState(
      categoryID: stack.id, isFund: true, targetAmount: 15_000,
      cadence: .monthly, behavior: .setAsideAnother)
    await store.setFundState(
      categoryID: dated.id, isFund: true, targetAmount: 72_000,
      cadence: .monthly, behavior: .byDate,
      targetDate: noon(2026, 6, 1))
    let needs = await store.targetNeeds(now: noon(2026, 1, 15), calendar: utc)
    let byID = Dictionary(uniqueKeysWithValues: needs.map { ($0.categoryID, $0) })
    // Stack: 150 target, 100 planned → 50 behind (balance ignored).
    XCTAssertEqual(byID[stack.id]?.behind, 5_000)
    // Dated: Jan..Jun = 6 months → 120 share, nothing planned yet.
    XCTAssertEqual(byID[dated.id]?.behind, 12_000)
    // Assign both shares: both lanes read zero behind (converged).
    _ = await store.applyWaterfall([
      EnvelopeMath.WaterfallAllocation(
        categoryID: stack.id, amount: 5_000, bucket: .targets),
      EnvelopeMath.WaterfallAllocation(
        categoryID: dated.id, amount: 12_000, bucket: .dueWeek),
    ])
    let again = await store.targetNeeds(now: noon(2026, 1, 15), calendar: utc)
    let againByID = Dictionary(uniqueKeysWithValues: again.map { ($0.categoryID, $0) })
    XCTAssertEqual(againByID[stack.id]?.behind, 0)
    XCTAssertEqual(againByID[dated.id]?.behind, 0)
  }

  // MARK: - FundState target fields

  func testSetFundStateTargetFields() async throws {
    let cat = BudgetCategory(name: "Ins", planned: 0)
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, outbox) = try await seedStore(dir: dir, month: monthWith([cat]))
    let due = noon(2026, 6, 1)
    await store.setFundState(
      categoryID: cat.id, isFund: true, targetAmount: 72_000,
      cadence: .monthly, behavior: .byDate, targetDate: due)
    let rowOpt = await store.fundState(for: cat.id)
    let row = try XCTUnwrap(rowOpt)
    XCTAssertEqual(row.behavior, .byDate)
    XCTAssertEqual(row.targetDate, due)
    XCTAssertEqual(row.effectiveDueDate, due)
    // No-op re-flag enqueues nothing.
    let base = outbox.pending.count
    await store.setFundState(
      categoryID: cat.id, isFund: true, targetAmount: 72_000,
      cadence: .monthly, behavior: .byDate, targetDate: due)
    XCTAssertEqual(outbox.pending.count, base)
    // Unmake keeps target history.
    await store.setFundState(categoryID: cat.id, isFund: false)
    let keptOpt = await store.fundState(for: cat.id)
    let kept = try XCTUnwrap(keptOpt)
    XCTAssertFalse(kept.isFund)
    XCTAssertEqual(kept.behavior, .byDate)
    XCTAssertEqual(kept.targetAmount, 72_000)
  }

  /// P1 regression: the legacy fund editor path (target/due/favorite only —
  /// `MonthlyPlanView` fund sheet) must never wipe plan-01 target fields it
  /// doesn't know; only the explicit `setFundTargetFields` clears them.
  func testLegacySavePreservesTargetFields() async throws {
    let cat = BudgetCategory(name: "Ins", planned: 0)
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, outbox) = try await seedStore(dir: dir, month: monthWith([cat]))
    let due = noon(2026, 6, 1)
    await store.setFundState(
      categoryID: cat.id, isFund: true, targetAmount: 72_000,
      cadence: .monthly, behavior: .byDate, targetDate: due,
      weeklyAmount: 4_000)

    // Legacy-path save (exactly what the current fund sheet sends): new
    // target fields unknown to it, so they must survive intact.
    let base = outbox.pending.count
    await store.setFundState(
      categoryID: cat.id, isFund: true, targetAmount: 80_000,
      dueDate: nil, isFavorite: true)
    XCTAssertEqual(outbox.pending.count, base + 1, "legacy edit still enqueues its own write")
    let keptOpt = await store.fundState(for: cat.id)
    let kept = try XCTUnwrap(keptOpt)
    XCTAssertEqual(kept.targetAmount, 80_000, "legacy fields still overwrite")
    XCTAssertEqual(kept.cadence, .monthly)
    XCTAssertEqual(kept.behavior, .byDate)
    XCTAssertEqual(kept.targetDate, due)
    XCTAssertEqual(kept.weeklyAmount, 4_000)

    // Explicit clear API wipes exactly the four fields (nil clears) and
    // nothing else; a second identical clear is a no-op.
    await store.setFundTargetFields(
      categoryID: cat.id, cadence: nil, behavior: nil,
      targetDate: nil, weeklyAmount: nil)
    let clearedOpt = await store.fundState(for: cat.id)
    let cleared = try XCTUnwrap(clearedOpt)
    XCTAssertNil(cleared.cadence)
    XCTAssertNil(cleared.behavior)
    XCTAssertNil(cleared.targetDate)
    XCTAssertNil(cleared.weeklyAmount)
    XCTAssertEqual(cleared.targetAmount, 80_000, "legacy fields untouched by the clear")
    XCTAssertTrue(cleared.isFund, "flag untouched by the clear")
    let base2 = outbox.pending.count
    await store.setFundTargetFields(
      categoryID: cat.id, cadence: nil, behavior: nil,
      targetDate: nil, weeklyAmount: nil)
    XCTAssertEqual(outbox.pending.count, base2, "identical clear enqueues nothing")

    // Guards: unknown categories and negative weekly amounts refuse.
    let base3 = outbox.pending.count
    await store.setFundTargetFields(
      categoryID: UUID(), cadence: .weekly, behavior: .setAsideAnother,
      targetDate: nil, weeklyAmount: 100)
    await store.setFundTargetFields(
      categoryID: cat.id, cadence: .weekly, behavior: .setAsideAnother,
      targetDate: nil, weeklyAmount: -1)
    XCTAssertEqual(outbox.pending.count, base3)
    let untouchedOpt = await store.fundState(for: cat.id)
    XCTAssertNil(try XCTUnwrap(untouchedOpt).cadence)
  }

  // MARK: - Rollover carry choices

  func testRolloverCarryChoices() async throws {
    let pos = BudgetCategory(name: "Pos", planned: 10_000, spent: 8_000, carryover: true) // +2k
    let debt = BudgetCategory(name: "Debt", planned: 10_000, spent: 25_000, carryover: true) // −15k
    let plain = BudgetCategory(name: "Plain", planned: 10_000, spent: 5_000) // +5k, no flag
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir, month: monthWith([pos, debt, plain]))

    // Legacy default: only the positive carryover leftover carries.
    let legacy = await MonthStore.previewRollover(source: store, newMonthKey: "2027-01")
    XCTAssertEqual(legacy.carried.map(\.categoryID), [pos.id])

    // Explicit choices: debt bites, plain carries by choice.
    let preview = await MonthStore.previewRollover(
      source: store, newMonthKey: "2027-01",
      choices: [debt.id: .carryNegative, plain.id: .carryPositive])
    let byID = Dictionary(uniqueKeysWithValues: preview.carried.map { ($0.categoryID, $0) })
    XCTAssertEqual(byID[pos.id]?.amount, 2_000)
    XCTAssertEqual(byID[debt.id]?.amount, -15_000)
    XCTAssertEqual(byID[debt.id]?.mode, .carryNegative)
    XCTAssertEqual(byID[plain.id]?.amount, 5_000)
  }

  // MARK: - Autopilot presets

  func testAutopilotPresets() {
    let id = UUID()
    let upTo = TargetMath.upToPreset(id: id, cap: 30_000)
    XCTAssertEqual(upTo.behavior, .refillUpTo)
    XCTAssertEqual(upTo.targetAmount, 30_000)

    let biweekly = TargetMath.biweeklyPreset(id: id, amount: 1_000)
    XCTAssertEqual(biweekly.cadence, .custom(days: 14))
    XCTAssertEqual(biweekly.weeklyAmount, 1_000)
    XCTAssertEqual(biweekly.behavior, .setAsideAnother)
    // January has 31 days → ceil(31/14) = 3 periods.
    let biweeklyNeed = TargetMath.need(
      for: biweekly, categoryID: id, now: noon(2026, 1, 15), calendar: utc)
    XCTAssertEqual(biweeklyNeed.needThisMonth, 3_000)
    XCTAssertEqual(biweeklyNeed.behind, 3_000)

    let avg = TargetMath.averagePreset(id: id, lastThreeMonthsSpent: [9_000, 12_000, 9_000])
    XCTAssertEqual(avg.targetAmount, 10_000)
    XCTAssertEqual(avg.behavior, .setAsideAnother)
    XCTAssertEqual(
      TargetMath.averagePreset(id: id, lastThreeMonthsSpent: []).targetAmount, 0)
  }

  // MARK: - Review fixes: real month lengths, sane fallbacks, tolerance

  func testCustomUsesRealMonthLength() {
    // Same 14-day cadence, different months: 31-day January holds 3
    // periods, 28-day February 2026 holds 2.
    let state = FundState(
      id: UUID(), isFund: true, targetAmount: 1_000,
      cadence: .custom(days: 14), behavior: .setAsideAnother,
      weeklyAmount: 1_000)
    let jan = TargetMath.need(
      for: state, categoryID: state.id, now: noon(2026, 1, 15), calendar: utc)
    XCTAssertEqual(jan.needThisMonth, 3_000)
    let feb = TargetMath.need(
      for: state, categoryID: state.id, now: noon(2026, 2, 15), calendar: utc)
    XCTAssertEqual(feb.needThisMonth, 2_000)
  }

  func testCustomDegenerateDaysClampsToOnePeriod() {
    // Hand-built days <= 0 (the decoder never produces these) must not
    // trap or explode: exactly one period, gross ≈ target.
    for days in [0, -7] {
      let state = FundState(
        id: UUID(), isFund: true, targetAmount: 9_000,
        cadence: .custom(days: days), behavior: .setAsideAnother,
        weeklyAmount: 1_000)
      let need = TargetMath.need(
        for: state, categoryID: state.id, now: noon(2026, 1, 15), calendar: utc)
      XCTAssertEqual(need.needThisMonth, 1_000, "days=\(days)")
    }
    // Missing per-period amount spreads the target instead of demanding
    // the full target per period.
    let noAmount = FundState(
      id: UUID(), isFund: true, targetAmount: 9_000,
      cadence: .custom(days: 14), behavior: .setAsideAnother)
    let jan = TargetMath.need(
      for: noAmount, categoryID: noAmount.id, now: noon(2026, 1, 15), calendar: utc)
    XCTAssertEqual(jan.needThisMonth, 9_000, "ceil(9_000/3) * 3")
    let feb = TargetMath.need(
      for: noAmount, categoryID: noAmount.id, now: noon(2026, 2, 15), calendar: utc)
    XCTAssertEqual(feb.needThisMonth, 9_000, "ceil(9_000/2) * 2")
  }

  func testWeeklyWithoutAmountSpreadsTarget() {
    // $300 target, no per-week amount, Jan 15 → 3 weeks left: per-week
    // falls back to ceil(300/3) = $100, gross ≈ target — never 3× target.
    let state = FundState(
      id: UUID(), isFund: true, targetAmount: 30_000,
      cadence: .weekly, behavior: .setAsideAnother)
    let need = TargetMath.need(
      for: state, categoryID: state.id, now: noon(2026, 1, 15), calendar: utc)
    XCTAssertEqual(need.needThisMonth, 30_000)
    // Explicit per-week amounts still multiply out.
    let explicit = FundState(
      id: UUID(), isFund: true, targetAmount: 30_000,
      cadence: .weekly, behavior: .setAsideAnother, weeklyAmount: 10_000)
    XCTAssertEqual(
      TargetMath.need(for: explicit, categoryID: explicit.id,
                      now: noon(2026, 1, 15), calendar: utc).needThisMonth,
      30_000)
  }

  func testByDateSpentSensitivity() {
    // $720 due Jun 1, $600 saved at month start (Jan 15 → 6 months):
    // pace is $20/mo. Mid-month spending that drops savings to $500
    // raises the share — the envelope is read live.
    let state = FundState(
      id: UUID(), isFund: true, targetAmount: 72_000,
      cadence: .monthly, behavior: .byDate,
      targetDate: noon(2026, 6, 1))
    let calm = TargetMath.need(
      for: state, categoryID: state.id,
      carryIn: 60_000, fundedThisMonth: 0,
      now: noon(2026, 1, 15), calendar: utc)
    XCTAssertEqual(calm.needThisMonth, 2_000)
    let spent = TargetMath.need(
      for: state, categoryID: state.id,
      carryIn: 60_000, fundedThisMonth: 0, savedSoFar: 50_000,
      now: noon(2026, 1, 15), calendar: utc)
    XCTAssertEqual(spent.needThisMonth, 3_667, "ceil(22_000/6)")
    XCTAssertGreaterThan(spent.needThisMonth, calm.needThisMonth)
  }

  func testByDateDatelessFundsFullRemainingNow() {
    // No date → nothing to pace against: the whole outstanding total is
    // due this month by construction (documented in TargetMath.need).
    let state = FundState(
      id: UUID(), isFund: true, targetAmount: 72_000,
      cadence: .monthly, behavior: .byDate)
    let need = TargetMath.need(
      for: state, categoryID: state.id,
      carryIn: 12_000, fundedThisMonth: 0,
      now: noon(2026, 1, 15), calendar: utc)
    XCTAssertEqual(need.needThisMonth, 60_000)
    XCTAssertEqual(need.behind, 60_000)
  }

  func testMismatchedTargetFieldsDecodeTolerant() throws {
    // Type-mismatched targetDate/weeklyAmount (newer schema) must read as
    // nil — like cadence/behavior — never fail the row, let alone the file.
    let json = """
      {"id":"\(UUID().uuidString)","isFund":true,"targetAmount":50000,
       "targetDate":true,"weeklyAmount":"weekly",
       "isFavorite":false,"tombstone":false,"updatedAt":725846400.0}
      """.data(using: .utf8)!
    let row = try JSONDecoder().decode(FundState.self, from: json)
    XCTAssertTrue(row.isFund)
    XCTAssertNil(row.targetDate)
    XCTAssertNil(row.weeklyAmount)
  }

  func testDuplicateNeedIDsKeepMaxBehind() {
    let cat = BudgetCategory(name: "T", planned: 0)
    let month = monthWith([cat])
    let needs = [
      TargetNeed(categoryID: cat.id, needThisMonth: 1_000, priority: 2),
      TargetNeed(categoryID: cat.id, needThisMonth: 9_000, priority: 2),
    ]
    // Must not trap on the duplicate key; the largest behind wins.
    let allocs = EnvelopeMath.waterfall(month: month, needs: needs, available: 20_000)
    XCTAssertEqual(allocs.count, 1)
    XCTAssertEqual(allocs[0].amount, 9_000)
    XCTAssertEqual(allocs[0].bucket, .targets)
  }

  func testCoverSuggestionsNeverTapIncome() {
    let debtor = BudgetCategory(name: "Blown", planned: 10_000, spent: 13_000) // −3k
    // Income-group leftover (+5k remaining) is money IN, not assignable cash.
    let incomeCat = BudgetCategory(name: "Salary", planned: 10_000, spent: 5_000)
    let donor = BudgetCategory(name: "Calm", planned: 10_000, spent: 5_000) // +5k
    let month = BudgetMonth(monthKey: "2026-12", groups: [
      CategoryGroup(name: "Income", categories: [incomeCat]),
      CategoryGroup(name: "Spending", categories: [debtor, donor]),
    ])
    let moves = EnvelopeMath.coverSuggestions(month: month)
    XCTAssertEqual(moves.count, 1)
    XCTAssertEqual(moves[0].to, debtor.id)
    XCTAssertEqual(moves[0].from, donor.id, "income must never donate")
    XCTAssertEqual(moves[0].amount, 3_000)
  }

  func testAmountBucketsFundBiggestWantFirst() {
    // Partial cap: available covers only the first of two bills.
    let big = BudgetCategory(name: "Big", planned: 0)
    let small = BudgetCategory(name: "Small", planned: 0)
    let month = monthWith([big, small])
    let allocs = EnvelopeMath.waterfall(
      month: month, scheduledBills: [small.id: 1_000, big.id: 5_000],
      available: 3_000)
    XCTAssertEqual(allocs.count, 1)
    XCTAssertEqual(allocs[0].categoryID, big.id)
    XCTAssertEqual(allocs[0].amount, 3_000)
    XCTAssertEqual(allocs[0].bucket, .bills)
    // Same shape for the other amount-driven lanes.
    let cc = EnvelopeMath.waterfall(
      month: month, ccUnderfunded: [small.id: 1_000, big.id: 5_000],
      available: 3_000)
    XCTAssertEqual(cc.map(\.categoryID), [big.id])
    let last = EnvelopeMath.waterfall(
      month: month, lastMonthAssigned: [small.id: 1_000, big.id: 5_000],
      available: 3_000)
    XCTAssertEqual(last.map(\.categoryID), [big.id])
    let avg = EnvelopeMath.waterfall(
      month: month, averageSpent: [small.id: 1_000, big.id: 5_000],
      available: 3_000)
    XCTAssertEqual(avg.map(\.categoryID), [big.id])
  }
}
