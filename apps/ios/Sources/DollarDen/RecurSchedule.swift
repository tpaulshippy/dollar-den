import Foundation

/// Recurring schedules (plan 02 §3): materialize-on-open.
///
/// `postsTransaction = true` auto-posts a transaction when due; otherwise
/// the row surfaces on the upcoming/due/missed rail. Linked to a rule via
/// `ruleID` for auto-categorize, and powers `schedule` templates + forecast.
///
/// Month-scoped envelopes (`recur-schedule`), LWW on `updatedAt`, tombstone
/// in-row, deterministic ids. Cloned across rollover with stable ids; the
/// deterministic post key (`schedule-post:<id>:<yyyy-MM-dd>`) plus the
/// same-month-only materialize gate make posting idempotent with no dupes
/// offline or online.

public enum RecurFrequency: String, Codable, CaseIterable {
  case weekly
  case biweekly
  case monthly
  case quarterly
  case yearly
}

public enum ScheduleStatus: Equatable {
  /// Due more than a day out.
  case upcoming
  /// Due yesterday through tomorrow (needs attention).
  case due
  /// Past due (never auto-posted, or `postsTransaction` but the month file
  /// was never opened while due).
  case missed
}

public struct RecurSchedule: Codable, Equatable, Identifiable {
  public var id: UUID
  public var name: String
  /// Auto-categorize link: the rule applied to each posted transaction.
  public var ruleID: UUID?
  public var frequency: RecurFrequency
  /// Every N frequencies (1 = every week/month, 2 = every other, …).
  public var interval: Int
  /// Skip Saturday/Sunday occurrences (push to Friday).
  public var skipWeekend: Bool
  /// First occurrence (day precision).
  public var start: Date
  /// Last occurrence (inclusive, day precision); nil = forever.
  public var endDate: Date?
  /// Stop after this many postings; nil = unlimited.
  public var maxOccurrences: Int?
  /// Postings so far (drives `maxOccurrences`).
  public var occurrenceCount: Int
  /// Cents per posting (positive = outflow).
  public var amountCents: Int
  public var categoryID: UUID?
  public var accountID: UUID?
  /// Auto-post a transaction when due; false = rail-only.
  public var postsTransaction: Bool
  /// Next occurrence (day precision). Advanced on every posting.
  public var nextDate: Date
  /// Last posting date (no-dupe guard alongside the deterministic post id).
  public var lastFiredDate: Date?
  public var tombstone: Bool
  public var updatedAt: Date

  public init(
    id: UUID = UUID(), name: String, ruleID: UUID? = nil,
    frequency: RecurFrequency = .monthly, interval: Int = 1,
    skipWeekend: Bool = false, start: Date = Date(),
    endDate: Date? = nil, maxOccurrences: Int? = nil,
    occurrenceCount: Int = 0, amountCents: Int = 0,
    categoryID: UUID? = nil, accountID: UUID? = nil,
    postsTransaction: Bool = true, nextDate: Date? = nil,
    lastFiredDate: Date? = nil, tombstone: Bool = false,
    updatedAt: Date = Date()
  ) {
    self.id = id
    self.name = name
    self.ruleID = ruleID
    self.frequency = frequency
    self.interval = max(1, interval)
    self.skipWeekend = skipWeekend
    self.start = start
    self.endDate = endDate
    self.maxOccurrences = maxOccurrences
    self.occurrenceCount = occurrenceCount
    self.amountCents = amountCents
    self.categoryID = categoryID
    self.accountID = accountID
    self.postsTransaction = postsTransaction
    self.nextDate = nextDate ?? start
    self.lastFiredDate = lastFiredDate
    self.tombstone = tombstone
    self.updatedAt = updatedAt
  }

  public var isAlive: Bool { !tombstone }

  /// Deterministic id (offline convergence for same-content schedules).
  public static func deterministicID(name: String, start: Date) -> UUID {
    let day = Self.dayKey(start)
    return DeterministicID.uuid(
      domain: "recur-schedule",
      key: "\(name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()):\(day)")
  }

  /// Rail status relative to `now` (day precision).
  public func status(now: Date = Date(), calendar: Calendar = .current) -> ScheduleStatus {
    let today = calendar.startOfDay(for: now)
    let due = calendar.startOfDay(for: nextDate)
    let days = calendar.dateComponents([.day], from: today, to: due).day ?? 0
    if days < -1 { return .missed }
    if days <= 1 { return .due }
    return .upcoming
  }

  /// Whether the schedule may still fire (end date / max occurrences).
  public func isExhausted(calendar: Calendar = .current) -> Bool {
    if let max = maxOccurrences, occurrenceCount >= max { return true }
    if let end = endDate {
      let endDay = calendar.startOfDay(for: end)
      let next = calendar.startOfDay(for: nextDate)
      if next > endDay { return true }
    }
    return false
  }

  /// Advance `nextDate` past `date` (one step of `frequency × interval`,
  /// weekend-adjusted). Pure — the store persists the result.
  public mutating func advance(calendar: Calendar = .current) {
    nextDate = Self.nextOccurrence(
      after: nextDate, frequency: frequency, interval: interval,
      skipWeekend: skipWeekend, calendar: calendar)
    if let end = endDate {
      let endDay = calendar.startOfDay(for: end)
      if calendar.startOfDay(for: nextDate) > endDay {
        // Keep the pointer (exhausted reads via `isExhausted`); never nil.
      }
    }
  }

  /// The occurrence following `date` (strictly after, day precision).
  public static func nextOccurrence(
    after date: Date, frequency: RecurFrequency, interval: Int,
    skipWeekend: Bool, calendar: Calendar = .current
  ) -> Date {
    var comps = DateComponents()
    switch frequency {
    case .weekly: comps.day = 7 * max(1, interval)
    case .biweekly: comps.day = 14 * max(1, interval)
    case .monthly: comps.month = max(1, interval)
    case .quarterly: comps.month = 3 * max(1, interval)
    case .yearly: comps.year = max(1, interval)
    }
    let stepped = calendar.date(byAdding: comps, to: calendar.startOfDay(for: date))
      ?? date.addingTimeInterval(86400)
    return adjustWeekend(stepped, skipWeekend: skipWeekend, calendar: calendar)
  }

  /// Push Saturday→Friday, Sunday→Friday when `skipWeekend`.
  public static func adjustWeekend(
    _ date: Date, skipWeekend: Bool, calendar: Calendar = .current
  ) -> Date {
    guard skipWeekend else { return calendar.startOfDay(for: date) }
    var day = calendar.startOfDay(for: date)
    let weekday = calendar.component(.weekday, from: day)
    // Sunday = 1, Saturday = 7 (gregorian).
    if weekday == 1 {
      day = calendar.date(byAdding: .day, value: -2, to: day) ?? day
    } else if weekday == 7 {
      day = calendar.date(byAdding: .day, value: -1, to: day) ?? day
    }
    return day
  }

  /// "2026-12-08" key for deterministic ids and post dedupe.
  public static func dayKey(_ date: Date, calendar: Calendar = .current) -> String {
    let parts = calendar.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
  }

  /// Deterministic transaction id for posting this schedule on `date`
  /// (same id every replay — posting is idempotent, no dupes).
  public func postID(for date: Date, calendar: Calendar = .current) -> UUID {
    DeterministicID.uuid(
      domain: "schedule-post",
      key: "\(id.uuidString):\(Self.dayKey(date, calendar: calendar))")
  }
}
