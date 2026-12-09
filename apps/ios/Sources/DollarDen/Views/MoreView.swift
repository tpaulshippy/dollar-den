import SwiftUI

// MARK: - More tab (five-tab nav)
//
// The fifth peer tab: Debts + Insights as push destinations up top, the
// existing Settings content (Sync / Devices / About / Account) unchanged at
// the bottom. One NavigationStack — Debts/Insights/Settings all expose
// chrome-free content (`embedded:`) so nothing nests stacks.
//
// Pushes are value-driven (`NavigationStack(path:)`), so a future router
// one-shot can deep-link straight into Debts/Insights detail instead of
// landing on the More list. Today the only driver is the screenshot
// harness (`dd-more-push=`); nothing in the app sets the path.

/// Push destinations inside the More tab.
public enum MoreDestination: Hashable {
  case debts, insights
}

public struct MoreView: View {
  @ObservedObject var store: BudgetStore
  @ObservedObject var outbox: OutboxStore
  @ObservedObject var session: SessionManager
  var coordinator: MonthStore?
  @ObservedObject var router: DenRouter
  /// Lane-F app lock store shared from the app root (nil in previews —
  /// Settings then falls back to its own store).
  var appLock: AppLock.Store?
  @State private var path = NavigationPath()

  public init(
    store: BudgetStore, outbox: OutboxStore, session: SessionManager,
    coordinator: MonthStore? = nil, router: DenRouter,
    appLock: AppLock.Store? = nil
  ) {
    self.store = store
    self.outbox = outbox
    self.session = session
    self.coordinator = coordinator
    self.router = router
    self.appLock = appLock
  }

  public var body: some View {
    NavigationStack(path: $path) {
      List {
        Section {
          NavigationLink(value: MoreDestination.debts) {
            Label {
              VStack(alignment: .leading, spacing: 2) {
                Text("Debts")
                Text("Payoff plan, what-if, Baby Steps")
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
            } icon: {
              Image(systemName: "creditcard")
                .foregroundStyle(.blue)
            }
          }
          .accessibilityLabel("Debts")
          .accessibilityHint("Show the payoff strategy, what-if payments, and Baby Steps")
          NavigationLink(value: MoreDestination.insights) {
            Label {
              VStack(alignment: .leading, spacing: 2) {
                Text("Insights")
                Text("Trends, breakdowns, and reports")
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
            } icon: {
              Image(systemName: "chart.line.uptrend.xyaxis")
                .foregroundStyle(.blue)
            }
          }
          .accessibilityLabel("Insights")
          .accessibilityHint("Show spending trends, breakdowns, and reports")
        }
        // Real view node (not extracted subviews from a manual instance):
        // Settings' @State/@Environment/.task only stay live when SwiftUI
        // evaluates its body in the graph (PR #17 harness finding).
        SettingsView(
          store: store, outbox: outbox, session: session, embedded: true,
          appLock: appLock)
      }
      .navigationTitle("More")
      .navigationDestination(for: MoreDestination.self) { destination in
        switch destination {
        case .debts:
          DebtView(store: store, router: router, embedded: true)
        case .insights:
          InsightsView(store: store, coordinator: coordinator, router: router, embedded: true)
        }
      }
    }
    .onAppear {
      // Screenshot harness only: `dd-more-push=debts|insights` opens the
      // detail straight away (launch args alone can't tap the row), so the
      // debt/AoM shots that used to open on the Debts tab still capture.
      // Combine with `dd-scroll=<section>` to pre-scroll. User launches
      // never pass this flag; guarded by `path.isEmpty` so a back-navigate
      // + revisit never re-pushes.
      if path.isEmpty,
        let arg = ProcessInfo.processInfo.arguments.first(where: {
          $0.hasPrefix("dd-more-push=")
        })
      {
        switch String(arg.dropFirst("dd-more-push=".count)) {
        case "debts": path.append(MoreDestination.debts)
        case "insights": path.append(MoreDestination.insights)
        default: break
        }
      }
    }
  }
}
