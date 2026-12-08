import Foundation
import XCTest

@testable import DollarDen

/// Plan 02 §3: schedule cadence math, rail statuses, idempotent
/// materialize-on-open (no dupes across replays), and sync convergence.
final class RecurScheduleTests: XCTestCase {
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

  private func day(_ s: String) -> Date {
    let parts = s.split(separator: "-").compactMap { Int($0) }
    var comps = DateComponents()
    comps.year = parts[0]
    comps.month = parts[1]
    comps.day = parts[2]
    comps.hour = 12
    return Calendar(identifier: .gregorian).date(from: comps)!
  }

  // MARK: - Cadence

  func testMonthlyAdvance() {
    let next = RecurSchedule.nextOccurrence(
      after: day("2026-12-01"), frequency: .monthly, interval: 1,
      skipWeekend: false, calendar: Calendar(identifier: .gregorian))
    XCTAssertEqual(RecurSchedule.dayKey(next), "2027-01-01")
  }

  func testSkipWeekendPushesToFriday() {
    // 2026-12-05 is a Saturday.
    let out = RecurSchedule.adjustWeekend(
      day("2026-12-05"), skipWeekend: true,
      calendar: Calendar(identifier: .gregorian))
    XCTAssertEqual(RecurSchedule.dayKey(out), "2026-12-04")
  }

  func testStatuses() {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 0)!
    let now = day("2026-12-08")
    XCTAssertEqual(
      RecurSchedule(name: "a", start: now, nextDate: day("2027-01-01")).status(
        now: now, calendar: cal),
      .upcoming)
    XCTAssertEqual(
      RecurSchedule(name: "b", start: now, nextDate: day("2026-12-08")).status(
        now: now, calendar: cal),
      .due)
    XCTAssertEqual(
      RecurSchedule(name: "c", start: now, nextDate: day("2026-12-01")).status(
        now: now, calendar: cal),
      .missed)
  }

  // MARK: - Materialize

  func testMaterializePostsOnceNoDupes() async {
    let (store, dir) = await makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    let cat = await MainActor.run { () -> UUID in
      let gid = store.addGroup(name: "Bills")!
      return store.addCategory(groupID: gid, name: "Internet")!
    }
    let now = day("2026-12-08")
    await MainActor.run {
      _ = store.addSchedule(RecurSchedule(
        name: "Internet", frequency: .monthly, start: day("2026-11-01"),
        amountCents: 7999, categoryID: cat, postsTransaction: true,
        nextDate: day("2026-12-01")))
    }
    let first = await MainActor.run { store.materializeSchedules(now: now) }
    XCTAssertEqual(first, 1)
    let second = await MainActor.run { store.materializeSchedules(now: now) }
    XCTAssertEqual(second, 0)
    let count = await MainActor.run {
      store.transactions.filter { $0.payee == "Internet" }.count
    }
    XCTAssertEqual(count, 1)
    // The posted row is categorized and the schedule advanced past today.
    await MainActor.run {
      let posted = store.transactions.first(where: { $0.payee == "Internet" })!
      XCTAssertEqual(posted.categoryID, cat)
      XCTAssertEqual(posted.amountCents, 7999)
      let sched = store.liveSchedules.first!
      XCTAssertTrue(sched.nextDate > now)
    }
  }

  func testRailOnlyScheduleNeverPosts() async {
    let (store, dir) = await makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    let now = day("2026-12-08")
    await MainActor.run {
      _ = store.addSchedule(RecurSchedule(
        name: "Rent?", start: day("2026-12-01"), amountCents: 100,
        postsTransaction: false, nextDate: day("2026-12-01")))
      XCTAssertEqual(store.materializeSchedules(now: now), 0)
      XCTAssertTrue(store.transactions.isEmpty)
      let rail = store.scheduleStatuses(now: now)
      XCTAssertEqual(rail.count, 1)
      XCTAssertEqual(rail[0].status, .missed)
    }
  }

  func testClosedMonthPostsNothing() async {
    let (store, dir) = await makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    let now = day("2026-12-08")
    await MainActor.run {
      _ = store.addSchedule(RecurSchedule(
        name: "Internet", start: day("2026-12-01"), amountCents: 100,
        postsTransaction: true, nextDate: day("2026-12-01")))
      store.setClosedFlag(true)
      XCTAssertEqual(store.materializeSchedules(now: now), 0)
      XCTAssertTrue(store.transactions.isEmpty)
    }
  }

  func testScheduleSyncRoundTrip() async {
    let (store, dir) = await makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    let row = RecurSchedule(
      name: "Internet", frequency: .monthly, start: day("2026-12-01"),
      amountCents: 7999, postsTransaction: true, nextDate: day("2026-12-01"))
    await MainActor.run {
      _ = store.addSchedule(row)
      // Remote newer version wins LWW.
      var newer = row
      newer.amountCents = 8999
      newer.updatedAt = Date().addingTimeInterval(60)
      let applied = try! store.applyRemoteBatch(
        [("2026-12", .recurSchedule(newer))], monthKey: "2026-12")
      XCTAssertEqual(applied, 1)
      XCTAssertEqual(store.liveSchedules.first?.amountCents, 8999)
      // Stale re-delivery is a no-op.
      let again = try! store.applyRemoteBatch(
        [("2026-12", .recurSchedule(row))], monthKey: "2026-12")
      XCTAssertEqual(again, 0)
    }
  }

  func testRuleSyncRoundTrip() async {
    let (store, dir) = await makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    let rule = BudgetRule(
      name: "groceries", stage: .standard, conditionsOp: .all,
      conditions: [RuleCondition(field: .payee, op: .contains, value: "mart")],
      actions: [RuleAction(kind: .setNotes, value: "x")])
    await MainActor.run {
      let applied = try! store.applyRemoteBatch(
        [("2026-12", .rule(rule))], monthKey: "2026-12")
      XCTAssertEqual(applied, 1)
      XCTAssertEqual(store.liveRules.count, 1)
    }
  }
}
