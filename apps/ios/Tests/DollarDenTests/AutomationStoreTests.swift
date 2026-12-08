import Foundation
import XCTest

@testable import DollarDen

/// Plan 02 store hooks: template notes → preview → apply, rule drafts,
/// schedule rail, and rollover carry-forward.
final class AutomationStoreTests: XCTestCase {
  private func makeStore(monthKey: String = "2026-12") async -> (BudgetStore, URL) {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
    try! FileManager.default.createDirectory(
      at: dir, withIntermediateDirectories: true)
    let outbox = await MainActor.run { OutboxStore(directory: dir) }
    let store = await MainActor.run {
      BudgetStore(monthKey: monthKey, directory: dir, outbox: outbox)
    }
    return (store, dir)
  }

  func testTemplateNotePreviewAndApply() async {
    let (store, dir) = await makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    let cat = await MainActor.run { () -> UUID in
      let gid = store.addGroup(name: "Bills")!
      let cid = store.addCategory(groupID: gid, name: "Internet")!
      store.setPlannedIncome(100000)
      store.setGoalDef(categoryID: cid, note: "#template 50")
      return cid
    }
    let rows = await MainActor.run {
      store.templateAssignments(mode: .applyOnlyZeros)
    }
    XCTAssertEqual(rows.count, 1)
    XCTAssertEqual(rows[0].previousPlanned, 0)
    XCTAssertEqual(rows[0].proposed, 5000)
    let changed = await MainActor.run { store.applyTemplates(rows) }
    XCTAssertEqual(changed, 1)
    let planned = await MainActor.run {
      store.month.groups.flatMap(\.categories).first(where: { $0.id == cat })?.planned
    }
    XCTAssertEqual(planned, 5000)
  }

  func testDraftRuleFromTransaction() async {
    let (store, dir) = await makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    await MainActor.run {
      let gid = store.addGroup(name: "Food")!
      let cid = store.addCategory(groupID: gid, name: "Groceries")!
      let tx = BudgetTransaction(
        date: Date(), payee: "WHOLEFDS MKT", categoryID: cid,
        amountCents: 1200, importedName: "WHOLEFDS MKT")
      let draft = store.draftRule(from: tx)
      XCTAssertEqual(draft.stage, .pre)
      XCTAssertTrue(draft.conditions.contains(where: {
        $0.field == .importedPayee && $0.op == .is
      }))
      XCTAssertTrue(draft.actions.contains(where: {
        $0.kind == .setCategory && $0.value == cid.uuidString
      }))
      _ = store.addRule(draft)
      // Same draft twice never duplicates (deterministic id upsert).
      _ = store.addRule(draft)
      XCTAssertEqual(store.liveRules.count, 1)
      store.deleteRule(id: draft.id)
      XCTAssertTrue(store.liveRules.isEmpty)
    }
  }

  func testScheduleRailStatuses() async {
    let (store, _) = await makeStore()
    let now: Date = {
      var comps = DateComponents()
      comps.year = 2026
      comps.month = 12
      comps.day = 8
      comps.hour = 12
      return Calendar(identifier: .gregorian).date(from: comps)!
    }()
    await MainActor.run {
      _ = store.addSchedule(RecurSchedule(
        name: "Past", start: now, amountCents: 100,
        postsTransaction: false,
        nextDate: Calendar(identifier: .gregorian).date(
          byAdding: .day, value: -5, to: now)))
      _ = store.addSchedule(RecurSchedule(
        name: "Future", start: now, amountCents: 100,
        postsTransaction: false,
        nextDate: Calendar(identifier: .gregorian).date(
          byAdding: .day, value: 9, to: now)))
      let rail = store.scheduleStatuses(now: now)
      XCTAssertEqual(rail.count, 2)
      XCTAssertTrue(rail.contains(where: { $0.status == .missed }))
      XCTAssertTrue(rail.contains(where: { $0.status == .upcoming }))
    }
  }

  // MARK: - P1-6 sync convergence

  func testRuleTombstoneResurrectAndStaleTie() async {
    let (store, dir) = await makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    let base = BudgetRule(
      name: "r", stage: .standard, conditionsOp: .all,
      conditions: [], actions: [RuleAction(kind: .setNotes, value: "x")],
      updatedAt: Date())
    await MainActor.run {
      XCTAssertEqual(
        try! store.applyRemoteBatch(
          [("2026-12", .rule(base))], monthKey: "2026-12"),
        1)
      XCTAssertEqual(store.liveRules.count, 1)
      // Newer tombstone deletes.
      var buried = base
      buried.tombstone = true
      buried.updatedAt = base.updatedAt.addingTimeInterval(60)
      XCTAssertEqual(
        try! store.applyRemoteBatch(
          [("2026-12", .rule(buried))], monthKey: "2026-12"),
        1)
      XCTAssertTrue(store.liveRules.isEmpty)
      // Stale live version (older than the tombstone) cannot resurrect.
      XCTAssertEqual(
        try! store.applyRemoteBatch(
          [("2026-12", .rule(base))], monthKey: "2026-12"),
        0)
      XCTAssertTrue(store.liveRules.isEmpty)
      // Same-clock re-delivery is a tie → no-op.
      XCTAssertEqual(
        try! store.applyRemoteBatch(
          [("2026-12", .rule(buried))], monthKey: "2026-12"),
        0)
      // Strictly newer edit resurrects.
      var revived = buried
      revived.tombstone = false
      revived.updatedAt = buried.updatedAt.addingTimeInterval(60)
      XCTAssertEqual(
        try! store.applyRemoteBatch(
          [("2026-12", .rule(revived))], monthKey: "2026-12"),
        1)
      XCTAssertEqual(store.liveRules.count, 1)
    }
  }

  func testClosedMonthRejectsNewEnvelopes() async {
    let (store, dir) = await makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    await MainActor.run {
      store.setClosedFlag(true)
      let rule = BudgetRule(
        name: "r", stage: .standard, conditionsOp: .all,
        conditions: [], actions: [RuleAction(kind: .setNotes, value: "x")])
      let schedule = RecurSchedule(name: "s", amountCents: 100)
      XCTAssertEqual(
        try! store.applyRemoteBatch(
          [("2026-12", .rule(rule)), ("2026-12", .recurSchedule(schedule))],
          monthKey: "2026-12"),
        0)
      XCTAssertTrue(store.rules.isEmpty)
      XCTAssertTrue(store.schedules.isEmpty)
    }
  }

  // MARK: - P1-6 rollover carry-forward

  private func makeMonthStore(dir: URL) async -> MonthStore {
    let outbox = await MainActor.run { OutboxStore(directory: dir) }
    let client = SyncClient(baseURL: URL(string: "http://localhost:5006")!)
    let engine = await SyncEngine(client: client, outbox: outbox)
    return await MonthStore(directory: dir, outbox: outbox, engine: engine)
  }

  func testRolloverCarriesRulesAndFastForwardsSchedules() async throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(
      at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let coordinator = await makeMonthStore(dir: dir)
    let source = try await coordinator.open("2026-12")
    await MainActor.run {
      _ = source.addRule(BudgetRule(
        name: "r", stage: .standard, conditionsOp: .all,
        conditions: [], actions: [RuleAction(kind: .setNotes, value: "x")]))
      // Stale pointer (November) must fast-forward on clone, not copy dead.
      _ = source.addSchedule(RecurSchedule(
        name: "Internet", frequency: .monthly, start: Date(),
        amountCents: 7999, postsTransaction: true,
        nextDate: Calendar(identifier: .gregorian).date(
          from: DateComponents(year: 2026, month: 11, day: 15))!))
    }
    let draft = try await coordinator.createNextMonth(from: "2026-12")
    await MainActor.run {
      XCTAssertEqual(draft.liveRules.count, 1)
      XCTAssertEqual(draft.liveSchedules.count, 1)
      let cloned = draft.liveSchedules.first!
      // First in-month occurrence (Jan 15), not the dead November pointer.
      XCTAssertEqual(RecurSchedule.dayKey(cloned.nextDate), "2027-01-15")
      XCTAssertEqual(cloned.id, source.liveSchedules.first?.id)
    }
  }
}
