import Foundation
import SwiftUI

// MARK: - Cross-tab router (plan 14 §2)
//
// Today + Budget are glanceable, not dead cards: every number links to
// its backing surface. One shared router (owned by `MonthlyPlanView`)
// carries the selected tab, a one-shot transaction-edit request, a
// one-shot Track filter, and a one-shot month jump.
//
// The tab bar stays at five peer tabs (Today / Budget / Track / Accounts /
// More). Debts + Insights live inside More as pushes; the bottom of More
// is the existing Settings content (Sync / Devices / About / Account).

/// Top-level tabs (five peers — Debts/Insights/Settings content lives
/// inside More, not as extra tabs).
public enum DenTab: Hashable {
  case today, budget, track, accounts, more
}

public final class DenRouter: ObservableObject {
  @Published public var tab: DenTab
  /// One-shot: open this transaction in the entry sheet (consumed by
  /// TransactionsView, then cleared).
  @Published public var editTransactionID: UUID?
  /// One-shot: open Track with this query (consumed on display, cleared
  /// by the "Clear filter" control).
  @Published public var trackQuery: TransactionQuery?
  /// One-shot: jump the Budget tab to this month (consumed by the month
  /// switch path, then cleared).
  @Published public var monthKey: String?
  /// One-shot: open the amount-first quick-add sheet. Armed programmatically
  /// via `requestQuickAdd()`; consumed once by Today, then cleared so a
  /// re-render never re-presents the sheet. (Siri intents do NOT arm this —
  /// they queue in `QuickAddInbox` and materialize silently on activate, or
  /// prefill the sheet when it opens.)
  @Published public var quickAddRequested: Bool = false

  public init(
    tab: DenTab = .today, editTransactionID: UUID? = nil,
    trackQuery: TransactionQuery? = nil, monthKey: String? = nil,
    quickAddRequested: Bool = false
  ) {
    self.tab = tab
    self.editTransactionID = editTransactionID
    self.trackQuery = trackQuery
    self.monthKey = monthKey
    self.quickAddRequested = quickAddRequested
  }

  /// Deep link to a filtered Track list (plan 14 §2: tap a bar → filtered
  /// Transactions list per plan 09).
  public func showTransactions(_ query: TransactionQuery) {
    trackQuery = query
    tab = .track
  }

  /// Deep link to the entry sheet for one transaction.
  public func editTransaction(_ id: UUID) {
    editTransactionID = id
    tab = .track
  }

  /// Consume the pending edit request (plan 14 review P0-1): returns the id
  /// and clears the one-shot so a re-render never re-presents the sheet.
  /// Covered by `DenRouterTests`.
  public func consumeEditTransactionID() -> UUID? {
    defer { editTransactionID = nil }
    return editTransactionID
  }

  /// Consume the pending month jump (plan 14 review P1-3): returns the key
  /// and clears the one-shot so a re-render never re-fires the navigation.
  /// Mirrors `consumeEditTransactionID`. Covered by `DenRouterTests`.
  public func consumeMonthJump() -> String? {
    defer { monthKey = nil }
    return monthKey
  }

  /// Deep link to the amount-first quick-add sheet: routes to Today and arms
  /// the one-shot; Today consumes it on change. (Today's own `+` buttons
  /// present the sheet directly without arming this.)
  public func requestQuickAdd() {
    quickAddRequested = true
    tab = .today
  }

  /// Consume the pending quick-add request: returns true once, then clears.
  /// Covered by `testQuickAddOneShotConsumesExactlyOnce` in TodayHeroTests.
  public func consumeQuickAdd() -> Bool {
    defer { quickAddRequested = false }
    return quickAddRequested
  }
}
