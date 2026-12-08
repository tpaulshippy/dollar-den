import Foundation
import XCTest

@testable import DollarDen

/// Envelope grid 2.0 (plan 03 + plan 01 UI spec): semantic spend style
/// thresholds, month-pace math, due-countdown labels, optional category
/// identity (emoji/color), discreet masking, and store identity writes.
///
/// Actor rule (matches the existing suites): every store touch hoists to an
/// `await` local first — `XCT*` autoclosures never touch the actor.
@MainActor
final class EnvelopeGrid2Tests: XCTestCase {
  // MARK: - Harness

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
    return (BudgetStore(monthKey: monthKey, directory: dir, outbox: outbox), outbox)
  }

  // MARK: - Spend style (85% amber nudge, red over)

  func testSpendStyleThresholds() {
    XCTAssertEqual(EnvelopeSpendStyle.style(progress: 0, overspent: false), .onTrack)
    XCTAssertEqual(EnvelopeSpendStyle.style(progress: 0.849, overspent: false), .onTrack)
    XCTAssertEqual(EnvelopeSpendStyle.style(progress: 0.85, overspent: false), .nudge)
    XCTAssertEqual(EnvelopeSpendStyle.style(progress: 0.99, overspent: false), .nudge)
    XCTAssertEqual(EnvelopeSpendStyle.style(progress: 1.0, overspent: false), .over)
    XCTAssertEqual(EnvelopeSpendStyle.style(progress: 1.4, overspent: false), .over)
    // Overspent flag forces red even when the ratio looks calm (planned = 0).
    XCTAssertEqual(EnvelopeSpendStyle.style(progress: 0, overspent: true), .over)
  }

  // MARK: - Month pace

  func testMonthPaceFirstDayNearZero() {
    var comps = DateComponents()
    comps.year = 2026
    comps.month = 12
    comps.day = 1
    comps.hour = 0
    comps.minute = 1
    let date = Calendar.current.date(from: comps)!
    XCTAssertLessThan(monthPaceFraction(on: date), 0.01)
  }

  func testMonthPaceMidMonthNearHalf() {
    var comps = DateComponents()
    comps.year = 2026
    comps.month = 12
    comps.day = 16
    comps.hour = 0
    let date = Calendar.current.date(from: comps)!
    let pace = monthPaceFraction(on: date)
    XCTAssertGreaterThan(pace, 0.4)
    XCTAssertLessThan(pace, 0.6)
  }

  func testMonthPaceBoundaries() {
    let cal = Calendar.current
    // First instant of the month reads exactly 0.
    let start = cal.date(
      from: DateComponents(year: 2026, month: 12, day: 1, hour: 0, minute: 0, second: 0))!
    XCTAssertEqual(monthPaceFraction(on: start, calendar: cal), 0, accuracy: 0.0001)
    // Last second of the month reads ~1 without ever exceeding it.
    let nextMonth = cal.date(from: DateComponents(year: 2027, month: 1, day: 1))!
    let end = cal.date(byAdding: .second, value: -1, to: nextMonth)!
    let pace = monthPaceFraction(on: end, calendar: cal)
    XCTAssertGreaterThan(pace, 0.99)
    XCTAssertLessThanOrEqual(pace, 1)
  }

  // MARK: - Due countdown labels

  func testDueLabels() {
    let today = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 8))!
    let day: (Int) -> Date = { offset in
      Calendar.current.date(byAdding: .day, value: offset, to: today)!
    }
    XCTAssertEqual(envelopeDueLabel(due: day(-1), today: today), "overdue")
    XCTAssertEqual(envelopeDueLabel(due: day(0), today: today), "due today")
    XCTAssertEqual(envelopeDueLabel(due: day(9), today: today), "in 9d")
    XCTAssertEqual(envelopeDueLabel(due: day(30), today: today), "in 30d")
    // Inside the week reads as a weekday, never a bare count.
    let friday = envelopeDueLabel(due: day(3), today: today)
    XCTAssertTrue(friday.hasPrefix("due "), "expected weekday label, got \(friday)")
  }

  // MARK: - Identity normalization

  func testEmojiNormalization() {
    XCTAssertEqual(CategoryIdentity.normalizeEmoji("🛒 groceries"), "🛒")
    XCTAssertEqual(CategoryIdentity.normalizeEmoji("🛒"), "🛒")
    XCTAssertNil(CategoryIdentity.normalizeEmoji(""))
    XCTAssertNil(CategoryIdentity.normalizeEmoji("   "))
  }

  func testHexNormalization() {
    XCTAssertEqual(CategoryIdentity.normalizeHex("#ff9f0a"), "FF9F0A")
    XCTAssertEqual(CategoryIdentity.normalizeHex("34C759"), "34C759")
    XCTAssertNil(CategoryIdentity.normalizeHex(nil))
    XCTAssertNil(CategoryIdentity.normalizeHex(""))
    XCTAssertNil(CategoryIdentity.normalizeHex("xyz"))
    XCTAssertNil(CategoryIdentity.normalizeHex("#12345"))
    // Only a single leading # is stripped — interior # is invalid.
    XCTAssertNil(CategoryIdentity.normalizeHex("12#34AB"))
    XCTAssertNil(CategoryIdentity.normalizeHex("##FF9F0A"))
  }

  func testCheckmarkContrast() {
    // Light dots take a dark check; saturated dots keep white.
    XCTAssertTrue(CategoryIdentity.isLight(hex: "FFD60A"))
    XCTAssertTrue(CategoryIdentity.isLight(hex: "64D2FF"))
    XCTAssertFalse(CategoryIdentity.isLight(hex: "0A84FF"))
    XCTAssertFalse(CategoryIdentity.isLight(hex: "FF375F"))
    XCTAssertFalse(CategoryIdentity.isLight(hex: "not-a-hex"))
  }

  // MARK: - Tolerant decode (pre-identity snapshots)

  func testLegacyCategoryDecodesWithoutIdentity() throws {
    let json = """
      {"id":"\(UUID().uuidString)","name":"Groceries","planned":60000,"spent":1000,"carryover":false,"isHidden":false}
      """.data(using: .utf8)!
    let decoded = try JSONDecoder().decode(BudgetCategory.self, from: json)
    XCTAssertNil(decoded.emoji)
    XCTAssertNil(decoded.colorHex)
    XCTAssertEqual(decoded.name, "Groceries")
  }

  func testIdentityRoundTrips() throws {
    let cat = BudgetCategory(name: "Groceries", planned: 60_000, emoji: "🛒", colorHex: "FF9F0A")
    let decoded = try JSONDecoder().decode(
      BudgetCategory.self, from: JSONEncoder().encode(cat))
    XCTAssertEqual(decoded.emoji, "🛒")
    XCTAssertEqual(decoded.colorHex, "FF9F0A")
    XCTAssertEqual(decoded.displayEmoji, "🛒")
  }

  // MARK: - Store identity writes

  func testAddCategoryWithIdentityAndUpdate() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir)
    let gid = store.addGroup(name: "Food")
    let resolvedGID = try XCTUnwrap(gid)

    let cid = store.addCategory(
      groupID: resolvedGID, name: "Groceries 🛒", planned: 60_000,
      emoji: "🛒 weekly shop", colorHex: "#ff9f0a")
    let resolvedCID = try XCTUnwrap(cid)
    let created = store.month.groups.first(where: { $0.id == resolvedGID })?
      .categories.first(where: { $0.id == resolvedCID })
    let resolvedCreated = try XCTUnwrap(created)
    // Emoji keeps the first grapheme only; hex normalizes to RRGGBB.
    XCTAssertEqual(resolvedCreated.emoji, "🛒")
    XCTAssertEqual(resolvedCreated.colorHex, "FF9F0A")

    // Update then clear: nil clears both fields.
    store.setCategoryIdentity(id: resolvedCID, emoji: "🥑", colorHex: "34C759")
    let updated = store.month.groups.first(where: { $0.id == resolvedGID })?
      .categories.first(where: { $0.id == resolvedCID })
    XCTAssertEqual(try XCTUnwrap(updated).emoji, "🥑")
    store.setCategoryIdentity(id: resolvedCID, emoji: nil, colorHex: nil)
    let cleared = store.month.groups.first(where: { $0.id == resolvedGID })?
      .categories.first(where: { $0.id == resolvedCID })
    XCTAssertNil(try XCTUnwrap(cleared).emoji)
    XCTAssertNil(try XCTUnwrap(cleared).colorHex)

    // Unknown ids are a no-op (never crash, never write).
    store.setCategoryIdentity(id: UUID(), emoji: "x", colorHex: "FF0000")
  }

  // MARK: - Discreet masking

  func testDiscreetMasking() {
    XCTAssertEqual(DiscreetMode.string(cents: 12_345, discreet: false), Money.string(cents: 12_345))
    XCTAssertEqual(DiscreetMode.string(cents: 12_345, discreet: true), "•••")
    XCTAssertEqual(DiscreetMode.string(cents: -2_400, discreet: true), "•••")
  }
}
