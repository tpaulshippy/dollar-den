#if os(macOS)
  import AppKit
  import Foundation
  import SwiftUI
  import XCTest

  @testable import DollarDen

  /// PR proof shots for deleted-is-gone: a $100 Cash wallet whose $10
  /// Groceries row sits in Trash must read Balance $100.00 (the trashed
  /// row is out of the derived balance, and the copy says so). Synthetic
  /// data only. Runs only with `DD_DELETED_SHOTS=1`, writes outside the
  /// repo. Dark first: a light `preferredColorScheme` poisons later
  /// renders (see ImportScreenshots).
  @MainActor
  final class DeletedIsGoneScreenshots: XCTestCase {
    private struct Snap: Codable {
      var month: BudgetMonth
      var transactions: [BudgetTransaction]
    }

    private func png(
      _ view: some View, scheme: ColorScheme, background: Color, named name: String
    ) throws {
      let renderer = ImageRenderer(
        content: ZStack {
          background
          NavigationStack { view }
        }
        .environment(\.colorScheme, scheme)
        .frame(width: 390, height: 700))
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
        "dd-deleted-is-gone-shots", isDirectory: true)
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      let url = dir.appendingPathComponent(name)
      try data.write(to: url)
      print("SCREENSHOT \(url.path)")
    }

    func testDeletedIsGoneScreenshots() throws {
      guard ProcessInfo.processInfo.environment["DD_DELETED_SHOTS"] == "1" else {
        throw XCTSkip("Set DD_DELETED_SHOTS=1 to render PR proof shots.")
      }
      let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString)
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: dir) }
      try JSONEncoder().encode(
        Snap(month: BudgetMonth(monthKey: "2026-12"), transactions: [])
      ).write(
        to: dir.appendingPathComponent("budget-2026-12.json"), options: .atomic)
      let outbox = OutboxStore(directory: dir)
      let store = BudgetStore(monthKey: "2026-12", directory: dir, outbox: outbox)
      let cash = try XCTUnwrap(
        store.addAccount(kind: .cash, nickname: "Cash", startingBalance: 10_000))
      let groceries = BudgetTransaction(
        payee: "Groceries", amountCents: 1_000, accountID: cash)
      store.addTransaction(groceries)
      store.trashTransaction(id: groceries.id)
      XCTAssertEqual(store.currentBalance(accountID: cash), 10_000)

      try png(
        AccountDetailView(store: store, accountID: cash),
        scheme: .dark, background: Color.black,
        named: "account-trashed-refund-dark.png")
      try png(
        AccountDetailView(store: store, accountID: cash),
        scheme: .light, background: Color.white,
        named: "account-trashed-refund-light.png")
    }
  }
#endif
