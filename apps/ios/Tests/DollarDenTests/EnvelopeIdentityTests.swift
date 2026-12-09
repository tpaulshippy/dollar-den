import Foundation
import SwiftUI
import XCTest
#if canImport(AppKit)
import AppKit
#endif
#if canImport(UIKit)
import UIKit
#endif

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
    // Assert against palette entries (not lookalike literals).
    XCTAssertTrue(CategoryIdentity.palette.contains("FFD60A"))
    XCTAssertTrue(CategoryIdentity.palette.contains("64D2F7"))
    XCTAssertTrue(CategoryIdentity.isLight(hex: "FFD60A"))
    XCTAssertTrue(CategoryIdentity.isLight(hex: CategoryIdentity.palette[5]))
    XCTAssertFalse(CategoryIdentity.isLight(hex: "0A84FF"))
    XCTAssertFalse(CategoryIdentity.isLight(hex: "FF375F"))
    XCTAssertFalse(CategoryIdentity.isLight(hex: "not-a-hex"))
  }

  // MARK: - Accent fallback (curated default, never neon)

  private func rgbComponents(of color: Color) -> (Double, Double, Double)? {
    #if canImport(UIKit)
    var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
    guard UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a) else { return nil }
    return (Double(r), Double(g), Double(b))
    #elseif canImport(AppKit)
    guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return nil }
    return (Double(rgb.redComponent), Double(rgb.greenComponent), Double(rgb.blueComponent))
    #else
    return nil
    #endif
  }

  func testAccentColorFallbackIsCuratedDefault() throws {
    // Curated default green "34C759" (palette[0]), not neon .green (0,1,0).
    XCTAssertEqual(CategoryIdentity.palette[0], "34C759")
    let expected = (0x34 / 255.0, 0xC7 / 255.0, 0x59 / 255.0)
    for hex in [nil, "not-a-hex", ""] as [String?] {
      let comps = try XCTUnwrap(
        rgbComponents(of: CategoryIdentity.color(hex: hex)),
        "no RGB components for hex \(String(describing: hex))")
      XCTAssertEqual(comps.0, expected.0, accuracy: 0.02, "red for \(String(describing: hex))")
      XCTAssertEqual(comps.1, expected.1, accuracy: 0.02, "green for \(String(describing: hex))")
      XCTAssertEqual(comps.2, expected.2, accuracy: 0.02, "blue for \(String(describing: hex))")
    }
    // Invalid-hex category renders the same dot as the explicit default.
    let fallback = try XCTUnwrap(rgbComponents(of: CategoryIdentity.color(hex: "zzz")))
    let explicit = try XCTUnwrap(rgbComponents(of: CategoryIdentity.color(hex: "34C759")))
    XCTAssertEqual(fallback.0, explicit.0, accuracy: 0.001)
    XCTAssertEqual(fallback.1, explicit.1, accuracy: 0.001)
    XCTAssertEqual(fallback.2, explicit.2, accuracy: 0.001)
    // True neon (0,1,0) must differ: the curated default carries red+blue.
    // (NB: SwiftUI `.green` is the adaptive system green ≈ 34C759 in sRGB,
    // so the check is against pure neon, not `.green`.)
    let neon = try XCTUnwrap(rgbComponents(of: Color(red: 0, green: 1, blue: 0)))
    XCTAssertGreaterThan(abs(explicit.0 - neon.0), 0.1, "curated default must not be neon green")
    // accentColor on a nil-hex category matches the curated default.
    let catComps = try XCTUnwrap(
      rgbComponents(of: BudgetCategory(name: "X", colorHex: nil).accentColor))
    XCTAssertEqual(catComps.0, expected.0, accuracy: 0.02)
    XCTAssertEqual(catComps.1, expected.1, accuracy: 0.02)
    XCTAssertEqual(catComps.2, expected.2, accuracy: 0.02)
  }

  func testDisplayEmojiLegacyValues() throws {
    // Blank inits normalize to nil (never a whitespace dot).
    XCTAssertNil(BudgetCategory(name: "X", emoji: "", colorHex: nil).displayEmoji)
    XCTAssertNil(BudgetCategory(name: "X", emoji: "   ", colorHex: nil).displayEmoji)
    // Multi-grapheme inits keep the first grapheme only.
    XCTAssertEqual(
      BudgetCategory(name: "X", emoji: "🛒🥑", colorHex: nil).displayEmoji, "🛒")
    // Legacy snapshot with multi-grapheme emoji decodes to the first grapheme.
    let multiID = UUID().uuidString
    let multiJSON = """
      {"id":"\(multiID)","name":"Groceries","planned":0,"spent":0,"carryover":false,"isHidden":false,"emoji":"🛒🥑","colorHex":"FF9F0A"}
      """.data(using: .utf8)!
    let multi = try JSONDecoder().decode(BudgetCategory.self, from: multiJSON)
    XCTAssertEqual(multi.emoji, "🛒")
    XCTAssertEqual(multi.displayEmoji, "🛒")
    // Legacy blank-emoji snapshot decodes to nil (no dot).
    let blankID = UUID().uuidString
    let blankJSON = """
      {"id":"\(blankID)","name":"Groceries","planned":0,"spent":0,"carryover":false,"isHidden":false,"emoji":"   ","colorHex":"FF9F0A"}
      """.data(using: .utf8)!
    let blank = try JSONDecoder().decode(BudgetCategory.self, from: blankJSON)
    XCTAssertNil(blank.emoji)
    XCTAssertNil(blank.displayEmoji)
    // Synced garbage hex decodes to nil (renders the default dot); "#"-prefixed hex canonicalizes.
    let hexID = UUID().uuidString
    let hexJSON = """
      {"id":"\(hexID)","name":"Groceries","planned":0,"spent":0,"carryover":false,"isHidden":false,"emoji":"🛒","colorHex":"#ff9f0a"}
      """.data(using: .utf8)!
    XCTAssertEqual(
      try JSONDecoder().decode(BudgetCategory.self, from: hexJSON).colorHex, "FF9F0A")
    let badID = UUID().uuidString
    let badJSON = """
      {"id":"\(badID)","name":"Groceries","planned":0,"spent":0,"carryover":false,"isHidden":false,"emoji":"🛒","colorHex":"garbage"}
      """.data(using: .utf8)!
    XCTAssertNil(
      try JSONDecoder().decode(BudgetCategory.self, from: badJSON).colorHex)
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

  func testAddCategoryBlankIdentityBecomesNil() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir)
    let gid = try XCTUnwrap(store.addGroup(name: "Food"))
    let cid = try XCTUnwrap(
      store.addCategory(
        groupID: gid, name: "Groceries", planned: 0, emoji: "   ", colorHex: ""))
    let created = try XCTUnwrap(
      store.month.groups.first(where: { $0.id == gid })?
        .categories.first(where: { $0.id == cid }))
    XCTAssertNil(created.emoji)
    XCTAssertNil(created.colorHex)
    XCTAssertNil(created.displayEmoji)
  }

  func testSetCategoryIdentityNoOpSkipsWrite() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, _) = try await seedStore(dir: dir)
    let gid = try XCTUnwrap(store.addGroup(name: "Food"))
    let cid = try XCTUnwrap(
      store.addCategory(
        groupID: gid, name: "Groceries", planned: 0, emoji: "🛒", colorHex: "FF9F0A"))
    // Equal write is a no-op: identity unchanged and the structure clock
    // does not advance (no touchStructure).
    let before = store.structureVersion
    store.setCategoryIdentity(id: cid, emoji: "🛒", colorHex: "#ff9f0a")
    let after = try XCTUnwrap(
      store.month.groups.first(where: { $0.id == gid })?
        .categories.first(where: { $0.id == cid }))
    XCTAssertEqual(after.emoji, "🛒")
    XCTAssertEqual(after.colorHex, "FF9F0A")
    XCTAssertEqual(store.structureVersion, before)
  }
}
