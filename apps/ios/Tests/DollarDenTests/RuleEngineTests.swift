import Foundation
import XCTest

@testable import DollarDen

/// Plan 02 §2: rule stages (pre/default/post), least→most-specific ranking
/// (`is` beats `contains`), payee learning, split-sum enforcement, and the
/// even/proportional split distributors.
final class RuleEngineTests: XCTestCase {
  // MARK: - Harness

  private func makeStore() async -> (BudgetStore, URL) {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
    try! FileManager.default.createDirectory(
      at: dir, withIntermediateDirectories: true)
    let outbox = await MainActor.run { OutboxStore(directory: dir) }
    let store = await MainActor.run {
      BudgetStore(monthKey: "2026-12", directory: dir, outbox: outbox)
    }
    return (store, dir)
  }

  private func tx(
    payee: String, imported: String? = nil, category: UUID? = nil,
    cents: Int = 1000, note: String = "", cleared: Bool = false
  ) -> BudgetTransaction {
    BudgetTransaction(
      date: Date(), payee: payee, categoryID: category, amountCents: cents,
      note: note, cleared: cleared, importedName: imported)
  }

  // MARK: - Stages

  func testPreBeforeDefaultBeforePost() async {
    let (store, dir) = await makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    let cat = await MainActor.run { () -> UUID in
      let gid = store.addGroup(name: "Bills")!
      return store.addCategory(groupID: gid, name: "Internet")!
    }
    // Pre sets the note, default sets the category, post appends a tag.
    let pre = BudgetRule(
      name: "pre", stage: .pre, conditionsOp: .all,
      conditions: [RuleCondition(field: .importedPayee, op: .is, value: "COMCAST")],
      actions: [RuleAction(kind: .setNotes, value: "seen")])
    let def = BudgetRule(
      name: "def", stage: .standard, conditionsOp: .all,
      conditions: [RuleCondition(field: .payee, op: .contains, value: "comcast")],
      actions: [RuleAction(kind: .setCategory, value: cat.uuidString)])
    let post = BudgetRule(
      name: "post", stage: .post, conditionsOp: .all,
      conditions: [RuleCondition(field: .notes, op: .contains, value: "seen")],
      actions: [RuleAction(kind: .appendNotes, value: "#auto")])
    await MainActor.run {
      _ = store.addRule(pre)
      _ = store.addRule(def)
      _ = store.addRule(post)
      store.addTransaction(tx(payee: "COMCAST", imported: "COMCAST"))
    }
    let saved = await MainActor.run { store.transactions.last! }
    XCTAssertEqual(saved.note, "seen #auto")
    XCTAssertEqual(saved.categoryID, cat)
  }

  func testIsBeatsContains() {
    let general = BudgetRule(
      name: "general", stage: .standard, conditionsOp: .all,
      conditions: [RuleCondition(field: .payee, op: .contains, value: "mart")],
      actions: [RuleAction(kind: .setNotes, value: "general")])
    let specific = BudgetRule(
      name: "specific", stage: .standard, conditionsOp: .all,
      conditions: [RuleCondition(field: .payee, op: .is, value: "Kmart")],
      actions: [RuleAction(kind: .setNotes, value: "specific")])
    let ranked = RuleEngine.ranked([general, specific])
    XCTAssertEqual(ranked.map(\.name), ["general", "specific"])
    var t = tx(payee: "Kmart")
    let outcome = RuleEngine.run(
      tx: &t, rules: [general, specific], context: RuleContext())
    XCTAssertEqual(t.note, "specific")
    XCTAssertEqual(outcome.appliedRuleIDs.count, 2)
  }

  func testImportedPayeeVsPayee() {
    let rule = BudgetRule(
      name: "r", stage: .pre, conditionsOp: .all,
      conditions: [RuleCondition(field: .importedPayee, op: .contains, value: "AMZN")],
      actions: [RuleAction(kind: .setNotes, value: "amazon")])
    var t = tx(payee: "Amazon Marketplace", imported: "AMZN MKTP US*123")
    let context = RuleContext()
    XCTAssertTrue(RuleEngine.matches(t, rule: rule, context: context))
    // Canonical-payee condition would not fire on the raw spelling.
    let canon = BudgetRule(
      name: "c", stage: .pre, conditionsOp: .all,
      conditions: [RuleCondition(field: .payee, op: .is, value: "AMZN MKTP US*123")],
      actions: [RuleAction(kind: .setNotes, value: "x")])
    var t2 = tx(payee: "Amazon Marketplace", imported: "AMZN MKTP US*123")
    _ = RuleEngine.run(stage: .pre, tx: &t2, rules: [canon], context: context)
    XCTAssertEqual(t2.note, "")
  }

  func testSetClearedFalseOnOpeningMarkerIsNotReportedApplied() {
    // Opening markers are always cleared (Models normalization undoes a
    // `false` assignment instantly); the engine must not claim the rule
    // applied when nothing changed.
    let rule = BudgetRule(
      name: "unclear", stage: .standard, conditionsOp: .all,
      conditions: [RuleCondition(field: .payee, op: .contains, value: "wallet")],
      actions: [RuleAction(kind: .setCleared, value: "false")])
    var opening = BudgetTransaction(
      date: Date(), payee: "Wallet", amountCents: 1000, cleared: false,
      isOpeningBalance: true)
    XCTAssertTrue(opening.cleared)
    let outcome = RuleEngine.run(tx: &opening, rules: [rule], context: RuleContext())
    XCTAssertTrue(opening.cleared)
    XCTAssertEqual(outcome.appliedRuleIDs, [])
  }

  func testSetSplitAmountRemainderKeepsSum() {
    let a = UUID(), b = UUID()
    var t = tx(payee: "Split", cents: 1000)
    t.splits = [
      TransactionSplit(categoryID: a, amountCents: 700),
      TransactionSplit(categoryID: b, amountCents: 100),
    ]
    let action = RuleAction(
      kind: .setSplitAmount, value: b.uuidString, splitMode: .remainder)
    XCTAssertTrue(RuleEngine.applySplitAmount(action, tx: &t))
    XCTAssertEqual(t.splits?.first(where: { $0.categoryID == a })?.amountCents, 700)
    XCTAssertEqual(t.splits?.first(where: { $0.categoryID == b })?.amountCents, 300)
    // Fixed mode absorbs into the single sibling.
    let fixed = RuleAction(
      kind: .setSplitAmount, value: a.uuidString, splitMode: .fixed, amount: 400)
    XCTAssertTrue(RuleEngine.applySplitAmount(fixed, tx: &t))
    XCTAssertEqual(t.splits?.reduce(0, { $0 + $1.amountCents }), 1000)
    XCTAssertEqual(t.splits?.first(where: { $0.categoryID == a })?.amountCents, 400)
    XCTAssertEqual(t.splits?.first(where: { $0.categoryID == b })?.amountCents, 600)
  }

  func testSplitCapTwentyEnforced() async {
    let (store, dir) = await makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    let kids = (0..<21).map { _ in TransactionSplit(amountCents: 100) }
    await MainActor.run {
      let before = store.transactions.count
      store.addTransaction(BudgetTransaction(
        date: Date(), payee: "Too many", amountCents: 2100, splits: kids))
      XCTAssertEqual(store.transactions.count, before)
    }
  }

  func testDistributeEvenAndProportional() {
    XCTAssertEqual(SplitDistribute.even(total: 100, count: 3), [34, 33, 33])
    XCTAssertEqual(
      SplitDistribute.proportional(total: 100, weights: [1, 1, 1]), [34, 33, 33])
    XCTAssertEqual(
      SplitDistribute.proportional(total: 1000, weights: [1, 3]), [250, 750])
    XCTAssertEqual(SplitDistribute.even(total: 100, count: 0), [])
  }

  func testLearnCategoriesOnRuleFire() async {
    let (store, dir) = await makeStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    let cat = await MainActor.run { () -> UUID in
      let gid = store.addGroup(name: "Food")!
      return store.addCategory(groupID: gid, name: "Groceries")!
    }
    await MainActor.run {
      _ = store.addRule(BudgetRule(
        name: "groceries", stage: .standard, conditionsOp: .all,
        conditions: [RuleCondition(field: .importedPayee, op: .contains, value: "WHOLEFDS")],
        actions: [RuleAction(kind: .setCategory, value: cat.uuidString)]))
      store.addTransaction(tx(payee: "WHOLEFDS MKT", imported: "WHOLEFDS MKT"))
    }
    let learned = await MainActor.run { () -> UUID? in
      let saved = store.transactions.last!
      XCTAssertEqual(saved.categoryID, cat)
      return store.payees.first(where: { $0.id == saved.payeeID })?.defaultCategoryID
    }
    XCTAssertEqual(learned, cat)
  }

  func testFormulaSplitAction() {
    let a = UUID(), b = UUID()
    var t = tx(payee: "Split", cents: 1000)
    t.splits = [
      TransactionSplit(categoryID: a, amountCents: 500),
      TransactionSplit(categoryID: b, amountCents: 500),
    ]
    var half = RuleAction(
      kind: .setSplitAmount, value: a.uuidString, splitMode: .formula)
    half.formula = "total * 0.25"
    XCTAssertTrue(RuleEngine.applySplitAmount(half, tx: &t))
    XCTAssertEqual(t.splits?.reduce(0, { $0 + $1.amountCents }), 1000)
    XCTAssertEqual(t.splits?.first(where: { $0.categoryID == a })?.amountCents, 250)
  }

  // MARK: - P1-5 income sign + P2 date/formula

  private var incomeContext: (RuleContext, UUID, UUID) {
    // (context, incomeCategoryID, expenseCategoryID)
    let incomeID = UUID(), expenseID = UUID()
    let context = RuleContext(
      categoryNames: [incomeID: "Paycheck", expenseID: "Groceries"],
      categoryGroups: [incomeID: "Income", expenseID: "Food"])
    return (context, incomeID, expenseID)
  }

  func testInflowMatchesIncomeGroupCredits() {
    let (context, incomeID, expenseID) = incomeContext
    func rule(_ field: RuleField) -> BudgetRule {
      BudgetRule(
        name: "r", conditionsOp: .all,
        conditions: [RuleCondition(field: field, op: .gt, value: "0")],
        actions: [])
    }
    let paycheck = BudgetTransaction(
      date: Date(), payee: "Employer", categoryID: incomeID, amountCents: 300000)
    let groceries = BudgetTransaction(
      date: Date(), payee: "Store", categoryID: expenseID, amountCents: 1200)
    XCTAssertTrue(RuleEngine.matches(paycheck, rule: rule(.inflow), context: context))
    XCTAssertFalse(RuleEngine.matches(paycheck, rule: rule(.outflow), context: context))
    XCTAssertTrue(RuleEngine.matches(groceries, rule: rule(.outflow), context: context))
    XCTAssertFalse(RuleEngine.matches(groceries, rule: rule(.inflow), context: context))
  }

  func testInflowMatchesTransferInLeg() {
    let context = RuleContext()
    var leg = BudgetTransaction(
      date: Date(), payee: "Move", amountCents: -5000)
    leg.transferID = UUID()
    XCTAssertTrue(RuleEngine.matches(
      leg,
      rule: BudgetRule(
        name: "r", conditionsOp: .all,
        conditions: [RuleCondition(field: .inflow, op: .gte, value: "50")],
        actions: []),
      context: context))
    XCTAssertFalse(RuleEngine.matches(
      leg,
      rule: BudgetRule(
        name: "r", conditionsOp: .all,
        conditions: [RuleCondition(field: .outflow, op: .gt, value: "0")],
        actions: []),
      context: context))
  }

  func testMatchDateDayPrecision() {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 0)!
    // 3pm on Dec 1 vs a noon target: same day → gt is false (old instant
    // comparison said true), gte/lte hold.
    let afternoon = cal.date(
      from: DateComponents(year: 2026, month: 12, day: 1, hour: 15))!
    XCTAssertFalse(RuleEngine.matchDate(
      afternoon, op: .gt, value: "2026-12-01", value2: nil))
    XCTAssertTrue(RuleEngine.matchDate(
      afternoon, op: .gte, value: "2026-12-01", value2: nil))
    XCTAssertTrue(RuleEngine.matchDate(
      afternoon, op: .lte, value: "2026-12-01", value2: nil))
    XCTAssertTrue(RuleEngine.matchDate(
      afternoon, op: .is, value: "2026-12-01", value2: nil))
  }

  func testUnaryMinusFormula() {
    XCTAssertEqual(evaluateFormula("-5 + 10", total: 0), 5)
    XCTAssertEqual(evaluateFormula("-total", total: 100), -100)
    XCTAssertEqual(evaluateFormula("(-total) * 2", total: 100), -200)
    XCTAssertEqual(evaluateFormula("total * -1", total: 100), -100)
  }

  // MARK: - Split/condition gaps

  private func day(_ s: String) -> Date {
    let parts = s.split(separator: "-").compactMap { Int($0) }
    var comps = DateComponents()
    comps.year = parts[0]
    comps.month = parts[1]
    comps.day = parts[2]
    comps.hour = 12
    return Calendar(identifier: .gregorian).date(from: comps)!
  }

  func testSplitPercentMode() {
    // 25% of a 1000 parent → 250, sibling absorbs to 750 (sum preserved).
    let a = UUID(), b = UUID()
    var t = tx(payee: "Split", cents: 1000)
    t.splits = [
      TransactionSplit(categoryID: a, amountCents: 500),
      TransactionSplit(categoryID: b, amountCents: 500),
    ]
    let pct = RuleAction(
      kind: .setSplitAmount, value: a.uuidString, splitMode: .percent,
      amount: 25)
    XCTAssertTrue(RuleEngine.applySplitAmount(pct, tx: &t))
    XCTAssertEqual(t.splits?.first(where: { $0.categoryID == a })?.amountCents, 250)
    XCTAssertEqual(t.splits?.first(where: { $0.categoryID == b })?.amountCents, 750)
    XCTAssertEqual(t.splits?.reduce(0, { $0 + $1.amountCents }), 1000)
  }

  func testSplitThreeWayFixedRefuses() {
    // Fixed/percent/formula need exactly one sibling to absorb the delta —
    // three children would break Σ == parent, so refuse (no mutation).
    let ids = [UUID(), UUID(), UUID()]
    var t = tx(payee: "Split", cents: 1000)
    t.splits = ids.map { TransactionSplit(categoryID: $0, amountCents: 333) }
    t.splits?[0].amountCents = 334 // 334 + 333 + 333 == 1000
    let before = t.splits
    let fixed = RuleAction(
      kind: .setSplitAmount, value: ids[0].uuidString, splitMode: .fixed,
      amount: 400)
    XCTAssertFalse(RuleEngine.applySplitAmount(fixed, tx: &t))
    XCTAssertEqual(t.splits, before)
  }

  func testSplitRemainderOthersOverParentRefuses() {
    // Remainder wants parent − others; when the siblings already exceed
    // the parent there is no non-negative take — refuse (no mutation).
    let a = UUID(), b = UUID(), c = UUID()
    var t = tx(payee: "Split", cents: 1000)
    t.splits = [
      TransactionSplit(categoryID: a, amountCents: 100),
      TransactionSplit(categoryID: b, amountCents: 600),
      TransactionSplit(categoryID: c, amountCents: 500),
    ]
    let before = t.splits
    let rem = RuleAction(
      kind: .setSplitAmount, value: a.uuidString, splitMode: .remainder)
    XCTAssertFalse(RuleEngine.applySplitAmount(rem, tx: &t))
    XCTAssertEqual(t.splits, before)
  }

  func testFormulaDivZeroAndMalformedRefuse() {
    XCTAssertNil(evaluateFormula("total / 0", total: 1000))
    XCTAssertNil(evaluateFormula("total +", total: 1000))
    XCTAssertNil(evaluateFormula("total * bogus", total: 1000))
    let a = UUID(), b = UUID()
    for expr in ["total / 0", "total +", ""] {
      var t = tx(payee: "Split", cents: 1000)
      t.splits = [
        TransactionSplit(categoryID: a, amountCents: 500),
        TransactionSplit(categoryID: b, amountCents: 500),
      ]
      var action = RuleAction(
        kind: .setSplitAmount, value: a.uuidString, splitMode: .formula)
      action.formula = expr
      XCTAssertFalse(
        RuleEngine.applySplitAmount(action, tx: &t), "expr: \(expr)")
      XCTAssertEqual(t.splits?.reduce(0, { $0 + $1.amountCents }), 1000)
    }
  }

  func testConditionsOpAny() {
    let rule = BudgetRule(
      name: "r", conditionsOp: .any,
      conditions: [
        RuleCondition(field: .payee, op: .is, value: "Nope"),
        RuleCondition(field: .notes, op: .contains, value: "x"),
      ],
      actions: [])
    XCTAssertTrue(RuleEngine.matches(
      tx(payee: "Other", note: "x files"), rule: rule,
      context: RuleContext()))
    XCTAssertFalse(RuleEngine.matches(
      tx(payee: "Other", note: "y files"), rule: rule,
      context: RuleContext()))
  }

  func testTagsAndHasTags() {
    let t = tx(payee: "Lunch", note: "team lunch #Groceries #weekly")
    XCTAssertTrue(RuleEngine.matches(
      t,
      rule: BudgetRule(
        name: "r", conditionsOp: .all,
        conditions: [RuleCondition(
          field: .tags, op: .contains, value: "groceries")],
        actions: []),
      context: RuleContext()))
    XCTAssertTrue(RuleEngine.matches(
      t,
      rule: BudgetRule(
        name: "r", conditionsOp: .all,
        conditions: [RuleCondition(
          field: .tags, op: .hasTags, value: "WEEKLY")],
        actions: []),
      context: RuleContext()))
    XCTAssertFalse(RuleEngine.matches(
      t,
      rule: BudgetRule(
        name: "r", conditionsOp: .all,
        conditions: [RuleCondition(
          field: .tags, op: .hasTags, value: "rent")],
        actions: []),
      context: RuleContext()))
  }

  func testMatchesInvalidRegexRefuses() {
    XCTAssertFalse(RuleEngine.matchText(
      "hello", op: .matches, value: "[unclosed"))
    XCTAssertFalse(RuleEngine.matches(
      tx(payee: "hello"),
      rule: BudgetRule(
        name: "r", conditionsOp: .all,
        conditions: [RuleCondition(
          field: .payee, op: .matches, value: "([a-z")],
        actions: []),
      context: RuleContext()))
  }

  func testBetweenReversedBounds() {
    // Bounds normalize (min/max), so reversed operands still match.
    XCTAssertTrue(RuleEngine.matchAmount(
      7500, op: .between, value: "100", value2: "50"))
    XCTAssertTrue(RuleEngine.matchDate(
      day("2026-12-05"), op: .between, value: "2026-12-10",
      value2: "2026-12-01"))
  }

  func testInvalidAmountAndDateRefuse() {
    XCTAssertFalse(RuleEngine.matchAmount(
      100, op: .is, value: "abc", value2: nil))
    XCTAssertFalse(RuleEngine.matchAmount(
      100, op: .between, value: "10", value2: nil))
    XCTAssertFalse(RuleEngine.matchAmount(
      100, op: .between, value: "10", value2: "junk"))
    XCTAssertFalse(RuleEngine.matchDate(
      day("2026-12-01"), op: .is, value: "bogus", value2: nil))
    // Out-of-range components refuse instead of rolling over.
    XCTAssertFalse(RuleEngine.matchDate(
      day("2026-12-01"), op: .is, value: "2026-13-01", value2: nil))
    XCTAssertFalse(RuleEngine.matchDate(
      day("2026-12-01"), op: .between, value: "2026-12-01",
      value2: "junk"))
  }

  // MARK: - linkSchedule + setDate contracts

  func testLinkSchedulePopulatesOutcome() {
    let sid = UUID()
    var t = tx(payee: "Gym")
    let rule = BudgetRule(
      name: "link", conditionsOp: .all, conditions: [],
      actions: [RuleAction(kind: .linkSchedule, value: sid.uuidString)])
    let outcome = RuleEngine.run(
      tx: &t, rules: [rule], context: RuleContext())
    XCTAssertEqual(outcome.linkedScheduleID, sid)
    XCTAssertEqual(outcome.appliedRuleIDs, [rule.id])
    // A malformed schedule id refuses (no link, rule not counted).
    var t2 = tx(payee: "Gym")
    let bad = BudgetRule(
      name: "bad", conditionsOp: .all, conditions: [],
      actions: [RuleAction(kind: .linkSchedule, value: "nope")])
    let outcome2 = RuleEngine.run(
      tx: &t2, rules: [bad], context: RuleContext())
    XCTAssertNil(outcome2.linkedScheduleID)
    XCTAssertTrue(outcome2.appliedRuleIDs.isEmpty)
  }

  func testSetDateSameMonthContract() {
    // The engine applies any well-formed date; the store lane owns month
    // containment via `isSameMonth` (refuse or re-key cross-month).
    XCTAssertTrue(RuleEngine.isSameMonth(
      day("2026-12-20"), monthKey: "2026-12"))
    XCTAssertFalse(RuleEngine.isSameMonth(
      day("2026-12-20"), monthKey: "2026-11"))
    XCTAssertFalse(RuleEngine.isSameMonth(
      day("2026-12-20"), monthKey: "bogus"))
    var t = tx(payee: "Rent")
    let same = BudgetRule(
      name: "same", conditionsOp: .all, conditions: [],
      actions: [RuleAction(kind: .setDate, value: "2026-12-20")])
    let context = RuleContext()
    XCTAssertTrue(RuleEngine.run(
      tx: &t, rules: [same], context: context).appliedRuleIDs == [same.id])
    XCTAssertTrue(RuleEngine.isSameMonth(t.date, monthKey: "2026-12"))
    // Cross-month still applies at the engine level but flags via helper.
    let cross = BudgetRule(
      name: "cross", conditionsOp: .all, conditions: [],
      actions: [RuleAction(kind: .setDate, value: "2027-01-05")])
    XCTAssertTrue(RuleEngine.run(
      tx: &t, rules: [cross], context: context).appliedRuleIDs == [cross.id])
    XCTAssertFalse(RuleEngine.isSameMonth(t.date, monthKey: "2026-12"))
    XCTAssertTrue(RuleEngine.isSameMonth(t.date, monthKey: "2027-01"))
    // Impossible dates refuse (no rollover), leaving the row untouched.
    var t2 = tx(payee: "Rent")
    t2.date = day("2026-12-01")
    let bad = BudgetRule(
      name: "bad", conditionsOp: .all, conditions: [],
      actions: [RuleAction(kind: .setDate, value: "2026-13-40")])
    let outcome = RuleEngine.run(tx: &t2, rules: [bad], context: context)
    XCTAssertTrue(outcome.appliedRuleIDs.isEmpty)
    XCTAssertEqual(t2.date, day("2026-12-01"))
  }
}
