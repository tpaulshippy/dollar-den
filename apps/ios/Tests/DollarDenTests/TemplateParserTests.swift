import Foundation
import XCTest

@testable import DollarDen

/// Plan 02 §1: `#template` DSL — 12 cases + priority + remainder-last.
final class TemplateParserTests: XCTestCase {
  func testFixed() {
    let d = TemplateParser.parse("#template 50")
    XCTAssertEqual(d.count, 1)
    XCTAssertEqual(d.first?.kind, .fixed(amount: 5_000))
    XCTAssertEqual(d.first?.priority, 0)
  }

  func testUpTo() {
    XCTAssertEqual(
      TemplateParser.parse("#template 50 up to 300").first?.kind,
      .upTo(amount: 5_000, cap: 30_000))
  }

  func testRepeatEvery() {
    let kind = TemplateParser.parse(
      "#template 10 repeat every 2 weeks starting 2025-01-04").first?.kind
    guard case .repeatEvery(let amount, let weeks, let start) = kind else {
      return XCTFail("expected repeatEvery")
    }
    XCTAssertEqual(amount, 1_000)
    XCTAssertEqual(weeks, 2)
    XCTAssertEqual(start, "2025-01-04")
  }

  func testByDate() {
    XCTAssertEqual(
      TemplateParser.parse("#template 10000 by 2025-12").first?.kind,
      .byDate(amount: 1_000_000, monthKey: "2025-12"))
  }

  func testSchedule() {
    XCTAssertEqual(
      TemplateParser.parse("#template schedule Internet").first?.kind,
      .schedule(name: "Internet"))
  }

  func testAverage() {
    XCTAssertEqual(
      TemplateParser.parse("#template average 3 months").first?.kind,
      .average(months: 3))
  }

  func testCopyFrom() {
    XCTAssertEqual(
      TemplateParser.parse("#template copy from 12 months ago").first?.kind,
      .copyFrom(monthsAgo: 12))
  }

  func testPercentOfIncome() {
    XCTAssertEqual(
      TemplateParser.parse("#template 10% of all income").first?.kind,
      .percentOfIncome(percent: 10))
  }

  func testRemainderUpTo() {
    XCTAssertEqual(
      TemplateParser.parse("#template remainder 2 up to 40").first?.kind,
      .remainder(rank: 2, cap: 4_000))
  }

  func testGoal() {
    XCTAssertEqual(
      TemplateParser.parse("#goal 500").first?.kind, .goal(amount: 50_000))
  }

  func testPrioritySuffix() {
    let d = TemplateParser.parse("#template-1 150 up to 200")
    XCTAssertEqual(d.first?.priority, 1)
    XCTAssertEqual(d.first?.kind, .upTo(amount: 15_000, cap: 20_000))
  }

  func testMultiLineAdditivePriorityOrder() {
    let d = TemplateParser.parse("#template 50\n#template-1 150 up to 200\n#goal 500")
    XCTAssertEqual(d.map(\.priority), [0, 0, 1])
    XCTAssertEqual(d.count, 3)
  }

  func testSyntaxErrors() {
    XCTAssertTrue(TemplateParser.errors(for: "#template").count == 1)
    XCTAssertTrue(TemplateParser.errors(for: "#template 50").isEmpty)
    XCTAssertTrue(TemplateParser.errors(for: "groceries").isEmpty)
  }

  func testCompiledAmount() {
    let amount = BudgetStore.compiledTemplateAmount(
      TemplateParser.parse("#template 50 up to 300"),
      currentPlanned: 0)
    XCTAssertEqual(amount, 5_000)
    let pct = BudgetStore.compiledTemplateAmount(
      TemplateParser.parse("#template 10% of all income"), incomeTotal: 200_000)
    XCTAssertEqual(pct, 20_000)
    let avg = BudgetStore.compiledTemplateAmount(
      TemplateParser.parse("#template average 3 months"), historyAverage: 7_000)
    XCTAssertEqual(avg, 7_000)
  }
}
