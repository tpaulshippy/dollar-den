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

  func testPositivePrioritySuffix() {
    // `+N` parses (the never-overdraw spelling the compiler clamps).
    let parsed = TemplateParser.parse(note: "#template+1 75")
    XCTAssertEqual(parsed.count, 1)
    XCTAssertEqual(parsed[0].priority, 1)
    XCTAssertEqual(parsed[0].kind, .fixed(cents: 7500))
    // A bare sign with no digits is malformed (and surfaces in syntax).
    XCTAssertTrue(TemplateParser.parse(note: "#template+ 75").isEmpty)
    XCTAssertEqual(TemplateParser.checkSyntax(note: "#template+ 75").count, 1)
    // Glued digits without a sign stay malformed.
    XCTAssertTrue(TemplateParser.parse(note: "#template2 75").isEmpty)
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
    // Application order is priority-ascending: with funds covering only the
    // first two, the priority-5 line is the one clamped — proving it ran
    // last. (Merged totals count each category once.)
    let a = UUID(), b = UUID(), c = UUID()
    let out = TemplateCompiler.compile(
      templatesByCategory: [
        a: [ParsedTemplate(priority: -1, kind: .fixed(cents: 2000))],
        b: [ParsedTemplate(priority: 0, kind: .fixed(cents: 3000))],
        c: [ParsedTemplate(priority: 5, kind: .fixed(cents: 4000))],
      ],
      currentPlanned: [a: 0, b: 0, c: 0], mode: .overwrite,
      availableCents: 6000)
    let byID = Dictionary(uniqueKeysWithValues: out.map { ($0.categoryID, $0) })
    XCTAssertEqual(byID[a]?.proposed, 2000)
    XCTAssertEqual(byID[b]?.proposed, 3000)
    XCTAssertEqual(byID[c]?.proposed, 1000)
    XCTAssertEqual(byID[c]?.wasClamped, true)
    XCTAssertEqual(byID[a]?.wasClamped, false)
  }

  func testUpToTopsUpToCap() {
    // P1-1: `up to` tops the CURRENT planned up by the line amount, bounded
    // by the cap — never a reduction to the headroom.
    let id = UUID()
    let out = TemplateCompiler.compile(
      templatesByCategory: [id: [ParsedTemplate(kind: .upTo(cents: 5000, cap: 30000))]],
      currentPlanned: [id: 25000], mode: .overwrite,
      availableCents: 100000)
    XCTAssertEqual(out.first?.proposed, 30000)
    let nearCap = TemplateCompiler.compile(
      templatesByCategory: [id: [ParsedTemplate(kind: .upTo(cents: 5000, cap: 30000))]],
      currentPlanned: [id: 29000], mode: .overwrite,
      availableCents: 100000)
    XCTAssertEqual(nearCap.first?.proposed, 30000)
    let empty = TemplateCompiler.compile(
      templatesByCategory: [id: [ParsedTemplate(kind: .upTo(cents: 5000, cap: 30000))]],
      currentPlanned: [id: 0], mode: .overwrite,
      availableCents: 100000)
    XCTAssertEqual(empty.first?.proposed, 5000)
  }

  func testSameCategoryLinesMerge() {    // P1-2: one assignment per category (amounts summed) — preview and
    // apply can never disagree, and clamping counts the category once.
    let id = UUID()
    let out = TemplateCompiler.compile(
      templatesByCategory: [id: [
        ParsedTemplate(kind: .fixed(cents: 5000)),
        ParsedTemplate(kind: .fixed(cents: 3000)),
      ]],
      currentPlanned: [id: 0], mode: .overwrite,
      availableCents: 100000)
    XCTAssertEqual(out.count, 1)
    XCTAssertEqual(out.first?.proposed, 8000)
    // Mixed priorities merge with the most restrictive winning.
    let mixed = TemplateCompiler.compile(
      templatesByCategory: [id: [
        ParsedTemplate(priority: 0, kind: .fixed(cents: 9000)),
        ParsedTemplate(priority: 1, kind: .fixed(cents: 9000)),
      ]],
      currentPlanned: [id: 0], mode: .overwrite,
      availableCents: 10000)
    XCTAssertEqual(mixed.count, 1)
    XCTAssertEqual(mixed.first?.proposed, 10000)
    XCTAssertEqual(mixed.first?.wasClamped, true)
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

  func testParsedPositivePriorityClampsEndToEnd() {
    // The `+N` spelling reaches the `job.priority > 0` clamp through
    // parsing — not just hand-built jobs — proving the dead branch now
    // fires: the +1 line is clamped to the leftover.
    let a = UUID(), b = UUID()
    let parsedA = TemplateParser.parse(note: "#template 90")
    let parsedB = TemplateParser.parse(note: "#template+1 50")
    XCTAssertEqual(parsedB.first?.priority, 1)
    let out = TemplateCompiler.compile(
      templatesByCategory: [a: parsedA, b: parsedB],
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

  func testNormalPlusRemainderSameCategoryOneRow() {
    // The reported case: `#template 100` + `#template remainder` on one
    // category must emit ONE assignment (normal + remainder take) — the
    // sheet previews `.first` and applies the same row.
    let id = UUID(), other = UUID()
    let out = TemplateCompiler.compile(
      templatesByCategory: [
        id: [
          ParsedTemplate(kind: .fixed(cents: 10000)),
          ParsedTemplate(kind: .remainder(priority: 0, cap: nil)),
        ],
        other: [ParsedTemplate(kind: .fixed(cents: 20000))],
      ],
      currentPlanned: [id: 0, other: 0], mode: .overwrite,
      availableCents: 50000)
    XCTAssertEqual(out.count, 2)
    let byID = Dictionary(uniqueKeysWithValues: out.map { ($0.categoryID, $0) })
    // Normals run first: 10000 + 20000, remainder takes the 20000 leftover.
    XCTAssertEqual(byID[other]?.proposed, 20000)
    XCTAssertEqual(byID[id]?.proposed, 30000)
    // The single row is what applyTemplates sets — last-wins is gone.
    XCTAssertEqual(
      out.filter { $0.categoryID == id }.count, 1)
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
