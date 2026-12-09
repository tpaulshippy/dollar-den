import Foundation
import XCTest

@testable import DollarDen

/// Lane F reminders: soft-ask, daily log-expenses nudge at a picked time,
/// next-fire preview, off stays off. All scheduling goes through a fake —
/// these tests never touch `UNUserNotificationCenter`.
final class ReminderSettingsTests: XCTestCase {
  private final class FakeScheduler: ReminderScheduler {
    struct Request: Equatable {
      var id: String
      var time: ReminderSettings.DayTime
      var title: String
      var body: String
    }
    var scheduled: [Request] = []
    var cancelled: [String] = []
    /// `ReminderSettings.isEnabled` observed inside each `cancel()` — the
    /// disable path must cancel BEFORE persisting `false`.
    var enabledAtCancel: [Bool] = []

    func scheduleDaily(
      id: String, time: ReminderSettings.DayTime, title: String, body: String
    ) {
      scheduled.removeAll(where: { $0.id == id })
      scheduled.append(Request(id: id, time: time, title: title, body: body))
    }

    func cancel(id: String) {
      cancelled.append(id)
      enabledAtCancel.append(ReminderSettings.isEnabled)
      scheduled.removeAll(where: { $0.id == id })
    }
  }

  private var suiteName: String!
  private var suite: UserDefaults!
  private var saved: UserDefaults!
  private var fake: FakeScheduler!

  override func setUp() {
    super.setUp()
    suiteName = "test-reminders-\(UUID().uuidString)"
    suite = UserDefaults(suiteName: suiteName)!
    saved = ReminderSettings.defaults
    ReminderSettings.defaults = suite
    fake = FakeScheduler()
  }

  override func tearDown() {
    ReminderSettings.defaults = saved
    suite.removePersistentDomain(forName: suiteName)
    super.tearDown()
  }

  private func date(
    _ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int, _ s: Int = 0,
    calendar: Calendar = Calendar(identifier: .gregorian)
  ) -> Date {
    var components = DateComponents()
    components.year = y
    components.month = m
    components.day = d
    components.hour = h
    components.minute = min
    components.second = s
    return calendar.date(from: components)!
  }

  /// America/Denver Gregorian calendar (DST transitions pinned below).
  private var denver: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "America/Denver")!
    calendar.locale = Locale(identifier: "en_US_POSIX")
    return calendar
  }

  // MARK: - Defaults

  func testDefaultOffWithEightPMFireTime() {
    XCTAssertFalse(ReminderSettings.isEnabled, "reminders default OFF")
    XCTAssertFalse(ReminderSettings.softAsked)
    XCTAssertEqual(
      ReminderSettings.time,
      ReminderSettings.DayTime(hour: 20, minute: 0))
  }

  func testCorruptTimeFallsBackToDefault() {
    suite.set(99, forKey: ReminderSettings.hourKey)
    suite.set(-3, forKey: ReminderSettings.minuteKey)
    XCTAssertEqual(
      ReminderSettings.time,
      ReminderSettings.DayTime(hour: 20, minute: 0))
  }

  // MARK: - Next-fire math

  func testNextFireLaterToday() {
    let now = date(2026, 12, 8, 9, 0)
    let fire = ReminderSettings.nextFire(
      after: now, at: ReminderSettings.DayTime(hour: 20, minute: 0),
      calendar: Calendar(identifier: .gregorian))
    XCTAssertEqual(fire, date(2026, 12, 8, 20, 0))
  }

  func testNextFireTomorrowWhenTimePassed() {
    let now = date(2026, 12, 8, 21, 30)
    let fire = ReminderSettings.nextFire(
      after: now, at: ReminderSettings.DayTime(hour: 8, minute: 0),
      calendar: Calendar(identifier: .gregorian))
    XCTAssertEqual(fire, date(2026, 12, 9, 8, 0))
  }

  func testNextFireAtExactMinuteRollsToTomorrow() {
    let now = date(2026, 12, 8, 20, 0)
    let fire = ReminderSettings.nextFire(
      after: now, at: ReminderSettings.DayTime(hour: 20, minute: 0),
      calendar: Calendar(identifier: .gregorian))
    XCTAssertEqual(
      fire, date(2026, 12, 9, 20, 0),
      "fire time is strictly after now — equality means tomorrow")
  }

  func testNextFireJustBeforeTheMinuteStaysToday() {
    let now = date(2026, 12, 8, 19, 59, 59)
    let fire = ReminderSettings.nextFire(
      after: now, at: ReminderSettings.DayTime(hour: 20, minute: 0),
      calendar: Calendar(identifier: .gregorian))
    XCTAssertEqual(fire, date(2026, 12, 8, 20, 0))
  }

  // MARK: - Preview

  func testPreviewTodayAndTomorrow() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    calendar.locale = Locale(identifier: "en_US_POSIX")
    let now = date(2026, 12, 8, 9, 0, calendar: calendar)
    XCTAssertEqual(
      ReminderSettings.preview(
        now: now, at: ReminderSettings.DayTime(hour: 20, minute: 0),
        calendar: calendar),
      "Today at 8:00 PM")
    XCTAssertEqual(
      ReminderSettings.preview(
        now: now, at: ReminderSettings.DayTime(hour: 8, minute: 0),
        calendar: calendar),
      "Tomorrow at 8:00 AM")
    XCTAssertEqual(
      ReminderSettings.preview(
        now: now, at: ReminderSettings.DayTime(hour: 0, minute: 5),
        calendar: calendar),
      "Tomorrow at 12:05 AM")
    XCTAssertEqual(
      ReminderSettings.preview(
        now: now, at: ReminderSettings.DayTime(hour: 12, minute: 5),
        calendar: calendar),
      "Today at 12:05 PM")
  }

  // MARK: - Enable / disable / off stays off

  func testEnableSchedulesOneDailyNudge() throws {
    ReminderSettings.setTime(
      ReminderSettings.DayTime(hour: 19, minute: 30), scheduler: fake)
    ReminderSettings.setEnabled(true, scheduler: fake)
    XCTAssertTrue(ReminderSettings.isEnabled)
    XCTAssertEqual(fake.scheduled.count, 1)
    let request = try XCTUnwrap(fake.scheduled.first)
    XCTAssertEqual(request.id, "den.dollar.reminder.daily-log")
    XCTAssertEqual(request.time, ReminderSettings.DayTime(hour: 19, minute: 30))
    XCTAssertEqual(request.title, "Log today's expenses")
    XCTAssertFalse(request.body.isEmpty)
  }

  func testDisableCancelsBeforePersisting() {
    ReminderSettings.setEnabled(true, scheduler: fake)
    XCTAssertEqual(fake.scheduled.count, 1)
    ReminderSettings.setEnabled(false, scheduler: fake)
    XCTAssertFalse(ReminderSettings.isEnabled)
    XCTAssertEqual(
      fake.enabledAtCancel.last, true,
      "cancel runs while still enabled — persist happens after")
    XCTAssertTrue(fake.scheduled.isEmpty, "disable must cancel the request")
    XCTAssertTrue(fake.cancelled.contains(ReminderSettings.requestID))
  }

  func testOffStaysOffAcrossReconcile() {
    ReminderSettings.setEnabled(true, scheduler: fake)
    ReminderSettings.setEnabled(false, scheduler: fake)
    let cancels = fake.cancelled.count
    ReminderSettings.reconcile(scheduler: fake)
    XCTAssertTrue(
      fake.scheduled.isEmpty, "reconcile must never schedule while disabled")
    XCTAssertEqual(
      fake.cancelled.count, cancels + 1, "reconcile repairs stray requests")
  }

  func testTimeChangeWhileDisabledSchedulesNothing() {
    ReminderSettings.setTime(
      ReminderSettings.DayTime(hour: 7, minute: 15), scheduler: fake)
    XCTAssertEqual(
      ReminderSettings.time, ReminderSettings.DayTime(hour: 7, minute: 15),
      "the pick persists for the next opt-in")
    XCTAssertTrue(
      fake.scheduled.isEmpty, "off stays off: no schedule while disabled")
    ReminderSettings.setEnabled(true, scheduler: fake)
    XCTAssertEqual(
      fake.scheduled.first?.time,
      ReminderSettings.DayTime(hour: 7, minute: 15))
  }

  func testTimeChangeWhileEnabledReschedulesInPlace() {
    ReminderSettings.setEnabled(true, scheduler: fake)
    ReminderSettings.setTime(
      ReminderSettings.DayTime(hour: 6, minute: 45), scheduler: fake)
    XCTAssertEqual(fake.scheduled.count, 1, "re-schedule replaces, never doubles")
    XCTAssertEqual(
      fake.scheduled.first?.time,
      ReminderSettings.DayTime(hour: 6, minute: 45))
  }

  func testReconcileRepairsMissingRequestWhileEnabled() {
    ReminderSettings.setEnabled(true, scheduler: fake)
    fake.scheduled.removeAll()
    ReminderSettings.reconcile(scheduler: fake)
    XCTAssertEqual(fake.scheduled.count, 1, "relaunch re-arms the nudge")
  }

  // MARK: - Soft-ask

  func testSoftAskRecordedOnce() {
    XCTAssertFalse(ReminderSettings.softAsked)
    ReminderSettings.markSoftAsked()
    XCTAssertTrue(ReminderSettings.softAsked)
    ReminderSettings.markSoftAsked()
    XCTAssertTrue(ReminderSettings.softAsked, "idempotent")
    XCTAssertFalse(
      ReminderSettings.isEnabled, "explainer alone never enables")
  }

  func testResetClearsEverythingAndCancels() {
    ReminderSettings.markSoftAsked()
    ReminderSettings.setEnabled(true, scheduler: fake)
    ReminderSettings.reset(scheduler: fake)
    XCTAssertFalse(ReminderSettings.isEnabled)
    XCTAssertFalse(ReminderSettings.softAsked)
    XCTAssertEqual(
      ReminderSettings.time,
      ReminderSettings.DayTime(hour: 20, minute: 0))
    XCTAssertTrue(fake.scheduled.isEmpty)
  }

  // MARK: - Picked-time edges

  func testDayTimeClampsToClockRange() {
    XCTAssertEqual(
      ReminderSettings.DayTime(hour: 25, minute: -5),
      ReminderSettings.DayTime(hour: 23, minute: 0))
    XCTAssertEqual(
      ReminderSettings.DayTime(hour: -1, minute: 99),
      ReminderSettings.DayTime(hour: 0, minute: 59))
  }

  func testHourOnlyCorruptionFallsBackToDefault() {
    suite.set(8, forKey: ReminderSettings.hourKey)
    XCTAssertEqual(
      ReminderSettings.time,
      ReminderSettings.DayTime(hour: 20, minute: 0),
      "hour without minute is corrupt — whole pick falls back, not 8:00")
  }

  // MARK: - Calendar edges (DST / year boundary), tz-pinned

  func testNextFireMidnightEqualityRollsToTomorrow() {
    let now = date(2026, 3, 7, 0, 0, calendar: denver)
    let fire = ReminderSettings.nextFire(
      after: now, at: ReminderSettings.DayTime(hour: 0, minute: 0),
      calendar: denver)
    XCTAssertEqual(fire, date(2026, 3, 8, 0, 0, calendar: denver))
  }

  func testNextFireAcrossYearBoundary() {
    let now = date(2026, 12, 31, 21, 0, calendar: denver)
    let fire = ReminderSettings.nextFire(
      after: now, at: ReminderSettings.DayTime(hour: 8, minute: 0),
      calendar: denver)
    XCTAssertEqual(fire, date(2027, 1, 1, 8, 0, calendar: denver))
  }

  func testNextFireSpringForwardNonexistentTime() {
    // 2026-03-08 02:30 does not exist in America/Denver (02:00→03:00).
    // Foundation resolves date(from:) forward past the gap; the contract
    // pinned here is strictly-after-now at the shifted wall time.
    let now = date(2026, 3, 8, 1, 0, calendar: denver)
    let fire = ReminderSettings.nextFire(
      after: now, at: ReminderSettings.DayTime(hour: 2, minute: 30),
      calendar: denver)
    XCTAssertGreaterThan(fire, now)
    let parts = denver.dateComponents([.hour, .minute], from: fire)
    XCTAssertEqual(parts.hour, 3, "nonexistent 2:30 resolves to 3:30 MDT")
    XCTAssertEqual(parts.minute, 30)
  }

  func testNextFireFallBackAmbiguousTime() {
    // 2026-11-01 01:30 occurs twice in America/Denver; the fire instant
    // must be the (first) 01:30 that day and strictly after now.
    let now = date(2026, 11, 1, 0, 30, calendar: denver)
    let fire = ReminderSettings.nextFire(
      after: now, at: ReminderSettings.DayTime(hour: 1, minute: 30),
      calendar: denver)
    XCTAssertGreaterThan(fire, now)
    let parts = denver.dateComponents([.hour, .minute], from: fire)
    XCTAssertEqual(parts.hour, 1)
    XCTAssertEqual(parts.minute, 30)
    XCTAssertTrue(
      denver.isDate(fire, inSameDayAs: now), "same local day, not the next")
  }
}
