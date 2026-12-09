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

  // MARK: - Fast-forward (P0)

  func testFastForwardToMonth() {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 0)!
    // Stale monthly pointer jumps to the first in-month occurrence.
    var s = RecurSchedule(
      name: "s", start: day("2026-10-15"),
      nextDate: day("2026-10-15"))
    s.fastForward(to: day("2026-12-01"), calendar: cal)
    XCTAssertEqual(RecurSchedule.dayKey(s.nextDate, calendar: cal), "2026-12-15")
    // Already-current pointers are untouched.
    var fresh = RecurSchedule(
      name: "f", start: day("2026-12-15"),
      nextDate: day("2026-12-15"))
    fresh.fastForward(to: day("2026-12-01"), calendar: cal)
    XCTAssertEqual(RecurSchedule.dayKey(fresh.nextDate, calendar: cal), "2026-12-15")
    // Exhausted schedules stop (end date passed while stale).
    var ended = RecurSchedule(
      name: "e", start: day("2026-10-01"), endDate: day("2026-10-31"),
      nextDate: day("2026-10-01"))
    ended.fastForward(to: day("2026-12-01"), calendar: cal)
    XCTAssertTrue(ended.isExhausted(calendar: cal))
  }

  func testMaterializeFromStalePointer() async {
    let (store, dir) = await makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    let now = day("2026-12-08")
    await MainActor.run {
      // Biweekly from Nov 24: stale pointer lands on Dec 8 → posts once.
      _ = store.addSchedule(RecurSchedule(
        name: "Gym", frequency: .biweekly, start: day("2026-11-24"),
        amountCents: 4500, postsTransaction: true,
        nextDate: day("2026-11-24")))
      XCTAssertEqual(store.materializeSchedules(now: now), 1)
      let sched = store.liveSchedules.first!
      XCTAssertEqual(RecurSchedule.dayKey(sched.nextDate), "2026-12-22")
      XCTAssertEqual(store.transactions.count, 1)
      // Replay posts nothing (deterministic id dedupe).
      XCTAssertEqual(store.materializeSchedules(now: now), 0)
      XCTAssertEqual(store.transactions.count, 1)
    }
  }

  func testRailOnlyAdvancesWithoutPosting() async {
    let (store, dir) = await makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    let now = day("2026-12-08")
    await MainActor.run {
      // Stale rail-only monthly (Oct 15) recovers to the December
      // occurrence instead of showing missed forever.
      _ = store.addSchedule(RecurSchedule(
        name: "Rent", start: day("2026-10-15"), amountCents: 100,
        postsTransaction: false, nextDate: day("2026-10-15")))
      XCTAssertEqual(store.materializeSchedules(now: now), 0)
      XCTAssertTrue(store.transactions.isEmpty)
      let sched = store.liveSchedules.first!
      XCTAssertEqual(RecurSchedule.dayKey(sched.nextDate), "2026-12-15")
      var cal = Calendar(identifier: .gregorian)
      cal.timeZone = TimeZone(secondsFromGMT: 0)!
      XCTAssertEqual(sched.status(now: now, calendar: cal), .upcoming)
    }
  }

  func testCrossDevicePostDedupe() async {
    // Device A posts; the envelope reaches device B; B's materialize must
    // not duplicate (deterministic postID convergence).
    let (storeA, dirA) = await makeStore()
    defer { try? FileManager.default.removeItem(at: dirA) }
    let (storeB, dirB) = await makeStore()
    defer { try? FileManager.default.removeItem(at: dirB) }
    let now = day("2026-12-08")
    let schedule = RecurSchedule(
      name: "Internet", frequency: .monthly, start: day("2026-11-01"),
      amountCents: 7999, postsTransaction: true, nextDate: day("2026-12-01"))
    await MainActor.run {
      _ = storeA.addSchedule(schedule)
      XCTAssertEqual(storeA.materializeSchedules(now: now), 1)
      let posted = storeA.transactions.first!
      // Same schedule, same month on device B; the posted row syncs over.
      _ = storeB.addSchedule(schedule)
      let applied = try! storeB.applyRemoteBatch(
        [("2026-12", .transaction(posted))], monthKey: "2026-12")
      XCTAssertEqual(applied, 1)
      XCTAssertEqual(storeB.materializeSchedules(now: now), 0)
      XCTAssertEqual(storeB.transactions.count, 1)
      XCTAssertEqual(storeB.transactions.first?.id, posted.id)
    }
  }

  func testSinglePipelineNoDoubleAppend() async {
    // P1-3: a linked rule whose conditions match must apply exactly once
    // per stage (append-notes is not idempotent — the old double pass
    // wrote the tag twice).
    let (store, dir) = await makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    let now = day("2026-12-08")
    await MainActor.run {
      let linkID = UUID()
      _ = store.addRule(BudgetRule(
        id: linkID, name: "tagger", stage: .standard, conditionsOp: .all,
        conditions: [],
        actions: [RuleAction(kind: .appendNotes, value: "#auto")]))
      _ = store.addSchedule(RecurSchedule(
        name: "Gym", ruleID: linkID, frequency: .monthly,
        start: day("2026-12-01"), amountCents: 4500,
        postsTransaction: true, nextDate: day("2026-12-01")))
      XCTAssertEqual(store.materializeSchedules(now: now), 1)
      XCTAssertEqual(store.transactions.first?.note, "#auto")
    }
  }

  func testOccurrencesInMonth() {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 0)!
    let weekly = RecurSchedule(
      name: "w", frequency: .weekly, start: day("2026-12-01"))
    // Dec 2026 Tuesdays: 1, 8, 15, 22, 29.
    XCTAssertEqual(weekly.occurrencesInMonth("2026-12", calendar: cal), 5)
    let monthly = RecurSchedule(
      name: "m", frequency: .monthly, start: day("2026-11-15"))
    XCTAssertEqual(monthly.occurrencesInMonth("2026-12", calendar: cal), 1)
    XCTAssertNil(weekly.occurrencesInMonth("bogus", calendar: cal))
  }

  func testOccurrencesHonorsEndDate() {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 0)!
    // End date before the month: nothing can land in-month.
    let ended = RecurSchedule(
      name: "e", frequency: .weekly, start: day("2026-10-01"),
      endDate: day("2026-11-30"), nextDate: day("2026-11-24"))
    XCTAssertEqual(ended.occurrencesInMonth("2026-12", calendar: cal), 0)
    // End date mid-month trims the tail (Dec 15+ past the Dec 10 end).
    let trimmed = RecurSchedule(
      name: "t", frequency: .weekly, start: day("2026-12-01"),
      endDate: day("2026-12-10"), nextDate: day("2026-12-01"))
    XCTAssertEqual(trimmed.occurrencesInMonth("2026-12", calendar: cal), 2)
  }

  func testOccurrencesRemainingBasedMax() {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 0)!
    // Weekly from 2y ago with 100 of 200 posted: the full in-month count
    // (5) survives — the old `occurrenceCount + stepped` indexing from
    // `start` double-counted skipped occurrences and returned 0 here.
    let stale = RecurSchedule(
      name: "s", frequency: .weekly, start: day("2024-12-03"),
      maxOccurrences: 200, occurrenceCount: 100,
      nextDate: day("2026-12-01"))
    XCTAssertEqual(stale.occurrencesInMonth("2026-12", calendar: cal), 5)
    // Hitting the max mid-loop stops: 2 remaining of 5 in-month.
    let capped = RecurSchedule(
      name: "c", frequency: .weekly, start: day("2026-12-01"),
      maxOccurrences: 102, occurrenceCount: 100,
      nextDate: day("2026-12-01"))
    XCTAssertEqual(capped.occurrencesInMonth("2026-12", calendar: cal), 2)
    // Exhausted up front → 0 without walking.
    let done = RecurSchedule(
      name: "d", frequency: .weekly, start: day("2026-12-01"),
      maxOccurrences: 100, occurrenceCount: 100,
      nextDate: day("2026-12-01"))
    XCTAssertEqual(done.occurrencesInMonth("2026-12", calendar: cal), 0)
  }

  func testLinkedPlusUnlinkedEachAppliesOnce() async {
    // A schedule linked to rule L (appends #auto) plus an unlinked rule U
    // (appends #done) that also matches the posted row: each fires exactly
    // once — the linked-first pass must not double-apply L, and U still
    // runs in the general pass.
    let (store, dir) = await makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    let now = day("2026-12-08")
    await MainActor.run {
      let linkID = UUID()
      _ = store.addRule(BudgetRule(
        id: linkID, name: "linker", stage: .standard, conditionsOp: .all,
        conditions: [],
        actions: [RuleAction(kind: .appendNotes, value: "#auto")]))
      _ = store.addRule(BudgetRule(
        name: "other", stage: .standard, conditionsOp: .all,
        conditions: [],
        actions: [RuleAction(kind: .appendNotes, value: "#done")]))
      _ = store.addSchedule(RecurSchedule(
        name: "Gym", ruleID: linkID, frequency: .monthly,
        start: day("2026-12-01"), amountCents: 4500,
        postsTransaction: true, nextDate: day("2026-12-01")))
      XCTAssertEqual(store.materializeSchedules(now: now), 1)
      // Linked first, then the general pass — one tag each, in order.
      XCTAssertEqual(store.transactions.first?.note, "#auto #done")
    }
  }

  func testScheduleTemplateUsesMonthlyCount() async {
    // P2: a weekly schedule contributes its in-month postings, not one amount.
    let (store, dir) = await makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    let cat = await MainActor.run { () -> UUID in
      let gid = store.addGroup(name: "Bills")!
      let cid = store.addCategory(groupID: gid, name: "Groceries")!
      _ = store.addSchedule(RecurSchedule(
        name: "Groceries run", frequency: .weekly, start: day("2026-12-01"),
        amountCents: 10000, postsTransaction: false,
        nextDate: day("2026-12-01")))
      store.setGoalDef(
        categoryID: cid, note: "#template schedule Groceries run")
      store.setPlannedIncome(1000000)
      return cid
    }
    let rows = await MainActor.run {
      store.templateAssignments(mode: .overwrite)
    }
    XCTAssertEqual(rows.count, 1)
    // 5 Tuesdays in December 2026 × $100.
    XCTAssertEqual(rows.first?.proposed, 50000)
    _ = cat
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
