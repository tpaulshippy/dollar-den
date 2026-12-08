import Foundation
import XCTest

@testable import DollarDen

/// Lane A trust-onboarding: seen-flag, one-tap fund-your-first-envelope,
/// reversible sample household. View copy lives in `TodayView`/`SettingsView`;
/// this pins the `Onboarding` state machine (UserDefaults + store APIs only —
/// no Budget math, rules, import, reflect, or debt logic).
@MainActor
final class OnboardingTests: XCTestCase {
  private var savedSeen: Bool = false
  private var savedHadSeenKey = false
  private var savedGroups: Data?
  private var savedTxs: Data?

  override func setUp() {
    super.setUp()
    savedHadSeenKey =
      UserDefaults.standard.object(forKey: Onboarding.seenKey) != nil
    savedSeen = UserDefaults.standard.bool(forKey: Onboarding.seenKey)
    savedGroups = UserDefaults.standard.data(forKey: Onboarding.sampleGroupsKey)
    savedTxs = UserDefaults.standard.data(
      forKey: Onboarding.sampleTransactionsKey)
    Onboarding.resetForTesting()
  }

  override func tearDown() {
    Onboarding.resetForTesting()
    if savedHadSeenKey {
      UserDefaults.standard.set(savedSeen, forKey: Onboarding.seenKey)
    }
    if let savedGroups {
      UserDefaults.standard.set(savedGroups, forKey: Onboarding.sampleGroupsKey)
    }
    if let savedTxs {
      UserDefaults.standard.set(
        savedTxs, forKey: Onboarding.sampleTransactionsKey)
    }
    super.tearDown()
  }

  private func makeStore() throws -> BudgetStore {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString)
    try FileManager.default.createDirectory(
      at: dir, withIntermediateDirectories: true)
    let outbox = OutboxStore(directory: dir)
    return BudgetStore(monthKey: "2026-12", directory: dir, outbox: outbox)
  }

  func testSeenFlagStartsFalseAndSticks() {
    XCTAssertFalse(Onboarding.hasSeen)
    Onboarding.markSeen()
    XCTAssertTrue(Onboarding.hasSeen)
  }

  func testShouldShowOnlyForUnseenNewHousehold() throws {
    let store = try makeStore()
    XCTAssertTrue(Onboarding.shouldShow(for: store))
    Onboarding.markSeen()
    XCTAssertFalse(Onboarding.shouldShow(for: store))
  }

  func testShouldShowFalseOnceHouseholdHasPlan() throws {
    let store = try makeStore()
    Onboarding.fundFirstEnvelope(store: store)
    // Seen now, but even ignoring the flag a funded household is not new:
    // simulate an unseen-but-funded household.
    UserDefaults.standard.removeObject(forKey: Onboarding.seenKey)
    XCTAssertFalse(Onboarding.shouldShow(for: store))
  }

  func testFundFirstEnvelopeCreatesStarterPlan() throws {
    let store = try makeStore()
    Onboarding.fundFirstEnvelope(store: store)
    XCTAssertEqual(store.month.plannedIncome, 300_000)
    let essentials = store.month.groups.first(where: { $0.name == "Essentials" })
    XCTAssertNotNil(essentials)
    XCTAssertEqual(
      essentials?.categories.first(where: { $0.name == "Groceries" })?.planned,
      40_000)
    XCTAssertTrue(Onboarding.hasSeen)
  }

  func testFundFirstEnvelopeIsIdempotentAndPreservesExisting() throws {
    let store = try makeStore()
    store.setPlannedIncome(500_000)
    Onboarding.fundFirstEnvelope(store: store)
    Onboarding.fundFirstEnvelope(store: store)
    // Existing income is never overwritten; the starter group lands once.
    XCTAssertEqual(store.month.plannedIncome, 500_000)
    XCTAssertEqual(
      store.month.groups.filter({ $0.name == "Essentials" }).count, 1)
  }

  func testSampleLoadsAndDiscardsCleanly() throws {
    let store = try makeStore()
    XCTAssertFalse(Onboarding.hasSample)
    Onboarding.loadSample(store: store)
    XCTAssertTrue(Onboarding.hasSample)
    XCTAssertEqual(store.month.groups.count, 3)
    XCTAssertTrue(
      store.month.groups.allSatisfy({ $0.name.hasPrefix("Sample · ") }))
    // Second load is a no-op (no duplicate groups).
    Onboarding.loadSample(store: store)
    XCTAssertEqual(store.month.groups.count, 3)
    // Discard removes seeded groups and trashes seeded transactions,
    // leaving the store empty — and keeps the seen-flag (no nag-back).
    Onboarding.discardSample(store: store)
    XCTAssertFalse(Onboarding.hasSample)
    XCTAssertTrue(store.month.groups.isEmpty)
    XCTAssertTrue(store.transactions.allSatisfy({ $0.deletedAt != nil }))
    XCTAssertTrue(Onboarding.hasSeen)
  }

  func testDiscardLeavesUserContentAlone() throws {
    let store = try makeStore()
    Onboarding.loadSample(store: store)
    // User adds their own envelope alongside the sample.
    let ownGroup = store.addGroup(name: "Essentials")
    XCTAssertNotNil(ownGroup)
    Onboarding.discardSample(store: store)
    XCTAssertEqual(store.month.groups.map(\.name), ["Essentials"])
  }
}
