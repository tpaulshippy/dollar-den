#if os(macOS)
  import AppKit
  import Foundation
  import SwiftUI
  import XCTest

  @testable import DollarDen

  /// Lane G screenshot harness (plan 03 screenshot-worthy moments): renders
  /// the Insights stack + delight cards in light and dark via ImageRenderer
  /// and writes PNGs outside the repo. Runs only when `DD_SCREENSHOTS=1`
  /// (local proof for the PR) so CI stays file-clean.
  @MainActor
  final class TrustDelightScreenshots: XCTestCase {
    private func dec(_ day: Int) -> Date {
      var comps = DateComponents()
      comps.year = 2026
      comps.month = 12
      comps.day = day
      comps.hour = 12
      return Calendar.current.date(from: comps) ?? Date()
    }

    private func fixture() throws -> (BudgetStore, DenRouter) {
      let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString)
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      let groceries = BudgetCategory(name: "Groceries", planned: 60_000, spent: 42_000)
      let fun = BudgetCategory(name: "Fun", planned: 30_000, spent: 26_500)
      let transit = BudgetCategory(name: "Transit", planned: 10_000, spent: 8_400)
      let salary = BudgetCategory(name: "Salary", spent: 185_000)
      let month = BudgetMonth(
        monthKey: "2026-12", plannedIncome: 200_000,
        groups: [
          CategoryGroup(name: "Income", categories: [salary]),
          CategoryGroup(
            name: "Everyday", categories: [groceries, fun, transit]),
        ])
      struct Snap: Codable { var month: BudgetMonth; var transactions: [BudgetTransaction] }
      let txs = [
        BudgetTransaction(
          date: dec(1), payee: "Store", categoryID: groceries.id, amountCents: 2_500,
          cleared: true),
        BudgetTransaction(
          date: dec(2), payee: "Cafe", categoryID: fun.id, amountCents: 1_800,
          cleared: true),
        BudgetTransaction(
          date: dec(4), payee: "Market", categoryID: groceries.id, amountCents: 6_200,
          cleared: true),
        BudgetTransaction(
          date: dec(7), payee: "Cinema", categoryID: fun.id, amountCents: 3_400,
          cleared: true),
        BudgetTransaction(
          date: dec(9), payee: "Bus", categoryID: transit.id, amountCents: 900,
          cleared: true),
        BudgetTransaction(
          date: dec(12), payee: "Bakery", categoryID: groceries.id, amountCents: 1_200,
          cleared: true),
        BudgetTransaction(
          date: dec(15), payee: "Arcade", categoryID: fun.id, amountCents: 4_100,
          cleared: false),
        BudgetTransaction(
          date: dec(21), payee: "Deli", categoryID: groceries.id, amountCents: 2_300,
          cleared: true),
      ]
      try JSONEncoder().encode(Snap(month: month, transactions: txs)).write(
        to: dir.appendingPathComponent("budget-2026-12.json"), options: .atomic)
      let outbox = OutboxStore(directory: dir)
      let store = BudgetStore(monthKey: "2026-12", directory: dir, outbox: outbox)
      return (store, DenRouter())
    }

    private func trend() -> [TrendPoint] {
      ["2026-07", "2026-08", "2026-09", "2026-10", "2026-11", "2026-12"].enumerated().map {
        i, key in
        TrendPoint(
          monthKey: key, planned: 100_000, spent: 60_000 + i * 5_000)
      }
    }

    private func sparks() -> [AccountSpark] {
      [
        AccountSpark(
          id: UUID(), nickname: "Checking", closed: false,
          points: [120_000, 135_000, 128_000, 142_000, 150_000, 148_000]),
        AccountSpark(
          id: UUID(), nickname: "Savings", closed: false,
          points: [80_000, 82_000, 85_000, 83_000, 88_000, 91_000]),
      ]
    }

    private func png(_ view: some View, width: CGFloat = 390, named name: String) throws {
      let renderer = ImageRenderer(content: view.frame(width: width))
      renderer.scale = 2
      guard let cgImage = renderer.cgImage else {
        XCTFail("ImageRenderer produced no image for \(name)")
        return
      }
      let rep = NSBitmapImageRep(cgImage: cgImage)
      guard let data = rep.representation(using: .png, properties: [:]) else {
        XCTFail("PNG encoding failed for \(name)")
        return
      }
      let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
        "dd-trust-delight", isDirectory: true)
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      let url = dir.appendingPathComponent(name)
      try data.write(to: url)
      print("SCREENSHOT \(url.path)")
    }

    func testDelightScreenshots() async throws {
      guard ProcessInfo.processInfo.environment["DD_SCREENSHOTS"] == "1" else {
        throw XCTSkip("Set DD_SCREENSHOTS=1 to render PR proof shots.")
      }
      let (store, router) = try fixture()
      // Work-hours ON at $20/h for the light/dark stack shots.
      UserDefaults.standard.set(true, forKey: "dd.workHoursEnabled")
      UserDefaults.standard.set(2_000, forKey: "dd.hourlyWageCents")
      defer {
        UserDefaults.standard.removeObject(forKey: "dd.workHoursEnabled")
        UserDefaults.standard.removeObject(forKey: "dd.hourlyWageCents")
      }
      let live = await store.month
      let liveTxs = await store.transactions
      let curve = paceCurve(month: live, transactions: liveTxs)

      // NOTE: render dark FIRST — `preferredColorScheme(.light)` on the
      // light stack poisons later ImageRenderer traits in-process.
      // Dark: `.environment` override over an explicit true-black background.
      let stackDark = InsightsView(
        store: store, router: router, preloadedTrend: trend(),
        preloadedSparks: sparks()
      ).contentStack
        .environment(\.colorScheme, .dark)
        .background(Color.black)
      try png(stackDark, named: "insights-dark.png")

      let stackLight = InsightsView(
        store: store, router: router, preloadedTrend: trend(),
        preloadedSparks: sparks()
      ).contentStack
        .preferredColorScheme(.light)
        .background(Color.white)
      try png(stackLight, named: "insights-light.png")

      let heatDark = SpendHeatmapCard(monthKey: "2026-12", points: curve)
        .preferredColorScheme(.dark)
        .background(Color.black)
        .padding()
      try png(heatDark, width: 390, named: "heatmap-dark.png")

      let quizWin = AwarenessQuizCard(
        monthKey: "2026-12", month: live, transactions: liveTxs, previewScore: 3
      ).preferredColorScheme(.light)
        .background(Color.white)
        .padding()
      try png(quizWin, width: 390, named: "quiz-win-light.png")
    }
  }
#endif
