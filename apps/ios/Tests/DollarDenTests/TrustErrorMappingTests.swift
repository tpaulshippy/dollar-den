import XCTest

@testable import DollarDen

/// Lane D (trust-empty-error): failure copy must stay calm and must never
/// leak file names, errno text, or HTTP bodies to the screen.
final class TrustErrorMappingTests: XCTestCase {
  // MARK: - Typed mapping

  func testSync403MapsToEnrollGuidance() {
    let message = FriendlyError.message(for: SyncClient.SyncError.http(403))
    XCTAssertTrue(message.contains("Devices"))
    XCTAssertTrue(message.contains("fresh server code"))
    XCTAssertFalse(message.contains("403"))
  }

  func testDeviceAuth403MapsToEnrollGuidance() {
    let message = FriendlyError.message(for: DeviceAuth.AuthError.http(403))
    XCTAssertTrue(message.contains("Devices"))
    XCTAssertFalse(message.contains("403"))
  }

  func testReplayStrandedMapsToClockGuidance() {
    let message = FriendlyError.message(for: SyncClient.SyncError.replayStranded)
    XCTAssertTrue(message.contains("clock"))
    XCTAssertFalse(message.lowercased().contains("replay"))
  }

  func testAlreadySyncingMapsToWaitMoment() {
    let message = FriendlyError.message(
      for: SyncEngine.SyncEngineError.alreadySyncing)
    XCTAssertEqual(message, "Sync already in progress — try again in a moment.")
  }

  // `message(for:)` delegates to `SyncEngine.mappedSyncMessage` (single
  // source since the rebase onto main), so these assert the engine's copy.

  func testMissingIdentityMapsToDevicesGuidance() {
    let message = FriendlyError.message(for: SyncClient.SyncError.missingIdentity)
    XCTAssertTrue(message.contains("Devices"))
    XCTAssertFalse(message.contains("missingIdentity"))
  }

  func testOfflineMapsToConnectionCopy() {
    let message = FriendlyError.message(for: URLError(.notConnectedToInternet))
    XCTAssertTrue(message.contains("connection"))
    XCTAssertFalse(message.contains("NSURLError"))
  }

  func testGenericErrorNeverLeaksDetail() {
    struct Weird: Error {}
    let message = FriendlyError.message(for: Weird())
    XCTAssertTrue(message.contains("Check your connection"))
    XCTAssertFalse(message.contains("Weird"))
  }

  // MARK: - Sanitize (legacy stored strings)

  func testSanitizePassesFriendlyThrough() {
    let friendly =
      "Sync not enrolled for this household — open Devices and join with a fresh server code from the host."
    XCTAssertEqual(FriendlyError.sanitize(friendly), friendly)
  }

  func testSanitizeStripsFileAndSystemDetail() {
    let raw =
      "Could not read budget-2026-12.json: The operation couldn't be completed. (Cocoa error 260.)"
    let clean = FriendlyError.sanitize(raw)
    XCTAssertTrue(clean.contains("Couldn't load your saved data"))
    XCTAssertFalse(clean.contains(".json"))
    XCTAssertFalse(clean.contains("Cocoa"))
  }

  func testSanitizeCollapsesRawSyncFailure() {
    let raw = "Sync failed: Response status code was unacceptable: 500."
    let clean = FriendlyError.sanitize(raw)
    XCTAssertTrue(clean.contains("check your connection"))
    XCTAssertFalse(clean.contains("500"))
  }

  func testSanitizeEmptyIsGeneric() {
    XCTAssertTrue(FriendlyError.sanitize("").contains("Something didn't load"))
  }

  func testSanitizeSyncClockMentionsReenroll() {
    let clean = FriendlyError.sanitize("Sync failed (replay stranded on device).")
    XCTAssertTrue(clean.contains("re-enroll"))
  }

  // MARK: - Nearing-limit guidance (read-only)

  private func category(name: String, planned: Int, spent: Int) -> BudgetCategory {
    BudgetCategory(name: name, planned: planned, spent: spent)
  }

  func testNearingThresholdBoundary() {
    let at85 = category(name: "At", planned: 10_000, spent: 8_500)
    let below = category(name: "Below", planned: 10_000, spent: 8_400)
    let nearing = SpendGuidance.nearingLimit([at85, below])
    XCTAssertEqual(nearing.map(\.category.name), ["At"])
  }

  func testNearingExcludesOverspentAndZeroPlan() {
    let over = category(name: "Over", planned: 10_000, spent: 12_000)
    let zero = category(name: "Zero", planned: 0, spent: 500)
    XCTAssertTrue(SpendGuidance.nearingLimit([over, zero]).isEmpty)
  }

  func testNearingSortsHottestFirst() {
    let warm = category(name: "Warm", planned: 10_000, spent: 8_600)
    let hot = category(name: "Hot", planned: 10_000, spent: 9_900)
    let nearing = SpendGuidance.nearingLimit([warm, hot])
    XCTAssertEqual(nearing.map(\.category.name), ["Hot", "Warm"])
    XCTAssertEqual(nearing[0].percentUsed, 0.99, accuracy: 0.001)
  }
}
