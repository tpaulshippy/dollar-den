import Foundation
import XCTest

@testable import DollarDen

/// Lane trust-invites: invite/router state tests.
///
/// Covers the pure state behind `DeviceEnrollmentView` (server-invite
/// expiry/countdown, the two-tap erase-and-switch gate, the converge
/// checklist) plus the `EnrolledDevice` label rule. `DenRouter`'s one-shot
/// consume/clear semantics stay covered by `DenRouterTests` in the same
/// suite — the Devices flow adds no router surface (Settings always shows
/// the Devices section), so there is nothing new to route.
final class DeviceInviteTests: XCTestCase {
  // MARK: - Server-invite expiry

  func testParseExpiryAcceptsFractionalAndWholeSeconds() {
    XCTAssertEqual(
      DeviceInviteSupport.parseExpiry("2026-12-08T12:34:56.789Z"),
      Date(timeIntervalSince1970: 1_796_733_296.789))
    XCTAssertEqual(
      DeviceInviteSupport.parseExpiry("2026-12-08T12:34:56Z"),
      Date(timeIntervalSince1970: 1_796_733_296))
    XCTAssertNil(DeviceInviteSupport.parseExpiry("not-a-date"))
    XCTAssertNil(DeviceInviteSupport.parseExpiry(""))
  }

  func testCountdownBoundaries() {
    let now = Date(timeIntervalSince1970: 1_000_000)
    XCTAssertEqual(
      DeviceInviteSupport.countdownString(until: now.addingTimeInterval(3600), now: now),
      "1h 0m left")
    XCTAssertEqual(
      DeviceInviteSupport.countdownString(until: now.addingTimeInterval(3599), now: now),
      "59m 59s left")
    XCTAssertEqual(
      DeviceInviteSupport.countdownString(until: now.addingTimeInterval(60), now: now),
      "1m 00s left")
    XCTAssertEqual(
      DeviceInviteSupport.countdownString(until: now.addingTimeInterval(1), now: now),
      "0m 01s left")
  }

  func testIsExpiredFailsClosed() {
    let now = Date(timeIntervalSince1970: 1_000_000)
    // Unparseable/absent expiry must never render as still-valid.
    XCTAssertTrue(DeviceInviteSupport.isExpired(nil, now: now))
    XCTAssertFalse(DeviceInviteSupport.isExpired(now.addingTimeInterval(10), now: now))
    XCTAssertTrue(DeviceInviteSupport.isExpired(now, now: now))
    XCTAssertTrue(DeviceInviteSupport.isExpired(now.addingTimeInterval(-1), now: now))
  }

  func testVoiceOverExpiryIsMinuteGrained() {
    let now = Date(timeIntervalSince1970: 1_000_000)
    let spoken = DeviceInviteSupport.voiceOverExpiry(
      for: now.addingTimeInterval(3661), now: now)
    XCTAssertTrue(spoken.hasSuffix("1 hour 1 minute left"), spoken)
    XCTAssertFalse(spoken.contains("s left"), spoken)
    XCTAssertEqual(DeviceInviteSupport.voiceOverExpiry(for: nil, now: now), "Expired")
    XCTAssertEqual(
      DeviceInviteSupport.voiceOverExpiry(for: now.addingTimeInterval(-5), now: now),
      "Expired")
  }

  func testCountdownCollapsesHoursThenTicksSeconds() {
    let now = Date(timeIntervalSince1970: 1_000_000)
    let hours = now.addingTimeInterval(23 * 3600 + 12 * 60)
    XCTAssertEqual(
      DeviceInviteSupport.countdownString(until: hours, now: now), "23h 12m left")
    let minutes = now.addingTimeInterval(12 * 60 + 3)
    XCTAssertEqual(
      DeviceInviteSupport.countdownString(until: minutes, now: now), "12m 03s left")
  }

  func testCountdownExpiredAtZeroAndPast() {
    let now = Date(timeIntervalSince1970: 1_000_000)
    XCTAssertEqual(DeviceInviteSupport.countdownString(until: now, now: now), "Expired")
    XCTAssertEqual(
      DeviceInviteSupport.countdownString(
        until: now.addingTimeInterval(-1), now: now),
      "Expired")
    XCTAssertLessThanOrEqual(
      DeviceInviteSupport.secondsRemaining(until: now.addingTimeInterval(-5), now: now), 0)
  }

  func testExpiryStringNamesTheDate() {
    let expiry = Date(timeIntervalSince1970: 1_000_000)
    let rendered = DeviceInviteSupport.expiryString(for: expiry)
    XCTAssertTrue(rendered.hasPrefix("Expires "))
    XCTAssertGreaterThan(rendered.count, "Expires ".count)
  }

  // MARK: - Two-tap erase-and-switch gate

  func testGateProceedsForSameOrMissingHousehold() {
    // Same household: immediate join, no gate.
    XCTAssertEqual(
      DeviceInviteSupport.evaluateJoinTap(
        candidate: "code", candidateHouseholdId: "hh-a",
        currentHouseholdId: "hh-a", armedCode: nil),
      .proceed)
    // No household yet (first claim): immediate join, no gate.
    XCTAssertEqual(
      DeviceInviteSupport.evaluateJoinTap(
        candidate: "code", candidateHouseholdId: "hh-a",
        currentHouseholdId: nil, armedCode: nil),
      .proceed)
    XCTAssertEqual(
      DeviceInviteSupport.evaluateJoinTap(
        candidate: "code", candidateHouseholdId: "hh-a",
        currentHouseholdId: "", armedCode: nil),
      .proceed)
  }

  func testGateArmsFirstTapConfirmsIdenticalSecondTap() {
    // Different household, first tap: arm, do not proceed.
    XCTAssertEqual(
      DeviceInviteSupport.evaluateJoinTap(
        candidate: "code", candidateHouseholdId: "hh-b",
        currentHouseholdId: "hh-a", armedCode: nil),
      .armGate)
    // Identical second tap: confirmed (the view then erases + switches).
    XCTAssertEqual(
      DeviceInviteSupport.evaluateJoinTap(
        candidate: "code", candidateHouseholdId: "hh-b",
        currentHouseholdId: "hh-a", armedCode: "code"),
      .confirmed)
    // A different code after arming re-arms (edits disarm in the view, but
    // a *different* pasted code must never confirm).
    XCTAssertEqual(
      DeviceInviteSupport.evaluateJoinTap(
        candidate: "other", candidateHouseholdId: "hh-b",
        currentHouseholdId: "hh-a", armedCode: "code"),
      .armGate)
  }

  // MARK: - Converge checklist

  func testConvergeStepsAreStableAndUnique() {
    let steps = DeviceInviteSupport.convergeSteps
    XCTAssertEqual(steps.count, 4)
    XCTAssertEqual(Set(steps.map(\.id)).count, steps.count)
    // All four ids are persisted-checkmark keys: renaming any breaks
    // existing completions, so pin the full set.
    XCTAssertEqual(
      Set(steps.map(\.id)), ["host-code", "joiner-joins", "both-sync", "compare"])
    // Copy must only reference gestures/labels that exist in the UI.
    XCTAssertFalse(steps.contains { $0.detail.contains("pull to refresh") })
  }

  func testChecklistPersistsPerHouseholdAndResets() {
    let household = "test-checklist-\(UUID().uuidString)"
    defer { DeviceInviteSupport.resetChecklist(for: household) }
    XCTAssertTrue(DeviceInviteSupport.completedSteps(for: household).isEmpty)

    DeviceInviteSupport.setStep("host-code", completed: true, for: household)
    DeviceInviteSupport.setStep("compare", completed: true, for: household)
    XCTAssertEqual(
      DeviceInviteSupport.completedSteps(for: household),
      ["compare", "host-code"])

    // Unchecking removes; other households are unaffected.
    DeviceInviteSupport.setStep("host-code", completed: false, for: household)
    XCTAssertEqual(DeviceInviteSupport.completedSteps(for: household), ["compare"])
    XCTAssertTrue(
      DeviceInviteSupport.completedSteps(for: "unrelated-\(household)").isEmpty)

    DeviceInviteSupport.resetChecklist(for: household)
    XCTAssertTrue(DeviceInviteSupport.completedSteps(for: household).isEmpty)
  }

  // MARK: - Enrolled-device labels

  func testEnrolledDevicePayloadToleratesNullFields() {
    // One null row must not fail the whole list decode.
    let json = #"{"deviceId":"abc","displayName":null,"boundAt":null}"#
    let payload = try? JSONDecoder().decode(
      DeviceAuth.EnrolledDevicePayload.self, from: Data(json.utf8))
    XCTAssertEqual(payload?.deviceId, "abc")
    XCTAssertNil(payload?.displayName)
    XCTAssertNil(payload?.boundAt)
  }

  func testEnrolledDeviceLabelPrefersDisplayName() {
    let named = DeviceAuth.EnrolledDevice(
      deviceId: "12345678-aaaa-bbbb-cccc-1234567890ab",
      displayName: "Aiko's iPhone", boundAt: nil)
    XCTAssertEqual(named.label, "Aiko's iPhone")
    let unnamed = DeviceAuth.EnrolledDevice(
      deviceId: "12345678-aaaa-bbbb-cccc-1234567890ab",
      displayName: "", boundAt: nil)
    XCTAssertTrue(unnamed.label.hasPrefix("Device …"))
    XCTAssertTrue(unnamed.label.hasSuffix("90ab"))
  }
}
