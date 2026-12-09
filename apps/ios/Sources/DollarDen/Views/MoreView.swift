import SwiftUI

// MARK: - More tab (five-tab nav)
//
// The fifth peer tab: Debts + Insights as push destinations up top, the
// existing Settings content (Sync / Devices / About / Account) unchanged at
// the bottom. One NavigationStack — Debts/Insights/Settings all expose
// chrome-free content (`embedded:`) so nothing nests stacks.

public struct MoreView: View {
  @ObservedObject var store: BudgetStore
  @ObservedObject var outbox: OutboxStore
  @ObservedObject var session: SessionManager
  var coordinator: MonthStore?
  @ObservedObject var router: DenRouter

  public init(
    store: BudgetStore, outbox: OutboxStore, session: SessionManager,
    coordinator: MonthStore? = nil, router: DenRouter
  ) {
    self.store = store
    self.outbox = outbox
    self.session = session
    self.coordinator = coordinator
    self.router = router
  }

  public var body: some View {
    // One instance: the embedded Settings rows and their enrollment sheet
    // share state, so the sheet binding and the rows stay in sync.
    let settings = SettingsView(store: store, outbox: outbox, session: session)
    return NavigationStack {
      List {
        Section {
          NavigationLink {
            DebtView(store: store, router: router, embedded: true)
          } label: {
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
          NavigationLink {
            InsightsView(
              store: store, coordinator: coordinator, router: router, embedded: true)
          } label: {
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
        settings.embeddedContent
      }
      .navigationTitle("More")
    }
  }
}
