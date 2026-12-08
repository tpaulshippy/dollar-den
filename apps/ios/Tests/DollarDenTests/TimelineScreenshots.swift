import Foundation
import SwiftUI
import XCTest

@testable import DollarDen

/// Throwaway screenshot generator (not a regression test): renders the
/// paycheck timeline light/dark and writes PNGs for the PR. Deleted before
/// merge... actually kept: asserts render non-nil, writes to tmp.
final class TimelineScreenshots: XCTestCase {
  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private struct Snap: Codable { var month: BudgetMonth; var transactions: [BudgetTransaction] }

  @MainActor
  func testRenderTimelineLightDark() async throws {
    let payID = UUID()
    let rent = UUID()
    let insurance = UUID()
    let groceries = UUID()
    let month = BudgetMonth(
      monthKey: "2026-12", plannedIncome: 0,
      groups: [
        CategoryGroup(
          name: "Income", categories: [BudgetCategory(id: payID, name: "Paycheck", planned: 0)]),
        CategoryGroup(
          name: "Bills",
          categories: [
            BudgetCategory(id: rent, name: "Rent", planned: 150_000),
            BudgetCategory(id: insurance, name: "Car insurance", planned: 12_000),
            BudgetCategory(id: groceries, name: "Groceries", planned: 40_000),
          ]),
      ])
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    try JSONEncoder().encode(Snap(month: month, transactions: [])).write(
      to: dir.appendingPathComponent("budget-2026-12.json"), options: .atomic)
    let store = BudgetStore(
      monthKey: "2026-12", directory: dir, outbox: OutboxStore(directory: dir))
    var comps = DateComponents()
    comps.year = 2026
    comps.month = 12
    comps.day = 5
    let d1 = Calendar.current.date(from: comps)!
    comps.day = 19
    let d2 = Calendar.current.date(from: comps)!
    store.addIncomeExpectation(
      name: "Paycheck", incomeCategoryID: payID, expectedAmount: 200_000, expectedDate: d1)
    let side = store.ensureIncomeCategory(named: "Side gig")!
    store.addIncomeExpectation(
      name: "Side gig", incomeCategoryID: side, expectedAmount: 80_000, expectedDate: d2)
    // Make one bill a dated fund so the timeline shows a due chip.
    store.setFundState(categoryID: insurance, isFund: true, targetAmount: 72_000, dueDate: d2)

    #if os(macOS)
      let out = URL(fileURLWithPath: "/tmp/dd-timeline")
      try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
      for scheme in [ColorScheme.light, ColorScheme.dark] {
        // Harness flags off: the CPU renderer bakes a "no drop" badge onto
        // drop targets and cannot lay out ScrollView content — on device both
        // stay on (a drop target shows nothing until a real drag hovers it).
        let view = PaycheckTimelineView(
          store: store, dropsEnabled: false, showsRail: false
        )
        .frame(width: 390)
        .background(scheme == .light ? Color.white : Color.black)
        .environment(\.colorScheme, scheme)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        guard let image = renderer.nsImage else {
          XCTFail("render failed (\(scheme == .light ? "light" : "dark"))")
          continue
        }
        let name = scheme == .light ? "timeline-light.png" : "timeline-dark.png"
        let url = out.appendingPathComponent(name)
        guard let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:])
        else {
          XCTFail("png encode failed (\(name))")
          continue
        }
        try png.write(to: url)
      }
    #else
      throw XCTSkip("screenshots render on macOS only")
    #endif
  }
}
