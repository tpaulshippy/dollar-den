import Foundation
import XCTest

@testable import DollarDen

/// Plan 02 §2: 3-stage rule engine — ordering, specificity, payee flow, splits.
final class RuleEngineTests: XCTestCase {
  private func rule(
    stage: RuleStage, field: String, op: RuleConditionOp, value: String,
    actions: [RuleAction], op2: String = "all"
  ) -> Rule {
    Rule(
      name: "r", stage: stage, conditionsOp: op2,
      conditions: [RuleCondition(field: field, op: op, value: value)],
      actions: actions)
  }

  func testPreUsesImportedPayee() {
    let r = rule(
      stage: .pre, field: "imported_payee", op: .contains, value: "STARB",
      actions: [RuleAction(kind: "set-payee", value: "Starbucks")])
    let input = RuleInput(importedPayee: "STARBUCKS #42", payee: "Other")
    let out = RuleEngine.fire(rules: [r], stage: .pre, input: input)
    XCTAssertEqual(out.payee, "Starbucks")
    // Default stage reads canonical payee, not raw.
    let r2 = rule(
      stage: .default, field: "payee", op: .contains, value: "STARB",
      actions: [RuleAction(kind: "set-category", value: UUID().uuidString)])
    let out2 = RuleEngine.fire(rules: [r2], stage: .default, input: input)
    XCTAssertFalse(out2.categoryTouched)
  }

  func testSpecificityIsBeatsContains() {
    let catA = UUID(), catB = UUID()
    let generic = rule(
      stage: .default, field: "payee", op: .contains, value: "whole",
      actions: [RuleAction(kind: "set-category", value: catA.uuidString)])
    let specific = rule(
      stage: .default, field: "payee", op: .is_, value: "Whole Foods",
      actions: [RuleAction(kind: "set-category", value: catB.uuidString)])
    // Least→most specific: specific wins even when listed first.
    for order in [[specific, generic], [generic, specific]] {
      let out = RuleEngine.fire(
        rules: order, stage: .default,
        input: RuleInput(importedPayee: "x", payee: "Whole Foods"))
      XCTAssertEqual(out.categoryID, catB)
    }
  }

  func testThreeStagesThread() {
    let cat = UUID()
    let pre = rule(
      stage: .pre, field: "imported_payee", op: .contains, value: "AMZN",
      actions: [RuleAction(kind: "set-payee", value: "Amazon")])
    let def = rule(
      stage: .default, field: "payee", op: .is_, value: "Amazon",
      actions: [RuleAction(kind: "set-category", value: cat.uuidString)])
    let post = rule(
      stage: .post, field: "category", op: .is_, value: cat.uuidString,
      actions: [RuleAction(kind: "set-cleared", value: "true")])
    let out = RuleEngine.fireAll(
      rules: [post, def, pre],
      input: RuleInput(importedPayee: "AMZN MKTP", payee: "AMZN MKTP"))
    XCTAssertEqual(out.payee, "Amazon")
    XCTAssertEqual(out.categoryID, cat)
    XCTAssertEqual(out.cleared, true)
  }

  func testOpsBetweenGtHasTags() {
    let between = rule(
      stage: .default, field: "amount", op: .between, value: "100,500",
      actions: [RuleAction(kind: "set-notes", value: "mid")])
    XCTAssertEqual(
      RuleEngine.fire(
        rules: [between], stage: .default,
        input: RuleInput(importedPayee: "x", payee: "x", amountCents: 300)).notes, "mid")
    XCTAssertNil(
      RuleEngine.fire(
        rules: [between], stage: .default,
        input: RuleInput(importedPayee: "x", payee: "x", amountCents: 900)).notes)
    let tagged = rule(
      stage: .default, field: "tags", op: .hasTags, value: "travel",
      actions: [RuleAction(kind: "set-notes", value: "t")])
    XCTAssertEqual(
      RuleEngine.fire(
        rules: [tagged], stage: .default,
        input: RuleInput(importedPayee: "x", payee: "x", tags: ["Travel"])).notes, "t")
  }

  func testSplitAndScheduleActions() {
    let r = Rule(
      name: "s", stage: .default, conditions: [],
      actions: [
        RuleAction(kind: "set-split-amount", value: "remainder"),
        RuleAction(kind: "link-schedule", value: UUID().uuidString),
      ])
    let out = RuleEngine.fire(rules: [r], stage: .default, input: RuleInput(importedPayee: "x", payee: "x"))
    XCTAssertEqual(out.splitAmount, "remainder")
    XCTAssertNotNil(out.linkedScheduleID)
  }

  func testAnyVsAll() {
    let r = Rule(
      name: "a", stage: .default, conditionsOp: "any",
      conditions: [
        RuleCondition(field: "payee", op: .is_, value: "Nope"),
        RuleCondition(field: "payee", op: .is_, value: "Yep"),
      ],
      actions: [RuleAction(kind: "set-notes", value: "hit")])
    let out = RuleEngine.fire(
      rules: [r], stage: .default,
      input: RuleInput(importedPayee: "Yep", payee: "Yep"))
    XCTAssertEqual(out.notes, "hit")
  }
}
