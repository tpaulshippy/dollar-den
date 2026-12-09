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
  /// Covers name + start day only: two schedules with the same name and
  /// start converge; genuinely distinct schedules MUST differ in name
  /// (same-named schedules with different amounts/cadences share an id by
  /// construction — rename to fork).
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

  /// Fast-forward a stale pointer (P0): advance `nextDate` to the first
  /// occurrence on-or-after `day` WITHOUT posting or bumping
  /// `occurrenceCount` — missed occurrences are skipped, never backfilled.
  /// Bounded (100k steps; daily cadences cover ~270 stale years) and
  /// strictly increasing, so it always terminates. Exhausted schedules
  /// (end date / max count) stop early via `isExhausted`.
  public mutating func fastForward(
    to day: Date, calendar: Calendar = .current
  ) {
    let target = calendar.startOfDay(for: day)
    var steps = 0
    while calendar.startOfDay(for: nextDate) < target,
      !isExhausted(calendar: calendar), steps < 100_000
    {
      steps += 1
      let next = Self.nextOccurrence(
        after: nextDate, frequency: frequency, interval: interval,
        skipWeekend: skipWeekend, calendar: calendar)
      // Paranoia: a non-advancing step would spin — clamp forward one day.
      if calendar.startOfDay(for: next) <= calendar.startOfDay(for: nextDate) {
        nextDate = calendar.date(
          byAdding: .day, value: 1,
          to: calendar.startOfDay(for: nextDate)) ?? next
      } else {
        nextDate = next
      }
    }
  }

  /// First instant of a "2026-12" month key (`nil` for malformed keys).
  public static func monthStart(
    _ monthKey: String, calendar: Calendar = .current
  ) -> Date? {
    let parts = monthKey.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 2 else { return nil }
    var comps = DateComponents()
    comps.year = parts[0]
    comps.month = parts[1]
    comps.day = 1
    return calendar.date(from: comps)
  }

  /// Day-precision closed range of a "2026-12" month key.
  public static func monthRange(
    _ monthKey: String, calendar: Calendar = .current
  ) -> ClosedRange<Date>? {
    guard let start = monthStart(monthKey, calendar: calendar) else {
      return nil
    }
    var comps = DateComponents()
    comps.month = 1
    comps.second = -1
    guard let end = calendar.date(byAdding: comps, to: start) else {
      return nil
    }
    return calendar.startOfDay(for: start)...end
  }

  /// Occurrences landing in `monthKey` (P2: `schedule` templates budget the
  /// month's actual postings, not one amount per schedule regardless of
  /// frequency — a weekly 100 schedule contributes ~400, not 100). Exact by
  /// stepping forward from the live `nextDate` pointer (NOT `start`:
  /// `occurrenceCount` tracks postings along the nextDate chain and
  /// fast-forward skips missed occurrences without counting, so indexing
  /// from `start` would double-count skipped occurrences against
  /// `maxOccurrences`), honoring end date / remaining max occurrences; `nil`
  /// when too stale to count within the step budget (callers fall back to
  /// `monthlyEstimate`).
  public func occurrencesInMonth(
    _ monthKey: String, calendar: Calendar = .current
  ) -> Int? {
    guard let range = Self.monthRange(monthKey, calendar: calendar) else {
      return nil
    }
    // Max-occurrences is remaining-based: only future postings consume it.
    if let max = maxOccurrences, occurrenceCount >= max { return 0 }
    let remaining = maxOccurrences.map { $0 - occurrenceCount }
    let monthStartDay = calendar.startOfDay(for: range.lowerBound)
    let endDay = endDate.map { calendar.startOfDay(for: $0) }
    // End date before the month: nothing can land in-month.
    if let end = endDay, end < monthStartDay { return 0 }
    let cap = 6000
    // Live pointer (defensive max: nextDate only ever advances past start).
    var day = calendar.startOfDay(for: max(nextDate, start))
    var stepped = 0
    var count = 0
    while day <= range.upperBound, stepped < cap {
      // Candidates are strictly increasing, so passing the end date ends
      // the walk — no later candidate can land in-month either.
      if let end = endDay, day > end { break }
      if range.contains(day) {
        if let rem = remaining, count >= rem { break }
        count += 1
      }
      stepped += 1
      day = Self.nextOccurrence(
        after: day, frequency: frequency, interval: interval,
        skipWeekend: skipWeekend, calendar: calendar)
    }
    if stepped >= cap, day <= range.upperBound { return nil }
    return count
  }

  /// Rough monthly occurrence count when exact counting is unavailable
  /// (pathologically stale pointers): weekly 4, biweekly 2, monthly 1,
  /// quarterly/yearly 0. A fallback only, never the common path.
  public func monthlyEstimate() -> Int {
    switch frequency {
    case .weekly: return 4
    case .biweekly: return 2
    case .monthly: return 1
    case .quarterly, .yearly: return 0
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
