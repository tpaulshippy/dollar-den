import Foundation
import XCTest

@testable import DollarDen

/// Category identity (salvaged from #10): optional per-category emoji +
/// color, normalization, tolerant decode of pre-identity snapshots, and
/// store identity writes.
///
/// Actor rule (matches the existing suites): every store touch hoists to an
/// `await` local first — `XCT*` autoclosures never touch the actor.
@MainActor
final class EnvelopeIdentityTests: XCTestCase {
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
}
