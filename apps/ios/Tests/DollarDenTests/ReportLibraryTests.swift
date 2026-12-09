import Foundation
import XCTest

@testable import DollarDen

/// ReportLibrary persistence (review P1-6): add/remove/sort round-trip and
/// corrupt-blob clobber protection. View-layer only — no store I/O.
@MainActor
final class ReportLibraryTests: XCTestCase {
  private func freshDefaults() -> UserDefaults {
    let suite = "test.reports.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    return defaults
  }

  private func spec(
    _ mode: ReportMode = .total, _ split: ReportSplit = .category,
    _ flow: ReportFlow = .payments
  ) -> ReportSpec {
    ReportSpec(mode: mode, split: split, flow: flow)
  }

  func testAddSortsNewestFirst() {
    let defaults = freshDefaults()
    let library = ReportLibrary(defaults: defaults)
    XCTAssertTrue(library.reports.isEmpty)
    library.add(
      name: "First", spec: spec(.total, .category, .payments))
    // Backdate the first row in the blob so ordering is deterministic.
    var stored = library.reports
    stored[0].createdAt = Date(timeIntervalSince1970: 1_000)
    let data = try! JSONEncoder().encode(stored)
    defaults.set(data, forKey: "dollar-den.saved-reports.v1")
    let reloaded = ReportLibrary(defaults: defaults)
    reloaded.add(name: "Second", spec: spec(.overTime, .payee, .net))
    XCTAssertEqual(reloaded.reports.map(\.name), ["Second", "First"])
    XCTAssertEqual(reloaded.reports.count, 2)
  }

  func testAddTrimsAndRejectsBlank() {
    let defaults = freshDefaults()
    let library = ReportLibrary(defaults: defaults)
    library.add(name: "   ", spec: spec())
    XCTAssertTrue(library.reports.isEmpty)
    library.add(name: "  Dining  ", spec: spec())
    XCTAssertEqual(library.reports.first?.name, "Dining")
  }

  func testRemovePersists() {
    let defaults = freshDefaults()
    let library = ReportLibrary(defaults: defaults)
    library.add(name: "A", spec: spec(.total, .category, .payments))
    library.add(name: "B", spec: spec(.total, .payee, .payments))
    XCTAssertEqual(library.reports.count, 2)
    let victim = library.reports.first(where: { $0.name == "A" })!
    library.remove(id: victim.id)
    XCTAssertEqual(library.reports.map(\.name), ["B"])
    // Reload from the blob — the removal stuck.
    let reloaded = ReportLibrary(defaults: defaults)
    XCTAssertEqual(reloaded.reports.map(\.name), ["B"])
  }

  func testCorruptDataNeverClobbers() throws {
    let defaults = freshDefaults()
    let key = "dollar-den.saved-reports.v1"
    defaults.set("not-json".data(using: .utf8)!, forKey: key)
    let library = ReportLibrary(defaults: defaults)
    XCTAssertTrue(library.reports.isEmpty)
    // Add/remove must refuse to persist over the corrupt blob.
    library.add(name: "New", spec: spec())
    XCTAssertEqual(library.reports.count, 1)
    XCTAssertEqual(
      defaults.data(forKey: key), "not-json".data(using: .utf8),
      "corrupt blob must survive an add")
    library.remove(id: library.reports.first!.id)
    XCTAssertEqual(
      defaults.data(forKey: key), "not-json".data(using: .utf8),
      "corrupt blob must survive a remove")
    // And the blob still decodes as corrupt on reload (in-memory rows gone).
    let reloaded = ReportLibrary(defaults: defaults)
    XCTAssertTrue(reloaded.reports.isEmpty)
  }

  func testRoundTripAcrossInstances() {
    let defaults = freshDefaults()
    let library = ReportLibrary(defaults: defaults)
    library.add(name: "Over time", spec: spec(.overTime, .month, .net))
    let reloaded = ReportLibrary(defaults: defaults)
    XCTAssertEqual(reloaded.reports.count, 1)
    XCTAssertEqual(reloaded.reports.first?.spec.mode, .overTime)
    XCTAssertEqual(reloaded.reports.first?.spec.split, .month)
    XCTAssertEqual(reloaded.reports.first?.spec.flow, .net)
  }
}
