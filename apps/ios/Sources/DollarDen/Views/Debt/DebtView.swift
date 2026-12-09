import Foundation
import SwiftUI
#if canImport(UserNotifications)
  import UserNotifications
#endif

// MARK: - Debts tab (plan 04 §2: Dual Debt Engine)
//
// Avalanche vs Snowball toggle with payoff-date + interest-saved delta, a
// what-if extra-$ slider, a payoff timeline, Milestones 1–7 tracker with
// net-worth + retirement projection, the gamified Age-of-Money card with
// Buffer ring + windfall CTA, and debt-free confetti. All math is local
// (`DebtMath`, `MilestoneMath`, AoM selectors); debts sync via the
// month-scoped `loan` envelope.

public struct DebtView: View {
  @ObservedObject var store: BudgetStore
  @ObservedObject var router: DenRouter
  /// Pushed-destination mode (More tab): the host NavigationStack owns the
  /// chrome, so this skips its own. Defaults to standalone tab use.
  var embedded = false

  @State private var strategy: DebtStrategy = .avalanche
  /// What-if extra payment, dollars (slider-friendly; converted to cents).
  @State private var extraDollars: Double = 100
  @State private var showingAdd = false
  @State private var editing: Loan?
  @State private var celebrating = false
  @State private var confettiBurst = 0

  // Milestone inputs (device-local memory; debts read live from the store).
  @AppStorage("debt.assetsCents") private var assetsCents: Int = 0
  @AppStorage("debt.monthlyInvestCents") private var monthlyInvestCents: Int = 0
  @AppStorage("debt.emergencyMonths") private var emergencyMonths: Double = 0
  @AppStorage("debt.investing15") private var investing15 = false
  @AppStorage("debt.collegeDone") private var collegeDone = false
  @AppStorage("debt.mortgageOwedCents") private var mortgageOwedCents: Int = 0
  @AppStorage("debt.starterSaved") private var starterFundSaved = false
  @AppStorage("debt.checkedSteps") private var checkedStepsData: Data = Data()
  @AppStorage("debt.assetsText") private var assetsText: String = ""
  @AppStorage("debt.investText") private var investText: String = ""
  @AppStorage("debt.mortgageText") private var mortgageText: String = ""

  public init(store: BudgetStore, router: DenRouter, embedded: Bool = false) {
    self.store = store
    self.router = router
    self.embedded = embedded
  }

  private var extraCents: Int { Int(extraDollars * 100) }
  private var live: [Loan] { store.liveLoans }
  private var plan: DebtPayoffPlan {
    DebtMath.payoff(loans: live, strategy: strategy, extraCents: extraCents)
  }
  private var otherPlan: DebtPayoffPlan {
    DebtMath.payoff(
      loans: live, strategy: strategy == .avalanche ? .snowball : .avalanche,
      extraCents: extraCents)
  }

  public var body: some View {
    if embedded {
      // Pushed from More: the host stack owns navigation chrome (a nested
      // NavigationStack would break the back button + title).
      debtChrome
    } else {
      NavigationStack {
        debtChrome
      }
    }
  }

  /// Debt scroll + title + toolbar + sheets without the NavigationStack.
  private var debtChrome: some View {
    ScrollViewReader { proxy in
        ScrollView {
          contentVStack
            .onAppear {
              // Screenshot harness (plan 04 §2): `dd-scroll=<section>`
              // opens the tab pre-scrolled so one shot frames one story.
              if let target = Self.screenshotScrollTarget {
                proxy.scrollTo(target, anchor: .top)
              }
            }
        }
      }
      .navigationTitle("Debts")
      .toolbar {
        ToolbarItem(placement: .primaryAction) {
          Button { showingAdd = true } label: {
            Image(systemName: "plus")
          }
          .accessibilityLabel("Add debt")
          .disabled(store.isClosed)
        }
      }
      .sheet(isPresented: $showingAdd) {
        LoanFormSheet(store: store, loan: nil)
      }
      .sheet(item: $editing) { loan in
        LoanFormSheet(store: store, loan: loan)
      }
      .overlay { confettiOverlay }
      .onChange(of: live.isEmpty) { _, isEmpty in
        // Debt-free moment: the last delete is a payoff — celebrate.
        if isEmpty { celebrating = true }
      }
      .sheet(isPresented: $celebrating) {
        debtFreeSheet
      }
  }

  /// Debts column: strategy/what-if/timeline (when debts exist), the debt
  /// list, the Age-of-Money card, and Milestones. Factored out of `body`
  /// so the navigation/scroll chrome stays thin.
  public var contentVStack: some View {
    VStack(spacing: 16) {
      if live.isEmpty {
        emptyCard
      } else {
        strategyCard.id("debt-strategy")
        whatIfCard
        timelineCard
      }
      debtsCard
      ageOfMoneyCard.id("debt-aom")
      milestonesCard.id("debt-milestones")
    }
    .padding()
  }

  /// Screenshot scroll target from the launch args (`dd-scroll=strategy |
  /// aom | milestones`). `nil` in normal use — the tab opens at the top.
  static var screenshotScrollTarget: String? {
    for arg in ProcessInfo.processInfo.arguments where arg.hasPrefix("dd-scroll=") {
      let section = String(arg.dropFirst("dd-scroll=".count))
      switch section {
      case "strategy": return "debt-strategy"
      case "aom": return "debt-aom"
      case "milestones": return "debt-milestones"
      default: return nil
      }
    }
    return nil
  }

  // MARK: - Strategy + what-if

  private var strategyCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Payoff strategy")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      Picker("Strategy", selection: $strategy) {
        ForEach(DebtStrategy.allCases, id: \.self) { s in
          Text(s.title).tag(s)
        }
      }
      .pickerStyle(.segmented)
      .accessibilityLabel("Payoff strategy")
      Text(strategy.subtitle)
        .font(.caption)
        .foregroundStyle(.secondary)
      if let saved = DebtMath.interestSaved(preferred: plan, baseline: otherPlan),
        saved > 0
      {
        Text(
          "\(strategy.title) saves \(Money.string(cents: saved)) in interest vs \(otherPlan.strategy.title.lowercased())."
        )
        .font(.subheadline.bold())
        .foregroundStyle(.green)
        .accessibilityLabel(
          "\(strategy.title) saves \(Money.string(cents: saved)) versus \(otherPlan.strategy.title)")
      }
      payoffSummary(plan: plan)
    }
    .padding()
    .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.12)))
  }

  private func payoffSummary(plan: DebtPayoffPlan) -> some View {
    Group {
      if let months = plan.monthsToDebtFree, let date = plan.debtFreeDate {
        Label(
          "Debt-free by \(date.formatted(.dateTime.month(.wide).year())) — \(months) month\(months == 1 ? "" : "s")",
          systemImage: "flag.checkered"
        )
        .font(.subheadline.bold())
        Text("Total interest \(Money.string(cents: plan.totalInterest))")
          .font(.caption)
          .monospacedDigit()
          .foregroundStyle(.secondary)
      } else {
        Label(
          "Minimums don't cover the interest — raise the extra payment.",
          systemImage: "exclamationmark.triangle"
        )
        .font(.subheadline.bold())
        .foregroundStyle(.orange)
      }
    }
  }

  private var whatIfCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("What-if extra payment")
          .font(.headline)
          .accessibilityAddTraits(.isHeader)
        Spacer()
        Text(Money.string(cents: extraCents))
          .font(.subheadline.bold())
          .monospacedDigit()
      }
      Slider(value: $extraDollars, in: 0...1000, step: 25)
        .accessibilityLabel("Extra monthly payment")
        .accessibilityValue(Money.string(cents: extraCents))
      let base = DebtMath.payoff(loans: live, strategy: strategy, extraCents: 0)
      if let withExtra = plan.monthsToDebtFree,
        let withoutExtra = base.monthsToDebtFree,
        withExtra < withoutExtra
      {
        Text(
          "An extra \(Money.string(cents: extraCents))/mo gets you out \(withoutExtra - withExtra) month\(withoutExtra - withExtra == 1 ? "" : "s") sooner and saves \(Money.string(cents: max(base.totalInterest - plan.totalInterest, 0)))."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      } else if extraCents == 0 {
        Text("Move the slider to see how an extra payment changes your debt-free date.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
    .padding()
    .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.12)))
  }

  // MARK: - Payoff timeline

  private var timelineCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Payoff timeline")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      let byID = Dictionary(uniqueKeysWithValues: live.map { ($0.id, $0) })
      ForEach(plan.loans, id: \.loanID) { row in
        let loan = byID[row.loanID]
        VStack(alignment: .leading, spacing: 2) {
          HStack {
            Text(loan?.name ?? "Debt")
              .font(.subheadline)
            Spacer()
            if let m = row.months {
              Text("\(m) mo · \(Money.string(cents: row.interestPaid)) interest")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            } else {
              Text("never at this budget")
                .font(.caption.bold())
                .foregroundStyle(.orange)
            }
          }
          if let m = row.months, let total = plan.monthsToDebtFree, total > 0 {
            BudgetProgressBar(
              progress: 1.0 - Double(m) / Double(max(total, 1)), tint: .green)
          }
        }
        .padding(.vertical, 2)
        .accessibilityLabel(
          "\(loan?.name ?? "Debt"), \(row.months.map { "\($0) months" } ?? "never at this budget"), \(Money.string(cents: row.interestPaid)) interest")
        if row.loanID != plan.loans.last?.loanID { Divider() }
      }
    }
    .padding()
    .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.12)))
  }

  // MARK: - Debt list

  private var emptyCard: some View {
    VStack(spacing: 8) {
      Image(systemName: "checkmark.circle")
        .font(.largeTitle)
        .foregroundStyle(.green)
      Text("No debts — you're free!")
        .font(.headline)
      Text("Add a loan, card, or balance to build a payoff plan.")
        .font(.caption)
        .foregroundStyle(.secondary)
      Button("Add your first debt") { showingAdd = true }
        .font(.subheadline.bold())
        .foregroundStyle(.green)
        .disabled(store.isClosed)
    }
    .frame(maxWidth: .infinity)
    .padding()
    .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.12)))
  }

  private var debtsCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("Your debts")
          .font(.headline)
          .accessibilityAddTraits(.isHeader)
        Spacer()
        Text(Money.string(cents: store.totalDebtCents))
          .font(.subheadline.bold())
          .monospacedDigit()
          .accessibilityLabel("Total owed \(Money.string(cents: store.totalDebtCents))")
      }
      ForEach(live) { loan in
        Button { editing = loan } label: {
          VStack(alignment: .leading, spacing: 2) {
            HStack {
              Text(loan.name).font(.subheadline)
              Spacer()
              Text(Money.string(cents: loan.balance))
                .font(.subheadline.bold())
                .monospacedDigit()
            }
            Text(
              "\(String(format: "%.2f", loan.apr))% APR · \(Money.string(cents: loan.minPayment))/mo · due day \(loan.dueDay)"
            )
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            let split = DebtMath.monthlySplit(
              balanceCents: loan.balance, aprPercent: loan.apr,
              paymentCents: loan.minPayment)
            Text(
              "min covers \(Money.string(cents: split.interest)) interest + \(Money.string(cents: split.principal)) principal"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
          }
          .padding(.vertical, 4)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Edit \(loan.name)")
        if loan.id != live.last?.id { Divider() }
      }
    }
    .padding()
    .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.12)))
  }

  // MARK: - Age-of-Money + Buffer (gamified Rule 4)

  private var incomeCategoryIDs: Set<UUID> {
    Set(
      store.month.groups.filter(\.isIncomeGroup).flatMap { $0.categories.map(\.id) })
  }

  private var creditSpendAccountIDs: Set<UUID> {
    // Real card marker (plan 04 review P1-2): only `creditCard`-kind accounts
    // count as card spend. `offBudget` is NOT a card proxy — savings can be
    // off-budget without being cards, and cards can be on-budget.
    Set(store.accounts.filter { $0.kind == .creditCard && !$0.tombstone }.map(\.id))
  }

  private var ageDays: Double? {
    ageOfMoneyDays(
      transactions: store.transactions, incomeCategoryIDs: incomeCategoryIDs,
      creditSpendAccountIDs: creditSpendAccountIDs)
  }

  private var bufferPct: Double {
    nextMonthFundedPercent(
      heldCents: store.heldForNextMonthTotal,
      needCents: max(EnvelopeMath.totalPlanned(store.month), 0))
  }

  private var ageOfMoneyCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Age of Money 🌱")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      if let days = ageDays {
        let target: Double = 30
        Text("Age \(Int(days))d → \(Int(target))d")
          .font(.title2.bold())
          .monospacedDigit()
          .foregroundStyle(days >= target ? .green : .primary)
          .accessibilityLabel(
            "Age of money \(Int(days)) days, goal \(Int(target)) days")
        BudgetProgressBar(progress: min(days / 50.0, 1), tint: days >= target ? .green : .orange)
        Text(
          days >= target
            ? "You're living on last month's money. 🎉"
            : days >= 15
              ? "Getting seasoned — keep pushing spending into the future."
              : "Young dollars — fund next month to age them."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      } else {
        Text("Not enough history yet — log income and spending to grow your Age of Money.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      // Buffer ring.
      HStack(spacing: 12) {
        BufferRing(progress: bufferPct)
          .frame(width: 56, height: 56)
          .accessibilityLabel(
            "Next month funded \(Int(bufferPct * 100)) percent")
        VStack(alignment: .leading, spacing: 2) {
          Text("Next-Month Funded \(Int(bufferPct * 100))%")
            .font(.subheadline.bold())
          Text("\(Money.string(cents: store.heldForNextMonthTotal)) set aside")
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
          if bufferPct < 1 {
            Button("Fund next month →") {
              router.tab = .budget
            }
            .font(.caption.bold())
            .foregroundStyle(.green)
            .accessibilityHint("Open the Budget tab to set income aside")
          }
        }
      }
    }
    .padding()
    .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.12)))
    .onAppear {
      // Streak nudge (plan 04 §3): one local reminder, scheduled when the
      // card appears. Permission is requested once; denial is silent.
      DebtStreak.scheduleIfNeeded(
        transactions: store.transactions,
        isEnabled: bufferPct < 1 || (ageDays ?? 0) < 30)
    }
  }

  // MARK: - Milestones + net worth + retirement

  private var checkedSteps: Set<Int> {
    (try? JSONDecoder().decode(Set<Int>.self, from: checkedStepsData)) ?? []
  }

  private func toggleStep(_ step: Milestone) {
    var set = checkedSteps
    if set.contains(step.rawValue) { set.remove(step.rawValue) } else { set.insert(step.rawValue) }
    checkedStepsData = (try? JSONEncoder().encode(set)) ?? Data()
  }

  private var netWorthCents: Int {
    MilestoneMath.netWorth(
      assetsCents: max(assetsCents, 0), debtsCents: store.totalDebtCents)
  }

  private var milestonesCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Milestones")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      let suggested = MilestoneMath.suggestedStep(
        starterSaved: checkedSteps.contains(1) || starterFundSaved,
        nonMortgageDebtCents: max(store.totalDebtCents - mortgageOwedCents, 0),
        emergencyMonths: emergencyMonths, investing: investing15,
        collegeSaving: collegeDone, mortgageOwedCents: mortgageOwedCents)
      Text("You're on \(suggested.title): \(suggested.headline)")
        .font(.subheadline.bold())
        .foregroundStyle(.green)
      ForEach(Milestone.allCases, id: \.rawValue) { step in
        Button { toggleStep(step) } label: {
          HStack {
            Image(
              systemName: checkedSteps.contains(step.rawValue)
                ? "checkmark.circle.fill" : "circle")
              .foregroundStyle(
                checkedSteps.contains(step.rawValue) ? .green : .secondary)
            VStack(alignment: .leading, spacing: 1) {
              Text(step.title).font(.caption.bold())
              Text(step.headline).font(.subheadline)
            }
            .foregroundStyle(.primary)
            Spacer()
            if step == suggested, !checkedSteps.contains(step.rawValue) {
              Text("YOU ARE HERE")
                .font(.caption2.bold())
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.green.opacity(0.15)))
                .foregroundStyle(.green)
            }
          }
          .padding(.vertical, 4)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
          "\(step.title), \(step.headline), \(checkedSteps.contains(step.rawValue) ? "done" : "not done")")
      }
      Divider()
      // Your numbers (device-local; drives the suggestion above).
      VStack(alignment: .leading, spacing: 6) {
        Text("Your numbers").font(.subheadline.bold())
        Toggle("Starter $1,000 saved", isOn: $starterFundSaved)
          .accessibilityLabel("Starter one thousand dollars saved")
        Stepper(
          "Emergency fund: \(emergencyMonths, specifier: "%.1f") months",
          value: $emergencyMonths, in: 0...12, step: 0.5
        )
        .accessibilityLabel("Emergency fund months")
        .accessibilityValue("\(emergencyMonths, specifier: "%.1f") months")
        Toggle("Investing 15% for retirement", isOn: $investing15)
        Toggle("College funded (or no kids)", isOn: $collegeDone)
        HStack {
          TextField("Mortgage owed $", text: $mortgageText)
            .decimalKeyboard()
            .textFieldStyle(.roundedBorder)
            .frame(maxWidth: 140)
            .onChange(of: mortgageText) { _, new in
              mortgageOwedCents = Money.parseCents(new) ?? 0
            }
            .accessibilityLabel("Mortgage owed dollars")
          Spacer()
          Text(Money.string(cents: max(mortgageOwedCents, 0)))
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
        Text("Debts minus mortgage drive Step 2; the suggestion updates as you fill these in.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      Divider()
      // Net worth.
      VStack(alignment: .leading, spacing: 4) {
        Text("Net worth").font(.subheadline.bold())
        HStack {
          TextField("Assets $", text: $assetsText)
            .decimalKeyboard()
            .textFieldStyle(.roundedBorder)
            .frame(maxWidth: 140)
            .onChange(of: assetsText) { _, new in
              assetsCents = Money.parseCents(new) ?? 0
            }
          Spacer()
          Text(Money.string(cents: netWorthCents))
            .font(.headline)
            .monospacedDigit()
            .foregroundStyle(netWorthCents < 0 ? .red : .green)
        }
        .accessibilityLabel("Net worth \(Money.string(cents: netWorthCents))")
        Text("assets − \(Money.string(cents: store.totalDebtCents)) debts")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      Divider()
      // Retirement projection (compound, local).
      VStack(alignment: .leading, spacing: 4) {
        Text("Retirement projection").font(.subheadline.bold())
        HStack {
          TextField("Monthly $", text: $investText)
            .decimalKeyboard()
            .textFieldStyle(.roundedBorder)
            .frame(maxWidth: 140)
            .onChange(of: investText) { _, new in
              monthlyInvestCents = Money.parseCents(new) ?? 0
            }
          Spacer()
          let fv = MilestoneMath.retirementFV(
            currentCents: Double(max(assetsCents, 0)),
            monthlyCents: Double(max(monthlyInvestCents, 0)),
            annualReturnPercent: 7, years: 30)
          Text(Money.string(cents: Int(fv)))
            .font(.headline)
            .monospacedDigit()
        }
        Text("7% return, 30 years, compound projection — not advice.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
    .padding()
    .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.12)))
  }

  // MARK: - Confetti

  @ViewBuilder
  private var confettiOverlay: some View {
    if confettiBurst > 0 {
      ConfettiView(burst: confettiBurst)
        .allowsHitTesting(false)
    }
  }

  private var debtFreeSheet: some View {
    VStack(spacing: 12) {
      Text("🎉").font(.system(size: 64))
      Text("Debt-free!")
        .font(.title.bold())
      Text("Every dollar you were sending to lenders is yours again. Tell it where to go.")
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
      Button("Keep going") {
        celebrating = false
        confettiBurst += 1
      }
      .buttonStyle(.borderedProminent)
    }
    .padding()
    .accessibilityLabel("Debt-free celebration")
  }
}

// MARK: - Loan add/edit sheet

private struct LoanFormSheet: View {
  @ObservedObject var store: BudgetStore
  var loan: Loan?

  @State private var name: String
  @State private var balanceText: String
  @State private var aprText: String
  @State private var minText: String
  @State private var dueDay: Int
  @Environment(\.dismiss) private var dismiss

  init(store: BudgetStore, loan: Loan?) {
    self.store = store
    self.loan = loan
    self._name = State(initialValue: loan?.name ?? "")
    self._balanceText = State(
      initialValue: loan.map { String(format: "%.2f", Double($0.balance) / 100.0) } ?? "")
    self._aprText = State(initialValue: loan.map { String($0.apr) } ?? "")
    self._minText = State(
      initialValue: loan.map { String(format: "%.2f", Double($0.minPayment) / 100.0) } ?? "")
    self._dueDay = State(initialValue: loan?.dueDay ?? 1)
  }

  private var balanceCents: Int? { Money.parseCents(balanceText) }
  private var minCents: Int? { Money.parseCents(minText) }
  private var apr: Double? { Double(aprText) }

  private var valid: Bool {
    !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && (balanceCents ?? 0) > 0 && (minCents ?? 0) > 0
      && (apr ?? -1) >= 0 && (apr ?? 101) <= 100
  }

  var body: some View {
    NavigationStack {
      Form {
        TextField("Name (e.g. Chase Sapphire)", text: $name)
          .neverAutocapitalize()
        TextField("Balance $", text: $balanceText)
          .decimalKeyboard()
        TextField("APR %", text: $aprText)
          .decimalKeyboard()
        TextField("Minimum $/mo", text: $minText)
          .decimalKeyboard()
        Stepper("Due day: \(dueDay)", value: $dueDay, in: 1...28)
        if let b = balanceCents, let a = apr, let m = minCents,
          b > 0, m > 0, a >= 0
        {
          let months = DebtMath.payoff(
            loans: [
              Loan(
                monthKey: "", name: "x", balance: b, apr: a, minPayment: m,
                dueDay: dueDay)
            ], strategy: .avalanche).monthsToDebtFree
          Text(
            months.map { "Solo payoff: \($0) month\($0 == 1 ? "" : "s") at minimums" }
              ?? "Minimums don't cover this loan's interest."
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }
        if let loan {
          Section {
            Button("Delete debt", role: .destructive) {
              store.deleteLoan(id: loan.id)
              dismiss()
            }
            Text("Deletes apply to this month only — other months keep their own snapshot.")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }
      }
      .navigationTitle(loan == nil ? "Add debt" : "Edit debt")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") {
            guard valid,
              let b = balanceCents, let a = apr, let m = minCents
            else { return }
            if var existing = loan {
              existing.name = name
              existing.balance = b
              existing.apr = a
              existing.minPayment = m
              existing.dueDay = dueDay
              store.updateLoan(existing)
            } else {
              _ = store.addLoan(
                name: name, balance: b, apr: a, minPayment: m,
                dueDay: dueDay)
            }
            dismiss()
          }
          .disabled(!valid)
        }
      }
    }
  }
}

// MARK: - Buffer ring + confetti (renderer-safe shapes)

/// Next-Month Funded ring: static circle trim, no animation.
public struct BufferRing: View {
  public var progress: Double
  public init(progress: Double) { self.progress = progress }

  public var body: some View {
    ZStack {
      Circle()
        .stroke(Color.secondary.opacity(0.2), lineWidth: 8)
      Circle()
        .trim(from: 0, to: min(max(progress, 0), 1))
        .stroke(progress >= 1 ? Color.green : Color.orange, lineWidth: 8)
        .rotationEffect(.degrees(-90))
      Text("\(Int(min(max(progress, 0), 1) * 100))%")
        .font(.caption2.bold())
        .monospacedDigit()
    }
    .accessibilityHidden(true)
  }
}

/// Lightweight confetti: one-shot falling pieces, no repeating animation.
/// Honors Reduce Motion by rendering a static badge with no animation.
private struct ConfettiView: View {
  var burst: Int
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var fallen = false

  private struct Piece: Identifiable {
    var id: Int
    var x: Double
    var delay: Double
    var color: Color
  }

  private var pieces: [Piece] {
    let colors: [Color] = [.red, .green, .blue, .orange, .purple, .yellow]
    return (0..<60).map { i in
      Piece(
        id: i &* 1_000 &+ burst, x: Double((i * 37) % 100) / 100.0,
        delay: Double(i % 10) / 25.0, color: colors[i % colors.count])
    }
  }

  var body: some View {
    if reduceMotion {
      VStack {
        Text("🎉")
          .font(.system(size: 48))
          .accessibilityLabel("Celebration")
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
      .allowsHitTesting(false)
      .accessibilityHidden(false)
    } else {
      GeometryReader { proxy in
      ZStack {
        ForEach(pieces) { piece in
          RoundedRectangle(cornerRadius: 2)
            .fill(piece.color)
            .frame(width: 8, height: 12)
            .position(
              x: piece.x * proxy.size.width,
              y: fallen ? proxy.size.height + 20 : -20)
            .animation(
              .easeIn(duration: 1.6).delay(piece.delay), value: fallen)
        }
      }
      .onAppear {
        fallen = false
        withAnimation { fallen = true }
      }
      .onChange(of: burst) { _, _ in
        fallen = false
        withAnimation { fallen = true }
      }
      }
    }
  }
}

// MARK: - Streak local notification (plan 04 §3)

/// Schedules one streak-nudge local notification. Permission is requested
/// once; denial or a disabled toggle is silent. Test seam: `shouldSchedule`
/// is pure.
public enum DebtStreak {
  public static func shouldSchedule(isEnabled: Bool) -> Bool { isEnabled }

  public static func scheduleIfNeeded(
    transactions: [BudgetTransaction], isEnabled: Bool
  ) {
    #if canImport(UserNotifications)
      // Never prompt from the screenshot seed (PR shots stay clean).
      guard shouldSchedule(isEnabled: isEnabled),
        !ProcessInfo.processInfo.arguments.contains("dd-screenshot-seed")
      else { return }
      let center = UNUserNotificationCenter.current()
      center.getNotificationSettings { settings in
        let schedule = {
          let content = UNMutableNotificationContent()
          content.title = "Keep your streak alive"
          content.body = streakNudgeBody(
            streakDays: currentStreakDays(transactions: transactions))
          let trigger = UNTimeIntervalNotificationTrigger(
            timeInterval: 20 * 3_600, repeats: false)
          let request = UNNotificationRequest(
            identifier: "debt-streak-nudge", content: content,
            trigger: trigger)
          center.add(request)
        }
        switch settings.authorizationStatus {
        case .notDetermined:
          center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            if granted { schedule() }
          }
        case .authorized, .provisional:
          schedule()
        default:
          break
        }
      }
    #endif
  }

  /// Consecutive days (through today/yesterday) with ≥1 alive transaction.
  /// Pure for tests.
  public static func currentStreakDays(
    transactions: [BudgetTransaction], now: Date = Date(),
    calendar: Calendar = .current
  ) -> Int {
    let days = Set(
      transactions.filter(\.isAlive).map {
        calendar.startOfDay(for: $0.date)
      })
    guard !days.isEmpty else { return 0 }
    var cursor = calendar.startOfDay(for: now)
    // A streak is alive if today OR yesterday has activity (today may just
    // not be logged yet).
    if !days.contains(cursor) {
      cursor = calendar.date(byAdding: .day, value: -1, to: cursor) ?? cursor
      guard days.contains(cursor) else { return 0 }
    }
    var streak = 0
    while days.contains(cursor) {
      streak += 1
      cursor = calendar.date(byAdding: .day, value: -1, to: cursor) ?? cursor
      guard streak < 365 * 5 else { break }
    }
    return streak
  }
}
