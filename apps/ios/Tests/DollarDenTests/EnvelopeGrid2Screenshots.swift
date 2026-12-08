import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import XCTest

@testable import DollarDen

/// Screenshot renderer for the envelope-grid 2.0 PR (plan 03 + plan 01 UI
/// spec). Renders `BudgetHomeView.homeVStack` — the harness-safe column
/// without navigation chrome — in light, dark, discreet, and compact+XXXL
/// configurations, writing PNGs to /tmp/dd-envelope-grid2 (never committed).
///
/// Run: `swift test --filter EnvelopeGrid2Screenshots`
/// Attach: `gh pr edit <PR> --attach` (PR assets, never `git add`).
@MainActor
final class EnvelopeGrid2Screenshots: XCTestCase {
  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func sampleMonth() -> BudgetMonth {
    let food = CategoryGroup(
      name: "Food & Drink",
      categories: [
        BudgetCategory(
          name: "Groceries and household essentials", planned: 60_000,
          spent: 54_000, emoji: "🛒", colorHex: "34C759"),
        BudgetCategory(
          name: "Dining out with friends", planned: 20_000, spent: 26_000,
          emoji: "🍜", colorHex: "FF9F0A"),
      ])
    let saving = CategoryGroup(
      name: "Saving for the big things",
      categories: [
        BudgetCategory(
          name: "Summer vacation fund", planned: 30_000, spent: 12_000,
          carryover: true, emoji: "✈️", colorHex: "BF5AF2"),
        BudgetCategory(
          name: "Emergency buffer", planned: 15_000, spent: 2_000,
          carryover: true, colorHex: "0A84FF"),
      ])
    let income = CategoryGroup(
      name: "Income",
      categories: [BudgetCategory(name: "Paycheck", planned: 0, spent: 210_000)])
    return BudgetMonth(
      monthKey: "2026-12", plannedIncome: 200_000,
      groups: [food, saving, income])
  }

  private func seedStore(dir: URL) throws -> (BudgetStore, OutboxStore) {
    struct Snap: Codable { var month: BudgetMonth; var transactions: [BudgetTransaction] }
    try JSONEncoder().encode(Snap(month: sampleMonth(), transactions: [])).write(
      to: dir.appendingPathComponent("budget-2026-12.json"), options: .atomic)
    let outbox = OutboxStore(directory: dir)
    let store = BudgetStore(monthKey: "2026-12", directory: dir, outbox: outbox)
    // Due-date chip: vacation fund due in 9 days (relative countdown copy).
    if let vacation = store.month.groups.flatMap(\.categories).first(where: { $0.name.contains("vacation") }) {
      let due = Calendar.current.date(byAdding: .day, value: 9, to: Date())!
      store.setFundState(categoryID: vacation.id, isFund: true, targetAmount: 120_000, dueDate: due)
    }
    return (store, outbox)
  }

  private func render(
    store: BudgetStore, outbox: OutboxStore, scheme: ColorScheme,
    discreet: Bool = false, compact: Bool = false,
    name: String
  ) throws {
    UserDefaults.standard.set(discreet, forKey: DiscreetMode.key)
    UserDefaults.standard.set(compact, forKey: CompactRows.key)
    defer {
      UserDefaults.standard.set(false, forKey: DiscreetMode.key)
      UserDefaults.standard.set(false, forKey: CompactRows.key)
    }
    // Opaque page backdrop (what the NavigationStack gives on device):
    // without it the renderer composites over transparency and light-mode
    // ink vanishes in the viewer.
    let page: Color = scheme == .dark ? .black : Color(white: 0.95)
    let view = BudgetHomeView(store: store, outbox: outbox).homeVStack()
      .frame(width: 390)
      .background(page)
      .environment(\.colorScheme, scheme)
    // CGImage + ImageIO (not AppKit/NSImage) so this harness also compiles
    // for the iOS test destination, not just the macOS host.
    let renderer = ImageRenderer(content: view)
    renderer.scale = 2
    guard let cg = renderer.cgImage else {
      throw NSError(domain: "screenshots", code: 1, userInfo: [NSLocalizedDescriptionKey: "ImageRenderer produced no image (\(name))"])
    }
    let outDir = URL(fileURLWithPath: "/tmp/dd-envelope-grid2")
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    let outURL = outDir.appendingPathComponent("\(name).png")
    guard let dest = CGImageDestinationCreateWithURL(outURL as CFURL, "public.png" as CFString, 1, nil) else {
      throw NSError(domain: "screenshots", code: 2, userInfo: [NSLocalizedDescriptionKey: "CGImageDestination failed (\(name))"])
    }
    CGImageDestinationAddImage(dest, cg, nil)
    guard CGImageDestinationFinalize(dest) else {
      throw NSError(domain: "screenshots", code: 3, userInfo: [NSLocalizedDescriptionKey: "PNG finalize failed (\(name))"])
    }
  }

  func testRenderEnvelopeGridShots() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (store, outbox) = try seedStore(dir: dir)
    try render(store: store, outbox: outbox, scheme: .light, name: "budget-light")
    try render(store: store, outbox: outbox, scheme: .dark, name: "budget-dark")
    try render(
      store: store, outbox: outbox, scheme: .dark, discreet: true,
      name: "budget-discreet-dark")
    try render(
      store: store, outbox: outbox, scheme: .light, compact: true,
      name: "budget-compact")
  }
}
