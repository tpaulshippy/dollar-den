import Foundation

#if canImport(UserNotifications)
  import UserNotifications
#endif

/// Local daily "log your expenses" reminder (lane F).
///
/// - Default OFF: `isEnabled` reads `false` until the user opts in.
/// - Soft-ask: the UI asks in-app first (`softAsked` flips only after the
///   user taps through the explainer). The system authorization prompt is
///   requested only from that explicit tap — never on launch, never from a
///   toggle flip alone.
/// - Off stays off: `setEnabled(false)` cancels the pending request BEFORE
///   persisting, and `apply(scheduler:)` never schedules while disabled, so
///   no path (relaunch, time change, re-apply) can resurrect a nudge the
///   user turned off.
/// - Pure scheduling math (`nextFire(after:at:calendar:)`) is side-effect
///   free and unit-tested; the `ReminderScheduler` protocol keeps the
///   `UNUserNotificationCenter` edge injectable (fakes in tests).
///
/// Foundation only (plus `UserNotifications` for the live scheduler): no
/// Keychain, no network, no household identity.
public enum ReminderSettings {
  /// Stable notification identifier for the single daily nudge. One
  /// outstanding request, replaced on every time change.
  public static let requestID = "den.dollar.reminder.daily-log"

  public static let enabledKey = "den.dollar.reminders.enabled"
  public static let hourKey = "den.dollar.reminders.hour"
  public static let minuteKey = "den.dollar.reminders.minute"
  public static let softAskedKey = "den.dollar.reminders.softAsked"

  /// Default fire time for a fresh opt-in: 8:00 PM local.
  public static let defaultHour = 20
  public static let defaultMinute = 0

  /// Reminder copy. Kept here (not in the view) so tests pin it.
  public static let title = "Log today's expenses"
  public static let body = "A quick minute in DollarDen keeps the budget honest."

  /// Hour/minute pair, clamped to clock range. Codable for future export.
  public struct DayTime: Equatable, Codable {
    public var hour: Int
    public var minute: Int

    public init(hour: Int, minute: Int) {
      self.hour = min(max(hour, 0), 23)
      self.minute = min(max(minute, 0), 59)
    }
  }

  /// Injectable UserDefaults (tests pass an isolated suite).
  public static var defaults: UserDefaults = .standard

  /// Default OFF — absent key reads `false`.
  public static var isEnabled: Bool {
    defaults.bool(forKey: enabledKey)
  }

  /// True once the user has seen the in-app explainer (either choice).
  public static var softAsked: Bool {
    defaults.bool(forKey: softAskedKey)
  }

  /// Picked fire time; falls back to 8:00 PM when never set or corrupt.
  public static var time: DayTime {
    get {
      guard defaults.object(forKey: hourKey) != nil,
        defaults.object(forKey: minuteKey) != nil
      else {
        return DayTime(hour: defaultHour, minute: defaultMinute)
      }
      let hour = defaults.integer(forKey: hourKey)
      let minute = defaults.integer(forKey: minuteKey)
      guard (0...23).contains(hour), (0...59).contains(minute) else {
        return DayTime(hour: defaultHour, minute: defaultMinute)
      }
      return DayTime(hour: hour, minute: minute)
    }
    set {
      defaults.set(newValue.hour, forKey: hourKey)
      defaults.set(newValue.minute, forKey: minuteKey)
    }
  }

  /// Next daily fire strictly after `now` at `time` (local calendar).
  /// Pure: no I/O, no scheduling — the unit-test seam.
  public static func nextFire(
    after now: Date, at time: DayTime, calendar: Calendar = .current
  ) -> Date {
    var components = calendar.dateComponents([.year, .month, .day], from: now)
    components.hour = time.hour
    components.minute = time.minute
    components.second = 0
    let today = calendar.date(from: components) ?? now
    if today > now { return today }
    return calendar.date(byAdding: .day, value: 1, to: today) ?? today
  }

  /// Short preview for Settings ("Today at 8:00 PM" / "Tomorrow at 8:00 PM").
  /// Pure: day labels are computed relative to the injected `now` (never
  /// the wall clock), and formatting follows the calendar's locale so the
  /// preview agrees with the system time picker on device. Tests pin a
  /// fixed-locale calendar for deterministic strings.
  public static func preview(
    now: Date = Date(), at time: DayTime? = nil,
    calendar: Calendar = .current
  ) -> String {
    let picked = time ?? self.time
    let fire = nextFire(after: now, at: picked, calendar: calendar)
    let tomorrowStart =
      calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now
    let dayLabel =
      calendar.isDate(fire, inSameDayAs: now)
      ? "Today"
      : calendar.isDate(fire, inSameDayAs: tomorrowStart) ? "Tomorrow" : nil
    let clockFormatter = DateFormatter()
    clockFormatter.calendar = calendar
    // DateFormatter does NOT inherit the calendar's timeZone — pin it, or
    // the preview renders in the system zone whatever calendar was asked.
    clockFormatter.timeZone = calendar.timeZone
    clockFormatter.locale = calendar.locale
    clockFormatter.dateFormat = "h:mm a"
    let clockText = clockFormatter.string(from: fire)
    if let dayLabel { return "\(dayLabel) at \(clockText)" }
    let formatter = DateFormatter()
    formatter.calendar = calendar
    formatter.timeZone = calendar.timeZone
    formatter.locale = calendar.locale
    formatter.dateFormat = "EEE MMM d"
    return "\(formatter.string(from: fire)) at \(clockText)"
  }

  /// Record that the in-app explainer was shown (either choice counts —
  /// re-showing it would nag).
  public static func markSoftAsked() {
    defaults.set(true, forKey: softAskedKey)
  }

  /// Turn the reminder on/off. Disabling cancels the pending request FIRST
  /// so a crash between the two can only leave "off with a stray request"
  /// (which `apply`/`reconcile` repairs by cancelling), never "on without
  /// a request". Enabling schedules immediately so the toggle preview is
  /// truthful without waiting for a relaunch.
  public static func setEnabled(_ enabled: Bool, scheduler: ReminderScheduler) {
    if enabled {
      defaults.set(true, forKey: enabledKey)
      scheduler.scheduleDaily(
        id: requestID, time: time, title: title, body: body)
    } else {
      scheduler.cancel(id: requestID)
      defaults.set(false, forKey: enabledKey)
    }
  }

  /// Change the fire time. No-op when disabled (the time persists for the
  /// next opt-in, but nothing is scheduled — off stays off).
  public static func setTime(_ time: DayTime, scheduler: ReminderScheduler) {
    self.time = time
    guard isEnabled else { return }
    scheduler.scheduleDaily(id: requestID, time: time, title: title, body: body)
  }

  /// Launch-time reconcile: enabled ⇒ exactly one daily request; disabled
  /// ⇒ none. Safe to call on every launch.
  public static func reconcile(scheduler: ReminderScheduler) {
    if isEnabled {
      scheduler.scheduleDaily(
        id: requestID, time: time, title: title, body: body)
    } else {
      scheduler.cancel(id: requestID)
    }
  }

  /// Reset all reminder state (tests + sign-out hygiene). Cancels first.
  public static func reset(scheduler: ReminderScheduler) {
    scheduler.cancel(id: requestID)
    defaults.removeObject(forKey: enabledKey)
    defaults.removeObject(forKey: hourKey)
    defaults.removeObject(forKey: minuteKey)
    defaults.removeObject(forKey: softAskedKey)
  }
}

/// Scheduling edge, injected so tests never touch `UNUserNotificationCenter`.
public protocol ReminderScheduler {
  func scheduleDaily(id: String, time: ReminderSettings.DayTime, title: String, body: String)
  func cancel(id: String)
}

/// Fallback scheduler for platforms/previews without `UserNotifications`:
/// records intent into UserDefaults only (persistence already covers it).
public struct NoopReminderScheduler: ReminderScheduler {
  public init() {}
  public func scheduleDaily(
    id: String, time: ReminderSettings.DayTime, title: String, body: String
  ) {}
  public func cancel(id: String) {}
}

extension ReminderSettings {
  /// Live scheduler on Apple platforms, no-op elsewhere (previews, tests,
  /// non-Apple builds).
  public static func makeDefaultScheduler() -> ReminderScheduler {
    #if canImport(UserNotifications)
      return LiveReminderScheduler()
    #else
      return NoopReminderScheduler()
    #endif
  }
}

#if canImport(UserNotifications)
  /// Live scheduler: one repeating calendar trigger per day at the picked
  /// time. Re-scheduling the same identifier replaces the old request, so
  /// time changes never double-fire.
  public struct LiveReminderScheduler: ReminderScheduler {
    private let center: UNUserNotificationCenter

    public init(center: UNUserNotificationCenter = .current()) {
      self.center = center
    }

    public func scheduleDaily(
      id: String, time: ReminderSettings.DayTime, title: String, body: String
    ) {
      let content = UNMutableNotificationContent()
      content.title = title
      content.body = body
      content.sound = .default
      var date = DateComponents()
      date.hour = time.hour
      date.minute = time.minute
      let trigger = UNCalendarNotificationTrigger(dateMatching: date, repeats: true)
      // No completion handler: `add` can only fail when authorization was
      // revoked out-of-band, which the Settings section detects on appear
      // (authorization-status check) and surfaces as guidance. A silent
      // no-op here is the correct degraded state until then.
      center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
    }

    public func cancel(id: String) {
      center.removePendingNotificationRequests(withIdentifiers: [id])
    }
  }
#endif
