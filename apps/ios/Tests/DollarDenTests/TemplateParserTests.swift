import Foundation
import XCTest

@testable import DollarDen

/// Plan 02 §1: `#template` DSL parsing (12 cases), syntax checking,
/// priority ordering, remainder-last, and the never-overdraw clamp.
final class TemplateParserTests: XCTestCase {
  // MARK: - The 12 DSL cases

  func testFixed() {
    let parsed = TemplateParser.parse(note: "#template 50")
    XCTAssertEqual(parsed.count, 1)
    XCTAssertEqual(parsed[0].kind, .fixed(cents: 5000))
    XCTAssertEqual(parsed[0].priority, 0)
  }

  func testUpTo() {
    let parsed = TemplateParser.parse(note: "#template 50 up to 300")
    XCTAssertEqual(parsed[0].kind, .upTo(cents: 5000, cap: 30000))
  }

  func testRepeatEvery() {
    let parsed = TemplateParser.parse(note: "#template 10 repeat every 2 weeks starting 2025-01-04")
    guard case .repeatEvery(let cents, let weeks, _) = parsed[0].kind else {
      return XCTFail("expected repeatEvery")
    }
    XCTAssertEqual(cents, 1000)
    XCTAssertEqual(weeks, 2)
  }

  func testByDate() {
    let parsed = TemplateParser.parse(note: "#template 10000 by 2025-12")
    XCTAssertEqual(parsed[0].kind, .byDate(cents: 1000000, year: 2025, month: 12))
  }

  func testSchedule() {
    let parsed = TemplateParser.parse(note: "#template schedule Internet")
    XCTAssertEqual(parsed[0].kind, .schedule(name: "Internet"))
  }

  func testAverage() {
    let parsed = TemplateParser.parse(note: "#template average 3 months")
    XCTAssertEqual(parsed[0].kind, .average(months: 3))
  }

  func testCopyFrom() {
    let parsed = TemplateParser.parse(note: "#template copy from 12 months ago")
    XCTAssertEqual(parsed[0].kind, .copyFrom(monthsAgo: 12))
  }

  func testPercentOfIncome() {
    let parsed = TemplateParser.parse(note: "#template 10% of all income")
    XCTAssertEqual(parsed[0].kind, .percentOfIncome(percent: 10))
  }

  func testRemainder() {
    let parsed = TemplateParser.parse(note: "#template remainder 2 up to 40")
    XCTAssertEqual(parsed[0].kind, .remainder(priority: 2, cap: 4000))
  }

  func testGoal() {
    let parsed = TemplateParser.parse(note: "#goal 500")
    XCTAssertEqual(parsed[0].kind, .goal(cents: 50000))
  }

  func testPriorityPrefix() {
    let parsed = TemplateParser.parse(note: "#template-1 150 up to 200")
    XCTAssertEqual(parsed[0].priority, -1)
    XCTAssertEqual(parsed[0].kind, .upTo(cents: 15000, cap: 20000))
  }

  func testMultiLineAdditive() {
    let parsed = TemplateParser.parse(note: "#template 50\n#template average 3 months")
    XCTAssertEqual(parsed.count, 2)
  }

  // MARK: - Syntax check

  func testSyntaxCheckFlagsMalformed() {
    let issues = TemplateParser.checkSyntax(note: "#template 50 up to\n#template 10")
    XCTAssertEqual(issues.count, 1)
    XCTAssertEqual(issues[0].line, 1)
  }

  func testSyntaxCheckIgnoresPlainText() {
    XCTAssertTrue(TemplateParser.checkSyntax(note: "grocery money").isEmpty)
  }

  func testPriorityOrderingInCompiler() {
    let a = UUID(), b = UUID()
    let low = ParsedTemplate(priority: 5, kind: .fixed(cents: 1000))
    let high = ParsedTemplate(priority: -1, kind: .fixed(cents: 2000))
    let out = TemplateCompiler.compile(
      templatesByCategory: [a: [low], b: [high]],
      currentPlanned: [a: 0, b: 0], mode: .overwrite,
      availableCents: 100000)
    XCTAssertEqual(out.count, 2)
    // Both funded (compile sorts output by category id; the ordering
    // guarantee is application order = priority — covered below via clamping).
    XCTAssertTrue(out.allSatisfy { $0.proposed > 0 })
  }

  func testPositivePriorityNeverOverdraws() {
    let a = UUID(), b = UUID()
    let first = ParsedTemplate(priority: 0, kind: .fixed(cents: 9000))
    let second = ParsedTemplate(priority: 1, kind: .fixed(cents: 5000))
    let out = TemplateCompiler.compile(
      templatesByCategory: [a: [first], b: [second]],
      currentPlanned: [a: 0, b: 0], mode: .overwrite,
      availableCents: 10000)
    let byID = Dictionary(uniqueKeysWithValues: out.map { ($0.categoryID, $0) })
    XCTAssertEqual(byID[a]?.proposed, 9000)
    XCTAssertEqual(byID[b]?.proposed, 1000)
    XCTAssertEqual(byID[b]?.wasClamped, true)
  }

  func testRemainderRunsLast() {
    let fixed = UUID(), rem = UUID()
    let assignments = TemplateCompiler.compile(
      templatesByCategory: [
        fixed: [ParsedTemplate(priority: 9, kind: .fixed(cents: 6000))],
        rem: [ParsedTemplate(priority: -5, kind: .remainder(priority: 0, cap: nil))],
      ],
      currentPlanned: [fixed: 0, rem: 0], mode: .overwrite,
      availableCents: 10000)
    let byID = Dictionary(uniqueKeysWithValues: assignments.map { ($0.categoryID, $0) })
    // Fixed takes 6000 first even though its priority is higher; the
    // remainder gets the leftover regardless of its own low priority.
    XCTAssertEqual(byID[fixed]?.proposed, 6000)
    XCTAssertEqual(byID[rem]?.proposed, 4000)
  }

  func testApplyOnlyZerosSkipsFunded() {
    let id = UUID()
    let out = TemplateCompiler.compile(
      templatesByCategory: [id: [ParsedTemplate(kind: .fixed(cents: 9999))]],
      currentPlanned: [id: 100], mode: .applyOnlyZeros,
      availableCents: 100000)
    XCTAssertEqual(out[0].proposed, 100)
    XCTAssertNil(out[0].source)
  }
}
