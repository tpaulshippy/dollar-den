import Foundation

// MARK: - Today widget snapshot (plan 03 §micro-interaction 9)
//
// Design-first widget surface: the home widget shows week-left, the
// lock-screen widget shows today-left, the watch glance shows today's spend.
// All three read one small JSON snapshot the app writes on every snapshot
// persist (see `TodaySnapshotStore.write`); the widget never opens month
// files, never does math, never touches the network — client math only,
// Cloudflare-free by construction.
//
// Wiring: `BudgetStore.persistSnapshot` (Store lane) calls
// `TodaySnapshotStore.write(snapshot:to:)` with `makeTodayWidgetSnapshot(...)`
// on every persist, so the widget and the Today tab can never disagree.
// This file is pure Foundation so it stays testable in `swift test`.

/// The numbers every widget surface renders. Small, Codable, versioned.
public struct TodayWidgetSnapshot: Codable, Equatable {
  public var version: Int
  public var monthKey: String
  public var todayLeft: Int
  public var weekLeft: Int
  public var spentMonth: Int
  public var plannedMonth: Int
  public var daysLeft: Int
  public var writtenAt: Date

  public init(
    version: Int = 1, monthKey: String, todayLeft: Int, weekLeft: Int,
    spentMonth: Int, plannedMonth: Int, daysLeft: Int, writtenAt: Date = Date()
  ) {
    self.version = version
    self.monthKey = monthKey
    self.todayLeft = todayLeft
    self.weekLeft = weekLeft
    self.spentMonth = spentMonth
    self.plannedMonth = plannedMonth
    self.daysLeft = daysLeft
    self.writtenAt = writtenAt
  }
}

/// Build the widget snapshot from one store read. The hero in TodayView
/// renders the same `safeSpend` numbers, so the widget and the tab can never
/// disagree. Pure for testing.
public func makeTodayWidgetSnapshot(
  month: BudgetMonth,
  transactions: [BudgetTransaction],
  expungedUnassignedCents: Int,
  now: Date = Date(),
  calendar: Calendar = .current
) -> TodayWidgetSnapshot {
  let planned = EnvelopeMath.totalPlanned(month)
  let spent = EnvelopeMath.totalSpentIncludingUnassigned(
    month, transactions: transactions) + expungedUnassignedCents
  let hero = safeSpend(
    planned: planned, spent: spent, monthKey: month.monthKey, now: now,
    calendar: calendar)
  return TodayWidgetSnapshot(
    monthKey: month.monthKey, todayLeft: hero.day, weekLeft: hero.week,
    spentMonth: spent, plannedMonth: planned, daysLeft: hero.daysLeft,
    writtenAt: now)
}

/// File handoff between the app and the widget extension. The app writes on
/// every persist; the widget reads on every timeline refresh. Best-effort:
/// a missing or corrupt file reads as nil (the widget shows its
/// placeholder), never a throw.
///
/// The file lives in the shared App Group container (P0-3) so the widget
/// extension can read it. When the group is unavailable (tests, macOS
/// builds), callers pass their own directory explicitly.
public enum TodaySnapshotStore {
  public static let fileName = "today-widget-snapshot.json"

  /// Shared-container directory, or the fallback when the group is
  /// unavailable. The provider and the persist hook both route through
  /// here so they can never disagree on the path.
  public static func directory(fallback: URL) -> URL {
    DollarDenGroups.snapshotDirectory(fallback: fallback)
  }

  public static func write(_ snapshot: TodayWidgetSnapshot, to directory: URL) {
    let url = directory.appendingPathComponent(fileName)
    guard let data = try? JSONEncoder().encode(snapshot) else { return }
    try? data.write(to: url, options: .atomic)
  }

  public static func read(from directory: URL) -> TodayWidgetSnapshot? {
    let url = directory.appendingPathComponent(fileName)
    guard let data = try? Data(contentsOf: url) else { return nil }
    return try? JSONDecoder().decode(TodayWidgetSnapshot.self, from: data)
  }
}
