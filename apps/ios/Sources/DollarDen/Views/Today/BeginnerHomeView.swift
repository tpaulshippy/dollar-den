import Foundation
import SwiftUI

#if canImport(UIKit)
  import UIKit
#endif

// MARK: - Beginner palette (file-private, dynamic)
//
// Finch-inspired nature palette for the Beginner lens only — the full app
// keeps the global DenA11y tokens. Colors resolve per trait collection
// (light/dark + Increase Contrast) so both modes stay native; the
// non-UIKit (macOS test) fallback uses the light values, like DenA11y.
#if canImport(UIKit)
  private func beginnerDynamicUIColor(
    light: UInt32, dark: UInt32, lightHigh: UInt32, darkHigh: UInt32
  ) -> UIColor {
    UIColor(dynamicProvider: { traits in
      let hex: UInt32
      switch (traits.userInterfaceStyle, traits.accessibilityContrast) {
      case (.dark, .high): hex = darkHigh
      case (.dark, _): hex = dark
      case (_, .high): hex = lightHigh
      default: hex = light
      }
      return UIColor(
        red: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: 1)
    })
  }

  private extension UIColor {
    static var beginnerBackground: UIColor {
      beginnerDynamicUIColor(light: 0xCDEBF7, dark: 0x0F2637, lightHigh: 0xCDEBF7, darkHigh: 0x081B29)
    }
    static var beginnerCard: UIColor {
      beginnerDynamicUIColor(light: 0xFFFDF6, dark: 0x1C3D55, lightHigh: 0xFFFFFF, darkHigh: 0x26536F)
    }
    static var beginnerInset: UIColor {
      beginnerDynamicUIColor(light: 0xE4F4E6, dark: 0x22485F, lightHigh: 0xD9F0DC, darkHigh: 0x2F5D7A)
    }
    static var beginnerInk: UIColor {
      beginnerDynamicUIColor(light: 0x14406B, dark: 0xEAF6FF, lightHigh: 0x0A2E52, darkHigh: 0xFFFFFF)
    }
    static var beginnerMuted: UIColor {
      beginnerDynamicUIColor(light: 0x33587A, dark: 0xA9C6DE, lightHigh: 0x224A6B, darkHigh: 0xD6EBFA)
    }
    static var beginnerAccent: UIColor {
      beginnerDynamicUIColor(light: 0x256B29, dark: 0x7ED491, lightHigh: 0x1B5E20, darkHigh: 0xA7E8B5)
    }
    static var beginnerAccentFill: UIColor {
      // Deep leaf in both modes so white bold prominent-button text passes.
      beginnerDynamicUIColor(light: 0x256B29, dark: 0x256B29, lightHigh: 0x1B5E20, darkHigh: 0x1B5E20)
    }
    static var beginnerCoral: UIColor {
      beginnerDynamicUIColor(light: 0xC2512F, dark: 0xFFA987, lightHigh: 0xA63E1F, darkHigh: 0xFFC4A8)
    }
    static var beginnerCoralTint: UIColor {
      beginnerDynamicUIColor(light: 0xFFE3D6, dark: 0x6B3A2E, lightHigh: 0xFFD9C4, darkHigh: 0x7A4433)
    }
    static var beginnerWarning: UIColor {
      beginnerDynamicUIColor(light: 0x9A5B00, dark: 0xFFB84D, lightHigh: 0x7A4700, darkHigh: 0xFFCC80)
    }
    static var beginnerDanger: UIColor {
      beginnerDynamicUIColor(light: 0xB3261E, dark: 0xFF9D94, lightHigh: 0x8F1D16, darkHigh: 0xFFB4A8)
    }
  }

  private extension Color {
    static var beginnerBackground: Color { Color(uiColor: .beginnerBackground) }
    static var beginnerCard: Color { Color(uiColor: .beginnerCard) }
    static var beginnerInset: Color { Color(uiColor: .beginnerInset) }
    static var beginnerInk: Color { Color(uiColor: .beginnerInk) }
    static var beginnerMuted: Color { Color(uiColor: .beginnerMuted) }
    static var beginnerAccent: Color { Color(uiColor: .beginnerAccent) }
    static var beginnerAccentFill: Color { Color(uiColor: .beginnerAccentFill) }
    static var beginnerCoral: Color { Color(uiColor: .beginnerCoral) }
    static var beginnerCoralTint: Color { Color(uiColor: .beginnerCoralTint) }
    static var beginnerWarning: Color { Color(uiColor: .beginnerWarning) }
    static var beginnerDanger: Color { Color(uiColor: .beginnerDanger) }
  }
#else
  private extension Color {
    static var beginnerBackground: Color { Color(red: 205 / 255, green: 235 / 255, blue: 247 / 255, opacity: 1) }
    static var beginnerCard: Color { Color(red: 255 / 255, green: 253 / 255, blue: 246 / 255, opacity: 1) }
    static var beginnerInset: Color { Color(red: 228 / 255, green: 244 / 255, blue: 230 / 255, opacity: 1) }
    static var beginnerInk: Color { Color(red: 20 / 255, green: 64 / 255, blue: 107 / 255, opacity: 1) }
    static var beginnerMuted: Color { Color(red: 51 / 255, green: 88 / 255, blue: 122 / 255, opacity: 1) }
    static var beginnerAccent: Color { Color(red: 37 / 255, green: 107 / 255, blue: 41 / 255, opacity: 1) }
    static var beginnerAccentFill: Color { Color(red: 37 / 255, green: 107 / 255, blue: 41 / 255, opacity: 1) }
    static var beginnerCoral: Color { Color(red: 194 / 255, green: 81 / 255, blue: 47 / 255, opacity: 1) }
    static var beginnerCoralTint: Color { Color(red: 255 / 255, green: 227 / 255, blue: 214 / 255, opacity: 1) }
    static var beginnerWarning: Color { Color(red: 154 / 255, green: 91 / 255, blue: 0 / 255, opacity: 1) }
    static var beginnerDanger: Color { Color(red: 179 / 255, green: 38 / 255, blue: 30 / 255, opacity: 1) }
  }
#endif

// MARK: - Beginner lens (issue #26)
//
// Adult first-budget home: one screen, real balances, no shame copy, no
// fake currency/stars/pets. All math derives from the store (open banking/
// cash wallets, live funds, transactions) via `BeginnerMath`; the full
// five-tab app sees the same data when the user graduates. Visual tokens
// follow `TodayView` spacing/card structure but use the file-private
// beginner palette above (12pt card corners, 44pt minimum targets,
// static heatmap, `.denFullCard()` sheets).

/// Wallet kinds offered in Beginner. Credit cards are deliberately absent:
/// in Beginner a wallet is only a place real income/spending is logged.
private enum BeginnerWalletKind: String, CaseIterable, Identifiable {
  case cash, checking, savings, other

  var id: String { rawValue }

  var title: String {
    switch self {
    case .cash: return "Cash"
    case .checking: return "Checking"
    case .savings: return "Savings"
    case .other: return "Other"
    }
  }

  var icon: String {
    switch self {
    case .cash: return "banknote"
    case .checking: return "building.columns"
    case .savings: return "piggy.bank"
    case .other: return "building.columns"
    }
  }

  /// Wallet-row glyph by the account's actual kind/subtype (money-market
  /// keeps its own chart glyph even though its picker title reads “Other”).
  static func rowSymbol(for account: Account) -> String {
    switch account.kind {
    case .cash: return "banknote"
    case .creditCard: return "building.columns"
    case .banking:
      switch account.subtype {
      case .savings: return "piggy.bank"
      case .moneyMarket: return "chart.line.uptrend.xyaxis"
      case .checking, .other, nil: return "building.columns"
      }
    }
  }

  var accountKind: AccountKind {
    switch self {
    case .cash: return .cash
    case .checking, .savings, .other: return .banking
    }
  }

  var subtype: BankingSubtype? {
    switch self {
    case .cash: return nil
    case .checking: return .checking
    case .savings: return .savings
    case .other: return .other
    }
  }

  static func ofAccount(_ account: Account) -> BeginnerWalletKind {
    switch account.kind {
    case .cash: return .cash
    case .creditCard: return .other
    case .banking:
      switch account.subtype {
      case .checking: return .checking
      case .savings: return .savings
      case .moneyMarket, .other, nil: return .other
      }
    }
  }
}

/// Find-or-create the "Goals" group, then a fund category with a target.
/// `planned` stays 0: encoding "already saved" as planned would inflate
/// plan totals and double-count on carryover rollover (planned_new =
/// planned_old + carry). Saved progress therefore starts at $0 and grows
/// only when money is actually assigned to the envelope.
@MainActor
@discardableResult
private func beginnerCreateGoal(
  store: BudgetStore, name: String, targetCents: Int
) -> Bool {
  let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !trimmed.isEmpty, targetCents > 0 else { return false }
  let groupID =
    store.month.groups.first(where: {
      $0.name.localizedCaseInsensitiveCompare("Goals") == .orderedSame
    })?.id
    ?? store.addGroup(name: "Goals")
  guard let groupID,
    let categoryID = store.addCategory(
      groupID: groupID, name: trimmed, planned: 0)
  else { return false }
  store.setFundState(
    categoryID: categoryID, isFund: true, targetAmount: targetCents)
  return store.fundState(for: categoryID)?.isFund == true
}

private func beginnerAnnounce(_ message: String) {
  #if canImport(UIKit)
    UIAccessibility.post(notification: .announcement, argument: message)
  #endif
}

/// SF Symbols for history rows and reason chips, matched on the saved
/// payee/chip text (stored payees are free text, so unknown entries fall
/// back gracefully). Decorative only — rows/chips keep their text labels
/// and VoiceOver strings, so icons never carry meaning alone.
private enum BeginnerEntryIcon {
  private static let spendingByChip: [String: String] = [
    "groceries": "cart.fill",
    "eating out": "fork.knife",
    "transport": "car.fill",
    "bills": "doc.fill",
    "shopping": "bag.fill",
    "health": "heart.fill",
    "something fun": "sparkles",
    "fun": "sparkles",
  ]

  private static let incomeByChip: [String: String] = [
    "paycheck": "briefcase.fill",
    "side work": "wrench.and.screwdriver.fill",
    "benefits": "checkmark.seal.fill",
    "refund": "arrow.counterclockwise.circle.fill",
    "sold something": "tag.fill",
  ]

  private static func normalized(_ text: String) -> String {
    text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  }

  /// History leading icon: income always down-arrow (accent tint);
  /// spending matches a known chip, else muted up-arrow fallback.
  static func history(payee: String, isIncome: Bool) -> (symbol: String, tinted: Bool) {
    if isIncome { return ("arrow.down.circle.fill", true) }
    if let symbol = spendingByChip[normalized(payee)] {
      return (symbol, true)
    }
    return ("arrow.up.circle.fill", false)
  }

  /// Quick-log chip icon, or nil (e.g. “Other”) for no icon.
  static func chip(_ chip: String, kind: BeginnerLogKind) -> String? {
    switch kind {
    case .spending: return spendingByChip[normalized(chip)]
    case .income: return incomeByChip[normalized(chip)]
    }
  }
}

/// Small tinted tile for leading row icons. Sizes with Dynamic Type
/// (padding around the glyph, no fixed frame) and stays decorative.
private struct BeginnerIconTile: View {
  var symbol: String
  var tint: Color = .beginnerAccent

  var body: some View {
    Image(systemName: symbol)
      .font(.subheadline)
      .foregroundStyle(tint)
      .padding(.horizontal, 9)
      .padding(.vertical, 8)
      .background(Circle().fill(Color.beginnerInset))
      .accessibilityHidden(true)
  }
}

/// Income vs spending for the quick-log sheet (entry button picks the kind;
/// there is no in-sheet toggle to flip a sign by mistake).
private enum BeginnerLogKind {
  case income, spending

  var title: String { self == .income ? "Add income" : "Log spending" }
  var typeLabel: String { self == .income ? "Income" : "Spending" }
  var reasonPrompt: String {
    self == .income ? "Where's it from?" : "What was it for?"
  }
  var notePlaceholder: String {
    self == .income ? "e.g. Acme Corp" : "e.g. Market Street Market"
  }
  var chips: [String] {
    switch self {
    case .spending:
      return [
        "Groceries", "Eating out", "Transport", "Bills",
        "Shopping", "Health", "Something fun", "Other",
      ]
    case .income:
      return ["Paycheck", "Side work", "Benefits", "Refund", "Sold something", "Other"]
    }
  }
}

private struct BeginnerToast {
  var message: String
  var transactionID: UUID?
  var canUndo: Bool
}

/// Wallet-removal dialog state: confirm (zero balance, destructive allowed),
/// blocked (non-zero balance, informational only), or failed (store refused).
private enum WalletRemoval {
  case confirm(Account)
  case blocked(Account)
  case failed(Account)

  var account: Account {
    switch self {
    case .confirm(let account), .blocked(let account), .failed(let account):
      return account
    }
  }
}

// MARK: - Home

public struct BeginnerHomeView: View {
  @ObservedObject var store: BudgetStore
  var onGraduate: () -> Void

  @AppStorage(BeginnerMode.nameKey) private var beginnerName = ""
  @AppStorage(BeginnerMode.defaultWalletIDKey) private var defaultWalletIDString = ""
  @AppStorage("dd.discreetAmounts") private var discreet = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  @State private var onboardingDone: Bool
  @State private var logKind: BeginnerLogKind = .spending
  @State private var showingLog = false
  @State private var showingGoals = false
  @State private var showingAddWallet = false
  @State private var showingGraduate = false
  @State private var toast: BeginnerToast?
  @State private var toastGeneration = 0
  /// History entry awaiting delete confirmation (long-press / VoiceOver).
  @State private var pendingDelete: BudgetTransaction?
  /// Wallet awaiting removal confirmation (trash button on non-default rows).
  @State private var walletRemoval: WalletRemoval?
  /// Dollar-bill wander phases (hero decoration): independent autoreversing
  /// toggles per axis so the path meanders instead of looping mechanically.
  /// The trailing bill runs its own phases at different durations.
  @State private var billPhaseX = false
  @State private var billPhaseY = false
  @State private var billPhaseRotation = false
  @State private var trailPhaseX = false
  @State private var trailPhaseY = false
  @State private var trailPhaseRotation = false

  public init(store: BudgetStore, onGraduate: @escaping () -> Void) {
    self.store = store
    self.onGraduate = onGraduate
    // Onboarding runs only when the lens starts with no beginner wallets;
    // an existing household keeps its home directly.
    let hasWallet = store.openAccounts.contains {
      $0.kind == .banking || $0.kind == .cash
    }
    _onboardingDone = State(initialValue: hasWallet)
  }

  // MARK: Derived

  private var beginnerWallets: [Account] {
    store.openAccounts.filter { $0.kind == .banking || $0.kind == .cash }
  }

  private var walletBalances: [UUID: Int] {
    Dictionary(
      uniqueKeysWithValues: beginnerWallets.map {
        ($0.id, store.currentBalance(accountID: $0.id) ?? 0)
      })
  }

  private var totalCents: Int {
    walletBalances.values.reduce(0, +)
  }

  private var daysLeft: Int {
    BeginnerMath.daysLeft(monthKey: store.month.monthKey)
  }

  private var incomeCategoryIDs: Set<UUID> {
    Set(
      store.month.groups.filter(\.isIncomeGroup)
        .flatMap(\.categories).map(\.id))
  }

  private var primaryGoal: BeginnerGoalProgress? {
    BeginnerMath.primaryGoal(
      funds: store.liveFunds.map { fund in
        (
          name: fund.category.name,
          savedCents: store.fundBalance(categoryID: fund.category.id)
            ?? fund.category.remaining,
          targetCents: fund.state.targetAmount,
          isFavorite: fund.state.isFavorite
        )
      })
  }

  private var history: [BudgetTransaction] {
    Array(
      store.transactions
        .filter {
          $0.isAlive && $0.cleared && !$0.isOpeningBalance && $0.transferID == nil
        }
        .sorted { $0.date > $1.date }
        .prefix(5))
  }

  private var streak: BeginnerStreak {
    BeginnerMath.streak(transactions: store.transactions)
  }

  private var plannedCents: Int { EnvelopeMath.totalPlanned(store.month) }
  private var spentCents: Int {
    // Include the expunge ledger exactly like `MonthDigest.spent`, so
    // this lens and the full app agree on the month's totals after an
    // Undo (wallet reverses; historical spent stays — permanent-delete
    // semantics app-wide).
    EnvelopeMath.totalSpentIncludingUnassigned(
      store.month, transactions: store.transactions)
      + store.expungedUnassignedCents
  }

  private var levels: [BeginnerLevel] {
    let hasIncome = store.transactions.contains {
      $0.isAlive && !$0.isOpeningBalance
        && BeginnerMath.isIncomeTransaction($0, incomeCategoryIDs: incomeCategoryIDs)
    }
    return BeginnerMath.levels(
      hasIncome: hasIncome,
      hasGoal: !store.liveFunds.isEmpty,
      underWeeklyPace: BeginnerMath.isUnderWeeklyPace(
        plannedCents: plannedCents, spentCents: spentCents),
      streakCount: streak.count)
  }

  private var currentLevel: BeginnerLevel {
    levels.first(where: { !$0.isUnlocked }) ?? levels[levels.count - 1]
  }

  private var defaultWalletID: UUID? {
    if let stored = UUID(uuidString: defaultWalletIDString),
      beginnerWallets.contains(where: { $0.id == stored })
    {
      return stored
    }
    if let fallback = store.defaultAccountID(),
      beginnerWallets.contains(where: { $0.id == fallback })
    {
      return fallback
    }
    return beginnerWallets.first?.id
  }

  private func masked(_ cents: Int) -> String {
    discreet ? "•••" : Money.string(cents: cents)
  }

  private func walletNickname(for tx: BudgetTransaction) -> String {
    guard let accountID = tx.accountID else { return "No wallet" }
    return store.accounts.first(where: { $0.id == accountID })?.nickname ?? "No wallet"
  }

  /// One-line summary for the delete confirmation and its announcement:
  /// signed amount · payee · wallet · date (amount masked when discreet).
  private func deleteSummary(_ tx: BudgetTransaction) -> String {
    let isIncome = BeginnerMath.isIncomeTransaction(
      tx, incomeCategoryIDs: incomeCategoryIDs)
    let payeeText = tx.payee.trimmingCharacters(in: .whitespacesAndNewlines)
    let title = payeeText.isEmpty ? (isIncome ? "Income" : "Spending") : payeeText
    let amount = masked(abs(tx.amountCents))
    let signed = discreet ? amount : "\(isIncome ? "+" : "−")\(amount)"
    let dateText = tx.date.formatted(.dateTime.month(.abbreviated).day())
    return "\(signed) · \(title) · \(walletNickname(for: tx)) · \(dateText)"
  }

  /// Wallet-removal dialog message by state. Amounts go through `masked`
  /// so discreet mode never leaks a balance into the dialog.
  private func walletRemovalMessage(_ removal: WalletRemoval) -> String {
    switch removal {
    case .confirm:
      return "Its logged entries stay in your history."
    case .blocked(let account):
      let balance = walletBalances[account.id] ?? 0
      if balance < 0 {
        return "\(account.nickname) is \(masked(-balance)) below zero. Bring it to $0 here, or move it in the full version."
      }
      return "\(account.nickname) still has \(masked(balance)). Spend it to $0 here, or move it in the full version."
    case .failed:
      return "That wallet can't be removed right now."
    }
  }

  // MARK: Body

  public var body: some View {
    Group {
      if !onboardingDone {
        // NOT gated on wallets staying empty: step 2 creates the first
        // wallet mid-flow, and the goal step must still follow it.
        BeginnerOnboardingView(store: store, onGraduate: onGraduate) { onboardingDone = true }
      } else {
        homeStack
      }
    }
    .sheet(isPresented: $showingLog) {
      BeginnerQuickLogSheet(
        store: store, kind: logKind, wallets: beginnerWallets,
        initialWalletID: defaultWalletID,
        onLogged: { txID, message in
          toast = BeginnerToast(message: message, transactionID: txID, canUndo: true)
          toastGeneration += 1
          beginnerAnnounce("\(message). Undo available for 10 seconds.")
        })
    }
    .sheet(isPresented: $showingGoals) {
      BeginnerGoalsSheet(store: store)
    }
    .sheet(isPresented: $showingAddWallet) {
      BeginnerAddWalletSheet(store: store) { newID in
        defaultWalletIDString = newID.uuidString
      }
    }
    .sheet(isPresented: $showingGraduate) {
      BeginnerGraduateSheet(onConfirm: onGraduate)
    }
    .confirmationDialog(
      "Delete this entry?",
      isPresented: Binding(
        get: { pendingDelete != nil },
        set: { if !$0 { pendingDelete = nil } }),
      titleVisibility: .visible
    ) {
      Button("Delete entry", role: .destructive) {
        if let tx = pendingDelete {
          let summary = deleteSummary(tx)
          // Expunge (not trash) is permanent and syncs, and reverses the
          // derived wallet balance — same path as the 10s Undo toast.
          store.expungeTransaction(id: tx.id)
          pendingDelete = nil
          beginnerAnnounce("Entry deleted. \(summary)")
        }
      }
      Button("Cancel", role: .cancel) { pendingDelete = nil }
    } message: {
      if let tx = pendingDelete {
        Text(deleteSummary(tx))
      }
    }
    .confirmationDialog(
      walletRemoval.map { "Remove \($0.account.nickname)?" } ?? "",
      isPresented: Binding(
        get: { walletRemoval != nil },
        set: { if !$0 { walletRemoval = nil } }),
      titleVisibility: .visible
    ) {
      if let removal = walletRemoval {
        switch removal {
        case .confirm(let account):
          Button("Remove wallet", role: .destructive) {
            if store.deleteAccount(id: account.id) {
              walletRemoval = nil
              beginnerAnnounce("Wallet removed. \(account.nickname)")
            } else {
              // Store refused (balance moved from $0, etc.) — fall back to
              // the informational dialog instead of silently doing nothing.
              walletRemoval = .failed(account)
              beginnerAnnounce("That wallet can't be removed right now.")
            }
          }
          Button("Cancel", role: .cancel) { walletRemoval = nil }
        case .blocked, .failed:
          Button("Got it") { walletRemoval = nil }
        }
      }
    } message: {
      if let removal = walletRemoval {
        Text(walletRemovalMessage(removal))
      }
    }
    .task(id: toastGeneration) {
      guard let current = toast else { return }
      let generation = toastGeneration
      let seconds: UInt64 = current.canUndo ? 10 : 3
      try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
      // A newer toast restarts this task (id bump); never clear it from here.
      guard !Task.isCancelled, generation == toastGeneration, toast != nil else { return }
      toast = nil
    }
  }

  private var homeStack: some View {
    NavigationStack {
      ZStack(alignment: .bottom) {
        ScrollView {
          VStack(spacing: 16) {
            greetingHeader
            heroCard
            actionButtons
            recentCard
            goalsCard
            levelsCard
            heatmapCard
            walletsCard
            graduateSection
          }
          .padding()
        }
        .background(Color.beginnerBackground)
        .navigationTitle("Home")

        if let toast {
          toastView(toast)
            .padding(.horizontal)
            .padding(.bottom, 12)
            .transition(reduceMotion ? .identity : .opacity)
        }
      }
    }
  }

  private var greeting: String {
    let name = beginnerName.trimmingCharacters(in: .whitespacesAndNewlines)
    let base = dayGreeting()
    return name.isEmpty ? "\(base)." : "\(base), \(name)."
  }

  private var greetingHeader: some View {
    Text(greeting)
      .font(.title2.bold())
      .frame(maxWidth: .infinity, alignment: .leading)
      .accessibilityAddTraits(.isHeader)
      .accessibilityLabel(greeting)
  }

  // MARK: Hero

  private var heroCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(masked(totalCents))
        .font(.largeTitle.bold())
        .monospacedDigit()
        .minimumScaleFactor(0.6)
        .lineLimit(1)
        .foregroundStyle(heroTint)
        .accessibilityLabel(heroAccessibilityLabel)
        .accessibilityAddTraits(.isHeader)

      if beginnerWallets.isEmpty && history.isEmpty {
        Text("No money yet — add your first $ to start!")
          .font(.footnote)
          .foregroundStyle(Color.beginnerMuted)
          .fixedSize(horizontal: false, vertical: true)
      }

      if totalCents < 0 {
        // Visual footnote only — VoiceOver already carries this text via
        // the amount's label above, so hide the duplicate element.
        Text(overCopy)
          .font(.footnote)
          .foregroundStyle(Color.beginnerMuted)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityHidden(true)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12).fill(Color.beginnerCard))
    .overlay(alignment: .topTrailing) {
      billMotif
    }
  }

  /// Decorative wandering dollar bills in the hero card's top-right clear
  /// area (the amount is left-aligned). Never interactive, never announced.
  /// Reduce Motion: effective offsets collapse to the static pose (0 for
  /// the lead bill, a fixed trail offset for the second) and no animation
  /// is ever armed.
  private var billMotif: some View {
    ZStack {
      dollarBill(width: 38, opacity: 0.75)
        .offset(x: trailX, y: trailY)
        .rotationEffect(.degrees(trailRotation))

      dollarBill(width: 64, opacity: 1)
        .offset(x: billX, y: billY)
        .rotationEffect(.degrees(billRotation))
    }
    .padding(.top, -10)
    .padding(.trailing, 18)
    .allowsHitTesting(false)
    .accessibilityHidden(true)
    .onAppear {
      guard !reduceMotion else { return }
      withAnimation(.easeInOut(duration: 2.6).repeatForever(autoreverses: true)) {
        billPhaseX = true
      }
      withAnimation(.easeInOut(duration: 3.4).repeatForever(autoreverses: true)) {
        billPhaseY = true
      }
      withAnimation(.easeInOut(duration: 2.2).repeatForever(autoreverses: true)) {
        billPhaseRotation = true
      }
      withAnimation(.easeInOut(duration: 3.3).repeatForever(autoreverses: true)) {
        trailPhaseX = true
      }
      withAnimation(.easeInOut(duration: 4.3).repeatForever(autoreverses: true)) {
        trailPhaseY = true
      }
      withAnimation(.easeInOut(duration: 2.9).repeatForever(autoreverses: true)) {
        trailPhaseRotation = true
      }
    }
  }

  private func dollarBill(width: CGFloat, opacity: Double) -> some View {
    ZStack {
      RoundedRectangle(cornerRadius: 8)
        .fill(Color.beginnerAccentFill)
      Text("$")
        .font(.system(size: width * 0.58, weight: .bold))
        .foregroundStyle(.white)
    }
    .frame(width: width, height: width * 36 / 64)
    .opacity(opacity)
    .shadow(color: Color.beginnerInk.opacity(0.18), radius: 3, x: 0, y: 2)
  }

  private var billX: CGFloat { reduceMotion ? 0 : (billPhaseX ? 14 : -14) }
  private var billY: CGFloat { reduceMotion ? 0 : (billPhaseY ? 10 : -10) }
  private var billRotation: Double { reduceMotion ? 0 : (billPhaseRotation ? 10 : -10) }
  private var trailX: CGFloat { reduceMotion ? -54 : (trailPhaseX ? -40 : -68) }
  private var trailY: CGFloat { reduceMotion ? 30 : (trailPhaseY ? 40 : 20) }
  private var trailRotation: Double { reduceMotion ? -8 : (trailPhaseRotation ? 8 : -16) }

  private var heroTint: Color {
    if totalCents < 0 { return .beginnerDanger }
    if totalCents == 0, primaryGoal != nil { return .beginnerWarning }
    return .beginnerInk
  }

  /// Neutral over-state: plain math about days left, no alarm copy. The
  /// negative wallet total is the amount spent beyond what was put in.
  private var overCopy: String {
    "You've spent \(masked(-totalCents)) more than your wallets hold. "
      + "That leaves $0 for the next \(daysLeft) day\(daysLeft == 1 ? "" : "s"). "
      + "Add income when it comes in, or adjust spending."
  }

  /// Just the amount (masked when discreet); the over-state math is
  /// appended only when the balance is negative.
  private var heroAccessibilityLabel: String {
    if totalCents < 0 {
      return "\(masked(totalCents)). \(overCopy)"
    }
    return masked(totalCents)
  }

  // MARK: Actions

  private var actionButtons: some View {
    VStack(spacing: 12) {
      // Deterministic square tiles: the GeometryReader knows the row
      // width, so each tile gets an explicit width x width frame.
      // (Aspect-ratio-only sizing followed the content instead.)
      // The reader's own height is pinned by aspect ratio
      // (row width : tile ≈ 2.07 on 375-440pt screens, <1pt error).
      GeometryReader { proxy in
        let tile = (proxy.size.width - 12) / 2
        HStack(spacing: 12) {
          incomeTile(width: tile)
          spendingTile(width: tile)
        }
      }
      .aspectRatio(2.07, contentMode: .fit)
      myGoalsButton
    }
    .frame(maxWidth: .infinity)
  }

  private func incomeTile(width: CGFloat) -> some View {
    Button {
      logKind = .income
      showingLog = true
    } label: {
      VStack(spacing: 12) {
        Image(systemName: "dollarsign.circle.fill")
          .font(.largeTitle)
          .accessibilityHidden(true)
        Text("Add income")
          .font(.headline)
          .multilineTextAlignment(.center)
          .lineLimit(2)
          .minimumScaleFactor(0.5)
      }
      .padding(16)
      .foregroundStyle(.white)
      .frame(width: width, height: width)
      .background(
        RoundedRectangle(cornerRadius: 22)
          .fill(Color.beginnerAccentFill))
      .contentShape(RoundedRectangle(cornerRadius: 22))
    }
    .buttonStyle(.plain)
    .disabled(beginnerWallets.isEmpty)
    .accessibilityLabel("Add income")
    .accessibilityHint("Log money you received")
  }

  private func spendingTile(width: CGFloat) -> some View {
    Button {
      logKind = .spending
      showingLog = true
    } label: {
      VStack(spacing: 12) {
        Image(systemName: "plus.circle.fill")
          .font(.largeTitle)
          .accessibilityHidden(true)
        Text("Log spending")
          .font(.headline)
          .multilineTextAlignment(.center)
          .lineLimit(2)
          .minimumScaleFactor(0.5)
      }
      .padding(16)
      .foregroundStyle(Color.beginnerAccent)
      .frame(width: width, height: width)
      .background(
        RoundedRectangle(cornerRadius: 22)
          .fill(Color.beginnerInset))
      .contentShape(RoundedRectangle(cornerRadius: 22))
    }
    .buttonStyle(.plain)
    .disabled(beginnerWallets.isEmpty)
    .accessibilityLabel("Log spending")
    .accessibilityHint("Log money you spent")
  }

  private var myGoalsButton: some View {
    Button { showingGoals = true } label: {
      HStack(spacing: 10) {
        Image(systemName: "target")
          .font(.title2)
          .accessibilityHidden(true)
        Text("My goals")
          .font(.headline)
      }
      .foregroundStyle(Color.beginnerAccent)
      .frame(maxWidth: .infinity, minHeight: 96)
      .background(
        RoundedRectangle(cornerRadius: 22)
          .fill(Color.beginnerInset))
      .contentShape(RoundedRectangle(cornerRadius: 22))
    }
    .buttonStyle(.plain)
    .accessibilityLabel("My goals")
    .accessibilityHint("See your goals and progress")
  }

  // MARK: Recent (static rows — no edit mode in Beginner)

  private var recentCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 6) {
        Image(systemName: "clock.arrow.circlepath")
          .font(.footnote)
          .foregroundStyle(Color.beginnerMuted)
          .accessibilityHidden(true)
        Text("Recent")
          .font(.title3.bold())
          .accessibilityAddTraits(.isHeader)
      }

      if history.isEmpty {
        Text("No entries yet.")
          .font(.footnote)
          .foregroundStyle(Color.beginnerMuted)
          .fixedSize(horizontal: false, vertical: true)
      } else {
        ForEach(Array(history.enumerated()), id: \.element.id) { index, tx in
          historyRow(tx)
          if index != history.count - 1 {
            Divider().foregroundStyle(Color.beginnerMuted.opacity(0.35))
          }
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding()
    .background(RoundedRectangle(cornerRadius: 12).fill(Color.beginnerCard))
  }

  private func historyRow(_ tx: BudgetTransaction) -> some View {
    let isIncome = BeginnerMath.isIncomeTransaction(
      tx, incomeCategoryIDs: incomeCategoryIDs)
    let payeeText = tx.payee.trimmingCharacters(in: .whitespacesAndNewlines)
    let title = payeeText.isEmpty ? (isIncome ? "Income" : "Spending") : payeeText
    let wallet = walletNickname(for: tx)
    let amount = masked(abs(tx.amountCents))
    let signed = discreet ? amount : "\(isIncome ? "+" : "−")\(amount)"
    let dateText = tx.date.formatted(.dateTime.month(.abbreviated).day())
    let icon = BeginnerEntryIcon.history(payee: title, isIncome: isIncome)
    return HStack(spacing: 8) {
      // Row content (icon, payee, amount) reads as one VoiceOver element;
      // the trash button to its right stays a separate element.
      HStack(spacing: 10) {
        BeginnerIconTile(
          symbol: icon.symbol,
          tint: icon.tinted ? Color.beginnerAccent : Color.beginnerMuted)
        VStack(alignment: .leading, spacing: 1) {
          Text(title)
            .font(.body)
            .foregroundStyle(Color.beginnerInk)
            .lineLimit(2)
          Text("\(wallet) · \(dateText)")
            .font(.caption)
            .foregroundStyle(Color.beginnerMuted)
            .lineLimit(1)
        }
        Spacer()
        Text(signed)
          .font(.subheadline)
          .monospacedDigit()
          .foregroundStyle(Color.beginnerInk)
          .lineLimit(1)
          .fixedSize(horizontal: true, vertical: false)
      }
      .accessibilityElement(children: .combine)
      .accessibilityLabel(
        "\(title), \(isIncome ? "plus" : "minus") \(amount), \(wallet), \(dateText).")
      .accessibilityHint("Delete available.")
      .accessibilityAction(named: "Delete") {
        pendingDelete = tx
      }

      // Visible delete affordance (long-press alone was too hidden):
      // quiet muted trash icon, 44pt target, same confirmation as below.
      Button {
        pendingDelete = tx
      } label: {
        Image(systemName: "trash")
          .font(.body)
          .foregroundStyle(Color.beginnerMuted)
          .frame(width: 44, height: 44)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Delete \(title) entry")
    }
    // Long-press also deletes (same confirmation). A List-based swipe
    // would fight the ScrollView card design.
    .contextMenu {
      Button(role: .destructive) {
        pendingDelete = tx
      } label: {
        Label("Delete", systemImage: "trash")
      }
    }
  }

  // MARK: Goals card

  private var goalsCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        HStack(spacing: 6) {
          Image(systemName: "target")
            .font(.footnote)
            .foregroundStyle(Color.beginnerMuted)
            .accessibilityHidden(true)
          Text("My goals")
            .font(.title3.bold())
            .accessibilityAddTraits(.isHeader)
        }
        Spacer()
        if store.liveFunds.count > 1 {
          Button("See all") { showingGoals = true }
            .font(.footnote.bold())
            .buttonStyle(.plain)
            .frame(minHeight: 44)
            .accessibilityHint("See all your goals")
        }
      }

      if let goal = primaryGoal {
        Button { showingGoals = true } label: {
          VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
              Text(goal.name)
                .font(.headline)
                .foregroundStyle(Color.beginnerInk)
                .lineLimit(2)
              Spacer()
              Text(goalAmountLine(goal))
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(Color.beginnerInk)
            }
            BudgetProgressBar(progress: goal.progress, tint: Color.beginnerAccent)
            if let target = goal.targetCents, target > 0 {
              Text(goal.savedCents >= target
                ? "Target reached"
                : "\(masked(target - max(goal.savedCents, 0))) to go")
                .font(.footnote)
                .foregroundStyle(Color.beginnerMuted)
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(goalAccessibilityLabel(goal))
        .accessibilityHint("Open My goals")
      } else {
        HStack {
          Text("No goal set yet")
            .font(.subheadline)
            .foregroundStyle(Color.beginnerMuted)
          Spacer()
          Button("Add a goal") { showingGoals = true }
            .font(.footnote.bold())
            .buttonStyle(.plain)
            .frame(minHeight: 44)
            .accessibilityHint("Add your first goal")
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding()
    .background(RoundedRectangle(cornerRadius: 12).fill(Color.beginnerCard))
  }

  private func goalAmountLine(_ goal: BeginnerGoalProgress) -> String {
    if let target = goal.targetCents, target > 0 {
      return "\(masked(max(goal.savedCents, 0))) of \(masked(target))"
    }
    return "\(masked(max(goal.savedCents, 0))) saved"
  }

  private func goalAccessibilityLabel(_ goal: BeginnerGoalProgress) -> String {
    let percent = Int((goal.progress * 100).rounded())
    if let target = goal.targetCents, target > 0 {
      let toGo = target - max(goal.savedCents, 0)
      return "\(goal.name), \(masked(max(goal.savedCents, 0))) of \(masked(target)), \(percent) percent. \(toGo > 0 ? "\(masked(toGo)) to go." : "Target reached.")"
    }
    return "\(goal.name), \(masked(max(goal.savedCents, 0))) saved."
  }

  // MARK: Levels card (issue definitions)

  private var levelsCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        HStack(spacing: 6) {
          Image(systemName: "flag.fill")
            .font(.footnote)
            .foregroundStyle(Color.beginnerMuted)
            .accessibilityHidden(true)
          Text("Your level")
            .font(.title3.bold())
            .accessibilityAddTraits(.isHeader)
        }
        Spacer()
        Text("Level \(currentLevel.number) of 4 · \(currentLevel.title)")
          .font(.caption)
          .foregroundStyle(Color.beginnerMuted)
      }

      HStack(spacing: 6) {
        ForEach(levels) { level in
          RoundedRectangle(cornerRadius: 3)
            .fill(level.isUnlocked ? Color.beginnerAccent : Color.beginnerMuted.opacity(0.2))
            .frame(height: 6)
        }
      }
      .accessibilityHidden(true)

      ForEach(levels) { level in
        HStack(spacing: 8) {
          Image(systemName: level.isUnlocked ? "checkmark.circle.fill" : "circle")
            .font(.subheadline)
            .foregroundStyle(level.isUnlocked ? Color.beginnerAccent : Color.beginnerMuted)
            .accessibilityHidden(true)
          Text("Level \(level.number): \(level.title)")
            .font(level.number == currentLevel.number ? .subheadline.bold() : .subheadline)
            .foregroundStyle(level.number == currentLevel.number ? Color.beginnerInk : Color.beginnerMuted)
          Spacer()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
          "Level \(level.number), \(level.title), \(level.isUnlocked ? "done" : "not yet"). \(level.detail).")
      }

      Text(currentLevel.detail)
        .font(.footnote)
        .foregroundStyle(Color.beginnerMuted)
        .fixedSize(horizontal: false, vertical: true)

      if currentLevel.number == 4 && currentLevel.isUnlocked {
        Button("See the full version") { showingGraduate = true }
          .font(.footnote.bold())
          .foregroundStyle(Color.beginnerMuted)
          .buttonStyle(.plain)
          .frame(minHeight: 44)
          .accessibilityHint("Switch to the full version of Dollar Den")
      }

      Divider().foregroundStyle(Color.beginnerMuted.opacity(0.35))

      Text(weeklyRecapLine)
        .font(.footnote)
        .foregroundStyle(Color.beginnerMuted)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityLabel(weeklyRecapLine)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding()
    .background(RoundedRectangle(cornerRadius: 12).fill(Color.beginnerCard))
  }

  private var weeklyRecapLine: String {
    let recap = BeginnerMath.weeklyRecap(
      transactions: store.transactions,
      plannedCents: plannedCents, spentCents: spentCents)
    var line = "This week: \(recap.loggedDays)/7 days logged"
    if plannedCents > 0 {
      if spentCents <= plannedCents {
        line += " · \(masked(recap.underPlanCents)) under plan"
      } else {
        line += " · \(masked(spentCents - plannedCents)) over plan"
      }
    }
    return line
  }

  // MARK: Heatmap

  private var heatDays: [DaySpend] {
    dailySpend(curve: paceCurve(month: store.month, transactions: store.transactions))
  }

  private var heatmapCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        HStack(spacing: 6) {
          Image(systemName: "calendar")
            .font(.footnote)
            .foregroundStyle(Color.beginnerMuted)
            .accessibilityHidden(true)
          Text("Daily rhythm")
            .font(.title3.bold())
            .accessibilityAddTraits(.isHeader)
        }
        Spacer()
        Text("this month")
          .font(.caption)
          .foregroundStyle(Color.beginnerMuted)
      }
      if heatDays.isEmpty || heatDays.allSatisfy({ $0.cents == 0 }) && history.isEmpty {
        Text("No days logged yet.")
          .font(.footnote)
          .foregroundStyle(Color.beginnerMuted)
      } else {
        HeatmapStrip(days: heatDays)
          .accessibilityHidden(true)
        Text(heatmapLegend)
          .font(.caption)
          .monospacedDigit()
          .foregroundStyle(Color.beginnerMuted)
          .accessibilityLabel(heatmapLegend)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding()
    .background(RoundedRectangle(cornerRadius: 12).fill(Color.beginnerCard))
  }

  private var heatmapLegend: String {
    let days = heatDays
    let active = days.filter { $0.cents > 0 }.count
    let total = days.reduce(0) { $0 + $1.cents }
    return "\(active) active day\(active == 1 ? "" : "s") · \(masked(total)) total"
  }

  // MARK: Wallets

  private var walletsCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 6) {
        Image(systemName: "wallet.pass")
          .font(.footnote)
          .foregroundStyle(Color.beginnerMuted)
          .accessibilityHidden(true)
        Text("Wallets")
          .font(.title3.bold())
          .accessibilityAddTraits(.isHeader)
      }

      ForEach(Array(beginnerWallets.enumerated()), id: \.element.id) { index, wallet in
        HStack(spacing: 8) {
          Button {
            defaultWalletIDString = wallet.id.uuidString
            beginnerAnnounce(
              "\(wallet.nickname) is now your default wallet.")
          } label: {
            HStack(spacing: 10) {
              BeginnerIconTile(
                symbol: BeginnerWalletKind.rowSymbol(for: wallet),
                tint: Color.beginnerMuted)
              VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                  Text(wallet.nickname)
                    .font(.subheadline.bold())
                    .foregroundStyle(Color.beginnerInk)
                    .lineLimit(2)
                  if wallet.id == defaultWalletID {
                    Text("Default")
                      .font(.caption2.bold())
                      .padding(.horizontal, 6)
                      .padding(.vertical, 2)
                      .background(
                        RoundedRectangle(cornerRadius: 6)
                          .fill(Color.beginnerInset))
                      .foregroundStyle(Color.beginnerMuted)
                  }
                }
                Text(BeginnerWalletKind.ofAccount(wallet).title)
                  .font(.caption)
                  .foregroundStyle(Color.beginnerMuted)
                  .lineLimit(1)
              }
              Spacer()
              Text(masked(walletBalances[wallet.id] ?? 0))
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(Color.beginnerInk)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.vertical, 4)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .frame(maxWidth: .infinity, alignment: .leading)
          .accessibilityLabel(walletAccessibilityLabel(wallet))
          .accessibilityHint("Use as the default wallet for your next entry")

          if wallet.id != defaultWalletID {
            Button {
              let balance = walletBalances[wallet.id] ?? 0
              walletRemoval = balance == 0 ? .confirm(wallet) : .blocked(wallet)
            } label: {
              Image(systemName: "trash")
                .font(.body)
                .foregroundStyle(Color.beginnerMuted)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(wallet.nickname) wallet")
          }
        }

        if index != beginnerWallets.count - 1 {
          Divider().foregroundStyle(Color.beginnerMuted.opacity(0.35))
        }
      }

      Button { showingAddWallet = true } label: {
        Label("Add a wallet", systemImage: "plus.circle")
          .font(.footnote.bold())
          .foregroundStyle(Color.beginnerAccent)
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.plain)
      .frame(minHeight: 44)
      .accessibilityLabel("Add a wallet")
      .accessibilityHint("Add a second wallet, like cash or another account")
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding()
    .background(RoundedRectangle(cornerRadius: 12).fill(Color.beginnerCard))
  }

  private func walletAccessibilityLabel(_ wallet: Account) -> String {
    let balance = masked(walletBalances[wallet.id] ?? 0)
    let kind = BeginnerWalletKind.ofAccount(wallet).title
    if wallet.id == defaultWalletID {
      return "\(wallet.nickname), \(kind), \(balance). Default wallet."
    }
    return "\(wallet.nickname), \(kind), \(balance). Double tap to make default. Remove available."
  }

  // MARK: Graduate (quiet, bottom only)

  private var graduateSection: some View {
    VStack(alignment: .leading, spacing: 2) {
      Button("Graduate to full version") { showingGraduate = true }
        .font(.footnote.bold())
        .foregroundStyle(Color.beginnerMuted)
        .buttonStyle(.plain)
        .frame(minHeight: 44)
        .accessibilityHint("Switch to budgets, accounts, charts, and sync settings")
      Text("Budgets, accounts, charts, sync.")
        .font(.caption)
        .foregroundStyle(Color.beginnerMuted)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.top, 4)
  }

  // MARK: Toast

  private func toastView(_ toast: BeginnerToast) -> some View {
    HStack(spacing: 12) {
      Text(toast.message)
        .font(.footnote)
        .foregroundStyle(Color.beginnerInk)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
      if toast.canUndo, let txID = toast.transactionID {
        Button("Undo") {
          store.expungeTransaction(id: txID)
          self.toast = BeginnerToast(
            message: "Undone. The entry was removed.",
            transactionID: nil, canUndo: false)
          toastGeneration += 1
          beginnerAnnounce("Undone. The entry was removed.")
        }
        .font(.footnote.bold())
        .foregroundStyle(Color.beginnerAccent)
        .buttonStyle(.plain)
        .frame(minWidth: 44, minHeight: 44)
        .accessibilityLabel("Undo")
        .accessibilityHint("Remove the entry you just logged")
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.beginnerCard)
        .shadow(color: Color.beginnerInk.opacity(0.12), radius: 8, x: 0, y: 2))
    .accessibilityElement(children: .contain)
  }
}

// MARK: - Onboarding (shown when no beginner wallets exist)

private struct BeginnerOnboardingView: View {
  @ObservedObject var store: BudgetStore
  var onGraduate: () -> Void
  var onFinish: () -> Void

  @AppStorage(BeginnerMode.nameKey) private var beginnerName = ""
  @AppStorage(BeginnerMode.defaultWalletIDKey) private var defaultWalletIDString = ""

  @State private var step = 0
  @State private var scenarioChoice: BeginnerOnboardingScenario?
  @State private var nameDraft = ""
  @State private var walletKind: BeginnerWalletKind = .checking
  @State private var walletNicknameDraft = "Checking"
  @State private var startingBalanceText = ""
  @State private var createdNickname = ""
  @State private var createdBalanceCents = 0

  @State private var goalChoice: GoalChoice = .notNow
  @State private var goalAmountText = ""
  @State private var goalCustomName = ""
  @State private var createdGoalName: String?
  @State private var createdGoalTargetCents: Int?
  @State private var goalError: String?

  private enum GoalChoice: String, CaseIterable, Identifiable {
    case emergency, rent, trip, somethingElse, notNow
    var id: String { rawValue }
    var title: String {
      switch self {
      case .emergency: return "Emergency cushion"
      case .rent: return "Rent or bills"
      case .trip: return "A trip"
      case .somethingElse: return "Something else"
      case .notNow: return "Not right now"
      }
    }
  }

  private var startingBalanceCents: Int? {
    let trimmed = startingBalanceText.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return 0 }
    return centsFromDollars(trimmed, signed: true)
  }

  private var goalAmountCents: Int? {
    let trimmed = goalAmountText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    return centsFromDollars(trimmed)
  }

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          // No counter on Q0: the full-version route exits after this
          // question, so "Step 1 of 4" would promise steps it never sees.
          if step != 0 {
            Text("Step \(min(step + 1, 4)) of 4")
              .font(.caption)
              .foregroundStyle(Color.beginnerMuted)
          }

          switch step {
          case 0: scenarioStep
          case 1: nameStep
          case 2: walletStep
          case 3: goalStep
          default: doneStep
          }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .background(Color.beginnerBackground)
      .navigationTitle("Set up Dollar Den")
      .onAppear {
        if nameDraft.isEmpty { nameDraft = beginnerName }
      }
    }
  }

  private var scenarioStep: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Which sounds most like you?")
        .font(.title2.bold())
        .accessibilityAddTraits(.isHeader)
      Text("Pick the closest one — if any part fits, choose it. Same data either way, and you can switch anytime.")
        .font(.footnote)
        .foregroundStyle(Color.beginnerMuted)
        .fixedSize(horizontal: false, vertical: true)

      VStack(spacing: 8) {
        ForEach(BeginnerOnboardingScenario.allCases) { scenario in
          let isSelected = scenario == scenarioChoice
          // Sentence-terminate titles missing final punctuation (row 3)
          // so the folded-in caption reads as its own sentence.
          let labelTitle =
            scenario.title.hasSuffix(".") ? scenario.title : "\(scenario.title)."
          Button {
            scenarioChoice = scenario
            beginnerAnnounce(
              scenario.routesToFullVersion
                ? "Selected. Continuing opens the full version, with budgets, accounts, charts, and sync."
                : "Selected. Continuing starts Beginner — log spending and save toward a goal.")
          } label: {
            HStack(alignment: .top) {
              VStack(alignment: .leading, spacing: 2) {
                Text(scenario.title)
                  .font(.subheadline.bold())
                  .foregroundStyle(Color.beginnerInk)
                  .fixedSize(horizontal: false, vertical: true)
                Text(scenario.caption)
                  .font(.footnote)
                  .foregroundStyle(Color.beginnerMuted)
                  .fixedSize(horizontal: false, vertical: true)
              }
              Spacer()
              // Fixed-width slot: the check appearing must not rewrap text.
              ZStack {
                if isSelected {
                  Image(systemName: "checkmark")
                    .foregroundStyle(Color.beginnerAccent)
                    .accessibilityHidden(true)
                }
              }
              .frame(width: 24, alignment: .trailing)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
            .background(
              RoundedRectangle(cornerRadius: 10)
                .fill(Color.beginnerInset))
            .overlay(
              RoundedRectangle(cornerRadius: 10)
                .stroke(isSelected ? Color.beginnerAccent : Color.clear, lineWidth: 2))
          }
          .buttonStyle(.plain)
          .accessibilityLabel("\(labelTitle) \(scenario.caption)")
          .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        }
      }

      Button {
        continueFromScenario()
      } label: {
        // Size on the label (not after buttonStyle) so the capsule
        // stretches full-width; 38 + style padding ≈ 52pt total.
        Text("Continue")
          .font(.subheadline.bold())
          .frame(maxWidth: .infinity, minHeight: 38)
      }
      .buttonStyle(.borderedProminent)
      .tint(Color.beginnerAccentFill)
      .disabled(scenarioChoice == nil)
      .accessibilityHint(
        scenarioChoice == nil
          ? "Choose an option above to continue"
          : scenarioChoice?.routesToFullVersion == true
            ? "Continue opens the full version, with budgets, accounts, charts, and sync"
            : "Continue in Beginner — log spending and save toward a goal")
      if scenarioChoice == nil {
        Text("Pick one above to continue")
          .font(.footnote)
          .foregroundStyle(Color.beginnerMuted)
      }
    }
  }

  private func continueFromScenario() {
    guard let scenarioChoice else { return }
    if scenarioChoice.routesToFullVersion {
      onGraduate()
    } else {
      step = 1
    }
  }

  private var nameStep: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("What should we call you?")
        .font(.title2.bold())
        .accessibilityAddTraits(.isHeader)
      Text("Only shown here. Change anytime.")
        .font(.footnote)
        .foregroundStyle(Color.beginnerMuted)
      TextField("Your name", text: $nameDraft)
        .textFieldStyle(.roundedBorder)
        .onSubmit { continueFromName() }
        .accessibilityLabel("Your name")
      Button { continueFromName() } label: {
        Text("Continue")
          .font(.subheadline.bold())
          .frame(maxWidth: .infinity, minHeight: 38)
      }
      .buttonStyle(.borderedProminent)
      .tint(Color.beginnerAccentFill)
      .disabled(
        nameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      Button("Skip for now") {
        beginnerName = ""
        nameDraft = ""
        step = 2
      }
      .font(.footnote)
      .foregroundStyle(Color.beginnerMuted)
      .buttonStyle(.plain)
      .frame(minHeight: 44)
      Button("Back") { step = 0 }
        .font(.footnote)
        .foregroundStyle(Color.beginnerMuted)
        .buttonStyle(.plain)
        .frame(minHeight: 44)
    }
  }

  private func continueFromName() {
    let trimmed = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    beginnerName = trimmed
    step = 2
  }

  private var walletStep: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Where's your money?")
        .font(.title2.bold())
        .accessibilityAddTraits(.isHeader)
      Text("Where you spend most. Add more wallets anytime.")
        .font(.footnote)
        .foregroundStyle(Color.beginnerMuted)
        .fixedSize(horizontal: false, vertical: true)

      VStack(spacing: 8) {
        ForEach(BeginnerWalletKind.allCases) { kind in
          Button {
            let previous = walletKind
            walletKind = kind
            if walletNicknameDraft == previous.title || walletNicknameDraft.isEmpty {
              walletNicknameDraft = kind.title
            }
          } label: {
            HStack(spacing: 10) {
              Image(systemName: kind.icon)
                .foregroundStyle(Color.beginnerMuted)
                .accessibilityHidden(true)
              Text(kind.title)
                .font(.subheadline.bold())
                .foregroundStyle(Color.beginnerInk)
              Spacer()
              if kind == walletKind {
                Image(systemName: "checkmark")
                  .foregroundStyle(Color.beginnerAccent)
                  .accessibilityHidden(true)
              }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
            .background(
              RoundedRectangle(cornerRadius: 10)
                .fill(Color.beginnerInset))
          }
          .buttonStyle(.plain)
          .accessibilityLabel(kind.title)
          .accessibilityAddTraits(kind == walletKind ? [.isButton, .isSelected] : .isButton)
          .accessibilityHint(kind == walletKind ? "Selected" : "Select \(kind.title)")
        }
      }

      Text("Name this wallet")
        .font(.subheadline.bold())
      TextField(walletKind.title, text: $walletNicknameDraft)
        .textFieldStyle(.roundedBorder)
        .accessibilityLabel("Name this wallet")

      Text("Starting balance")
        .font(.subheadline.bold())
      TextField("$0", text: $startingBalanceText)
        .keyboardTypeCompatDecimal()
        .textFieldStyle(.roundedBorder)
        .monospacedDigit()
        .accessibilityLabel("Starting balance")
      Text("$0 is fine — adjust anytime.")
        .font(.caption)
        .foregroundStyle(Color.beginnerMuted)
      if startingBalanceCents == nil {
        Text("That amount didn't parse — try like 125.50.")
          .font(.footnote)
          .foregroundStyle(Color.beginnerWarning)
      }

      Button { createWalletAndContinue() } label: {
        Text("Continue")
          .font(.subheadline.bold())
          .frame(maxWidth: .infinity, minHeight: 38)
      }
      .buttonStyle(.borderedProminent)
      .tint(Color.beginnerAccentFill)
      .disabled(startingBalanceCents == nil)
      Button("Skip for now") { createDefaultWalletAndContinue() }
        .font(.footnote)
        .foregroundStyle(Color.beginnerMuted)
        .buttonStyle(.plain)
        .frame(minHeight: 44)
      Button("Back") { step = 1 }
        .font(.footnote)
        .foregroundStyle(Color.beginnerMuted)
        .buttonStyle(.plain)
        .frame(minHeight: 44)
    }
  }

  private func createWallet(kind: BeginnerWalletKind, nicknameRaw: String, balance: Int) -> UUID? {
    // Back-navigation / stale onboarding state must never mint a second
    // wallet behind the user's back: reuse the first open beginner wallet.
    if let existing = store.openAccounts.first(where: {
      $0.kind == .banking || $0.kind == .cash
    }) {
      createdNickname = existing.nickname
      createdBalanceCents = store.currentBalance(accountID: existing.id) ?? existing.startingBalance
      defaultWalletIDString = existing.id.uuidString
      return existing.id
    }
    let nickname = nicknameRaw.trimmingCharacters(in: .whitespacesAndNewlines)
    let resolved = nickname.isEmpty ? kind.title : nickname
    guard let id = store.addAccount(
      kind: kind.accountKind, subtype: kind.subtype,
      nickname: resolved, startingBalance: balance)
    else { return nil }
    createdNickname = resolved
    createdBalanceCents = balance
    defaultWalletIDString = id.uuidString
    return id
  }

  private func createWalletAndContinue() {
    guard let balance = startingBalanceCents else { return }
    guard createWallet(
      kind: walletKind, nicknameRaw: walletNicknameDraft, balance: balance) != nil
    else { return }
    step = 3
  }

  private func createDefaultWalletAndContinue() {
    _ = createWallet(kind: .cash, nicknameRaw: "Cash", balance: 0)
    step = 3
  }

  private var goalStep: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Is there something you're saving for?")
        .font(.title2.bold())
        .accessibilityAddTraits(.isHeader)
      Text("Optional. Add one later anytime.")
        .font(.footnote)
        .foregroundStyle(Color.beginnerMuted)
        .fixedSize(horizontal: false, vertical: true)

      VStack(spacing: 8) {
        ForEach(GoalChoice.allCases) { choice in
          Button { goalChoice = choice } label: {
            HStack {
              Text(choice.title)
                .font(.subheadline.bold())
                .foregroundStyle(
                  choice == .notNow ? Color.beginnerMuted : Color.beginnerInk)
              Spacer()
              if choice == goalChoice {
                Image(systemName: "checkmark")
                  .foregroundStyle(Color.beginnerAccent)
                  .accessibilityHidden(true)
              }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
            .background(
              RoundedRectangle(cornerRadius: 10)
                .fill(Color.beginnerInset))
          }
          .buttonStyle(.plain)
          .accessibilityLabel(choice.title)
          .accessibilityAddTraits(choice == goalChoice ? [.isButton, .isSelected] : .isButton)
          .accessibilityHint(choice == goalChoice ? "Selected" : "Select \(choice.title)")
        }
      }

      if goalChoice != .notNow {
        if goalChoice == .somethingElse {
          Text("Name your goal")
            .font(.subheadline.bold())
          TextField("e.g. Bike", text: $goalCustomName)
            .textFieldStyle(.roundedBorder)
            .accessibilityLabel("Name your goal")
        }
        Text("Goal amount")
          .font(.subheadline.bold())
        TextField("$500", text: $goalAmountText)
          .keyboardTypeCompatDecimal()
          .textFieldStyle(.roundedBorder)
          .monospacedDigit()
          .accessibilityLabel("Goal amount")
        if goalAmountCents == nil || (goalAmountCents ?? 0) <= 0 {
          Text("Add $1 or more, or skip.")
            .font(.footnote)
            .foregroundStyle(Color.beginnerMuted)
            .fixedSize(horizontal: false, vertical: true)
        }
      }

      if let goalError {
        Text(goalError)
          .font(.footnote)
          .foregroundStyle(Color.beginnerWarning)
          .fixedSize(horizontal: false, vertical: true)
      }

      Button {
        finishGoalStep()
      } label: {
        Text(canCreateGoal ? "Create my goal" : "Skip for now")
          .font(.subheadline.bold())
          .frame(maxWidth: .infinity, minHeight: 38)
      }
      .buttonStyle(.borderedProminent)
      .tint(Color.beginnerAccentFill)

      Button("Back") { step = 2 }
        .font(.footnote)
        .foregroundStyle(Color.beginnerMuted)
        .buttonStyle(.plain)
        .frame(minHeight: 44)
    }
  }

  private var canCreateGoal: Bool {
    guard goalChoice != .notNow, let cents = goalAmountCents, cents > 0 else {
      return false
    }
    if goalChoice == .somethingElse {
      return !goalCustomName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    return true
  }

  private func finishGoalStep() {
    if canCreateGoal, let cents = goalAmountCents {
      let name: String
      switch goalChoice {
      case .emergency: name = "Emergency cushion"
      case .rent: name = "Rent or bills"
      case .trip: name = "A trip"
      case .somethingElse:
        name = goalCustomName.trimmingCharacters(in: .whitespacesAndNewlines)
      case .notNow: name = ""
      }
      guard beginnerCreateGoal(
        store: store, name: name, targetCents: cents)
      else {
        goalError = "That didn't save. Try again, or skip for now."
        return
      }
      createdGoalName = name
      createdGoalTargetCents = cents
    }
    step = 4
  }

  private var doneStep: some View {
    VStack(alignment: .leading, spacing: 12) {
      let trimmed = beginnerName.trimmingCharacters(in: .whitespacesAndNewlines)
      Text(trimmed.isEmpty ? "You're set." : "You're set, \(trimmed).")
        .font(.title2.bold())
        .accessibilityAddTraits(.isHeader)
      VStack(alignment: .leading, spacing: 4) {
        if !createdNickname.isEmpty {
          Text("Wallet: \(createdNickname) · \(Money.string(cents: createdBalanceCents))")
        }
        if let goalName = createdGoalName, let target = createdGoalTargetCents {
          Text("Goal: \(goalName) · \(Money.string(cents: target))")
        }
        Text("Log income and spending from Home — that's it.")
      }
      .font(.footnote)
      .foregroundStyle(Color.beginnerMuted)
      .fixedSize(horizontal: false, vertical: true)

      Button { onFinish() } label: {
        Text("Open my home")
          .font(.subheadline.bold())
          .frame(maxWidth: .infinity, minHeight: 38)
      }
      .buttonStyle(.borderedProminent)
      .tint(Color.beginnerAccentFill)
    }
  }
}

// MARK: - Quick log (wallet -> amount + reason -> confirm)

private struct BeginnerQuickLogSheet: View {
  @ObservedObject var store: BudgetStore
  var kind: BeginnerLogKind
  var wallets: [Account]
  var initialWalletID: UUID?
  var onLogged: (UUID, String) -> Void

  @Environment(\.dismiss) private var dismiss
  @ScaledMetric private var amountSize: CGFloat = 44

  private enum Step { case entry, confirm }

  @State private var step: Step = .entry
  @State private var walletID: UUID?
  @State private var amountText = ""
  @State private var selectedChip: String?
  @State private var noteText = ""
  @State private var saveError: String?
  @State private var seeded = false

  private var amountCents: Int? {
    guard let cents = centsFromDollars(amountText) else { return nil }
    return cents > 0 ? cents : nil
  }

  private var trimmedNote: String {
    noteText.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var resolvedPayee: String {
    if !trimmedNote.isEmpty { return trimmedNote }
    if let chip = selectedChip { return chip }
    return kind == .income ? "Income" : "Spending"
  }

  private var resolvedWallet: Account? {
    guard let walletID else { return nil }
    return wallets.first(where: { $0.id == walletID })
  }

  private var canReview: Bool {
    amountCents != nil && resolvedWallet != nil
  }

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          switch step {
          case .entry: entryStep
          case .confirm: confirmStep
          }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .background(Color.beginnerBackground)
      .navigationTitle(kind.title)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
            .frame(minHeight: 44)
        }
      }
      .onAppear {
        if !seeded {
          seeded = true
          walletID = initialWalletID ?? wallets.first?.id
        }
      }
    }
    .denFullCard()
  }

  private var entryStep: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text(kind.typeLabel)
        .font(.caption.bold())
        .foregroundStyle(Color.beginnerMuted)
        .accessibilityAddTraits(.isHeader)

      // Wallet picker
      Text("Wallet")
        .font(.subheadline.bold())
        .accessibilityAddTraits(.isHeader)
      VStack(spacing: 8) {
        ForEach(wallets) { wallet in
          Button { walletID = wallet.id } label: {
            HStack {
              Text(wallet.nickname)
                .font(.subheadline.bold())
                .foregroundStyle(Color.beginnerInk)
                .lineLimit(2)
              Spacer()
              Text(Money.string(cents: store.currentBalance(accountID: wallet.id) ?? 0))
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(Color.beginnerMuted)
              if wallet.id == walletID {
                Image(systemName: "checkmark")
                  .foregroundStyle(Color.beginnerAccent)
                  .accessibilityHidden(true)
              }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
            .background(
              RoundedRectangle(cornerRadius: 10)
                .fill(Color.beginnerInset))
          }
          .buttonStyle(.plain)
          .accessibilityLabel(
            "\(wallet.nickname), \(Money.string(cents: store.currentBalance(accountID: wallet.id) ?? 0))")
          .accessibilityAddTraits(
            wallet.id == walletID ? [.isButton, .isSelected] : .isButton)
          .accessibilityHint(wallet.id == walletID ? "Selected" : "Select \(wallet.nickname)")
        }
      }

      // Amount (decimal-pad field; QuickAmountKeypad is private to EntrySheets)
      Text("Amount")
        .font(.subheadline.bold())
        .accessibilityAddTraits(.isHeader)
      TextField("$0.00", text: $amountText)
        .keyboardTypeCompatDecimal()
        .font(.system(size: amountSize, weight: .bold, design: .rounded))
        .monospacedDigit()
        .minimumScaleFactor(0.5)
        .lineLimit(1)
        .multilineTextAlignment(.center)
        .accessibilityLabel("Amount")
      if amountCents == nil {
        Text("Enter an amount first.")
          .font(.footnote)
          .foregroundStyle(Color.beginnerMuted)
      }

      // Reason chips
      Text(kind.reasonPrompt)
        .font(.subheadline.bold())
        .accessibilityAddTraits(.isHeader)
      LazyVGrid(
        columns: [GridItem(.adaptive(minimum: 110), spacing: 8)],
        alignment: .leading, spacing: 8
      ) {
        ForEach(kind.chips, id: \.self) { chip in
          chipButton(chip)
        }
      }

      Text(kind == .income ? "Note (optional)" : "Add a note (optional)")
        .font(.subheadline.bold())
      TextField(kind.notePlaceholder, text: $noteText)
        .textFieldStyle(.roundedBorder)
        .accessibilityLabel(kind == .income ? "Note, optional" : "Add a note, optional")

      Button { step = .confirm } label: {
        Text("Review")
          .padding(.vertical, 14)
          .padding(.horizontal, 24)
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.borderedProminent)
        .tint(Color.beginnerAccentFill)
        .font(.title3.bold())
        .frame(maxWidth: .infinity)
        .frame(minHeight: 80)
        .disabled(!canReview)
        .accessibilityHint(canReview ? "Review this entry before adding it" : "Enter an amount first")
    }
  }

  private func chipButton(_ chip: String) -> some View {
    let selected = selectedChip == chip
    return Button {
      selectedChip = selected ? nil : chip
    } label: {
      HStack(spacing: 6) {
        if let chipSymbol = BeginnerEntryIcon.chip(chip, kind: kind) {
          Image(systemName: chipSymbol)
            .font(.caption.bold())
            .accessibilityHidden(true)
        }
        if selected {
          Image(systemName: "checkmark")
            .font(.caption.bold())
            .accessibilityHidden(true)
        }
        Text(chip)
          .font(.subheadline.bold())
          .lineLimit(2)
      }
      .foregroundStyle(selected ? Color.beginnerAccent : Color.beginnerInk)
      .padding(.horizontal, 12)
      .frame(minHeight: 52)
      .frame(maxWidth: .infinity)
      .background(
        RoundedRectangle(cornerRadius: 10)
          .fill(Color.beginnerInset))
      .overlay(
        RoundedRectangle(cornerRadius: 10)
          .stroke(selected ? Color.beginnerAccent : Color.clear, lineWidth: 2))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(chip)
    .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    .accessibilityHint(selected ? "Selected" : "Select \(chip)")
  }

  private var confirmStep: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text("Check this looks right")
        .font(.title2.bold())
        .accessibilityAddTraits(.isHeader)

      VStack(alignment: .leading, spacing: 10) {
        confirmRow("Type", kind.typeLabel)
        confirmRow(
          "Amount",
          "\(kind == .income ? "+" : "−")\(Money.string(cents: amountCents ?? 0))")
        confirmRow("Wallet", resolvedWallet?.nickname ?? "—")
        confirmRow("Reason", resolvedPayee)
        confirmRow("Date", "Today")
      }
      .accessibilityElement(children: .combine)
      .accessibilityLabel(
        "Check this looks right. \(kind.typeLabel), \(Money.string(cents: amountCents ?? 0)), \(resolvedWallet?.nickname ?? ""), \(resolvedPayee), today.")

      if let saveError {
        Text(saveError)
          .font(.footnote)
          .foregroundStyle(Color.beginnerWarning)
          .fixedSize(horizontal: false, vertical: true)
      }

      Button { save() } label: {
        Text("Yes, add it")
          .padding(.vertical, 16)
          .padding(.horizontal, 24)
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.borderedProminent)
        .tint(Color.beginnerAccentFill)
        .font(.title3.bold())
        .frame(maxWidth: .infinity)
        .frame(minHeight: 88)
        .disabled(amountCents == nil || resolvedWallet == nil)

      Button("Back") { step = .entry }
        .font(.headline)
        .foregroundStyle(Color.beginnerMuted)
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .frame(minHeight: 56)
    }
  }

  private func confirmRow(_ label: String, _ value: String) -> some View {
    HStack(alignment: .firstTextBaseline) {
      Text(label)
        .font(.subheadline)
        .foregroundStyle(Color.beginnerMuted)
      Spacer()
      Text(value)
        .font(.subheadline)
        .monospacedDigit()
        .foregroundStyle(Color.beginnerInk)
        .lineLimit(2)
    }
  }

  private func save() {
    guard let cents = amountCents, let wallet = resolvedWallet else { return }
    saveError = nil

    let categoryID: UUID?
    switch kind {
    case .income:
      // Income-chip save: find-or-create the income category for the chip.
      // The free-text note is the payee, never a category name (no
      // unbounded note-named categories); unchipped income lands in Paycheck.
      let categoryName = selectedChip ?? "Paycheck" 
      categoryID = store.ensureIncomeCategory(named: categoryName)
      guard categoryID != nil else {
        saveError = "That didn't save. Check the amount and try again."
        return
      }
    case .spending:
      categoryID = nil
    }

    let tx = BudgetTransaction(
      date: Date(), payee: resolvedPayee, categoryID: categoryID,
      amountCents: cents, cleared: true, accountID: wallet.id)
    store.addTransaction(tx, fillCategoryFromPayee: false)
    guard store.transactions.contains(where: { $0.id == tx.id }) else {
      saveError = "That didn't save. Check the amount and try again."
      return
    }

    let sign = kind == .income ? "+" : "−"
    let savedPayee = store.transactions.first(where: { $0.id == tx.id })?.payee ?? resolvedPayee
    let message =
      "Logged \(sign) \(Money.string(cents: cents)) · \(savedPayee) · \(wallet.nickname)"
    onLogged(tx.id, message)
    dismiss()
  }
}

// MARK: - Goals sheet

private struct BeginnerGoalsSheet: View {
  @ObservedObject var store: BudgetStore
  @AppStorage("dd.discreetAmounts") private var discreet = false
  @Environment(\.dismiss) private var dismiss

  @State private var nameText = ""
  @State private var targetText = ""
  @State private var errorText: String?

  private func masked(_ cents: Int) -> String {
    discreet ? "•••" : Money.string(cents: cents)
  }

  private var targetCents: Int? {
    let trimmed = targetText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    return centsFromDollars(trimmed)
  }

  private var canAdd: Bool {
    !nameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && (targetCents ?? 0) > 0
  }

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          if store.liveFunds.isEmpty {
            Text("No goal yet. Add one below.")
              .font(.footnote)
              .foregroundStyle(Color.beginnerMuted)
              .fixedSize(horizontal: false, vertical: true)
          } else {
            ForEach(Array(store.liveFunds.enumerated()), id: \.offset) { _, fund in
              goalRow(fund)
            }
          }

          Divider().foregroundStyle(Color.beginnerMuted.opacity(0.35))

          Text("Add a goal")
            .font(.headline)
            .accessibilityAddTraits(.isHeader)

          Text("Name")
            .font(.subheadline.bold())
          TextField("e.g. Emergency cushion", text: $nameText)
            .foregroundStyle(Color.beginnerInk)
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .frame(minHeight: 56)
            .background(
              RoundedRectangle(cornerRadius: 12)
                .fill(Color.beginnerInset))
            .accessibilityLabel("Goal name")

          Text("Goal amount")
            .font(.subheadline.bold())
          TextField("$500", text: $targetText)
            .keyboardTypeCompatDecimal()
            .monospacedDigit()
            .foregroundStyle(Color.beginnerInk)
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .frame(minHeight: 56)
            .background(
              RoundedRectangle(cornerRadius: 12)
                .fill(Color.beginnerInset))
            .accessibilityLabel("Goal amount")

          if let errorText {
            Text(errorText)
              .font(.footnote)
              .foregroundStyle(Color.beginnerWarning)
              .fixedSize(horizontal: false, vertical: true)
          }

          Button { addGoal() } label: {
            Text("Add goal")
              .padding(.vertical, 16)
              .padding(.horizontal, 24)
              .frame(maxWidth: .infinity)
          }
          .buttonStyle(.borderedProminent)
            .tint(Color.beginnerAccentFill)
            .font(.title3.bold())
            .frame(maxWidth: .infinity)
            .frame(minHeight: 80)
            .disabled(!canAdd)
            .accessibilityHint(canAdd ? "Add this goal" : "Add a name and a goal amount first")
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .background(Color.beginnerBackground)
      .navigationTitle("My goals")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Done") { dismiss() }
            .frame(minHeight: 44)
        }
      }
    }
    .denFullCard()
  }

  private func goalRow(_ fund: (category: BudgetCategory, state: FundState)) -> some View {
    let saved = max(store.fundBalance(categoryID: fund.category.id) ?? fund.category.remaining, 0)
    let target = fund.state.targetAmount
    let progress = BeginnerMath.goalProgress(savedCents: saved, targetCents: target)
    let percent = Int((progress * 100).rounded())
    return VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .firstTextBaseline) {
        Text(fund.category.name)
          .font(.headline)
          .lineLimit(2)
        Spacer()
        Text(target.map { "\(masked(saved)) of \(masked($0))" } ?? "\(masked(saved)) saved")
          .font(.subheadline)
          .monospacedDigit()
      }
      BudgetProgressBar(progress: progress, tint: Color.beginnerAccent)
      if let target, target > 0 {
        Text(saved >= target ? "Target reached" : "\(masked(target - saved)) to go")
          .font(.footnote)
          .foregroundStyle(Color.beginnerMuted)
      }
    }
    .padding()
    .background(RoundedRectangle(cornerRadius: 12).fill(Color.beginnerCard))
    .accessibilityElement(children: .combine)
    .accessibilityLabel(
      target.map {
        "\(fund.category.name), \(masked(saved)) of \(masked($0)), \(percent) percent."
      } ?? "\(fund.category.name), \(masked(saved)) saved.")
  }

  private func addGoal() {
    guard let target = targetCents, target > 0 else { return }
    let name = nameText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard beginnerCreateGoal(store: store, name: name, targetCents: target)
    else {
      errorText = "That didn't save. Check the name and amounts and try again."
      return
    }
    errorText = nil
    nameText = ""
    targetText = ""
    beginnerAnnounce("\(name) goal added, \(Money.string(cents: target)).")
  }
}

// MARK: - Add wallet sheet

private struct BeginnerAddWalletSheet: View {
  @ObservedObject var store: BudgetStore
  var onAdded: (UUID) -> Void

  @Environment(\.dismiss) private var dismiss
  @State private var kind: BeginnerWalletKind = .checking
  @State private var nicknameText = "Checking"
  @State private var balanceText = ""
  @State private var errorText: String?

  private var balanceCents: Int? {
    let trimmed = balanceText.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return 0 }
    return centsFromDollars(trimmed, signed: true)
  }

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          Text("Add a wallet")
            .font(.title2.bold())
            .accessibilityAddTraits(.isHeader)
          Text("Cash, or money at a bank.")
            .font(.footnote)
            .foregroundStyle(Color.beginnerMuted)
            .fixedSize(horizontal: false, vertical: true)

          VStack(spacing: 8) {
            ForEach(BeginnerWalletKind.allCases) { option in
              Button {
                let previous = kind
                kind = option
                if nicknameText == previous.title || nicknameText.isEmpty {
                  nicknameText = option.title
                }
              } label: {
                HStack(spacing: 10) {
                  Image(systemName: option.icon)
                    .foregroundStyle(Color.beginnerMuted)
                    .accessibilityHidden(true)
                  Text(option.title)
                    .font(.subheadline.bold())
                    .foregroundStyle(Color.beginnerInk)
                  Spacer()
                  if option == kind {
                    Image(systemName: "checkmark")
                      .foregroundStyle(Color.beginnerAccent)
                      .accessibilityHidden(true)
                  }
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 48)
                .contentShape(Rectangle())
                .background(
                  RoundedRectangle(cornerRadius: 10)
                    .fill(Color.beginnerInset))
              }
              .buttonStyle(.plain)
              .accessibilityLabel(option.title)
              .accessibilityAddTraits(option == kind ? [.isButton, .isSelected] : .isButton)
              .accessibilityHint(option == kind ? "Selected" : "Select \(option.title)")
            }
          }

          Text("Name this wallet")
            .font(.subheadline.bold())
          TextField(kind.title, text: $nicknameText)
            .textFieldStyle(.roundedBorder)
            .accessibilityLabel("Name this wallet")

          Text("Starting balance")
            .font(.subheadline.bold())
          TextField("$0", text: $balanceText)
            .keyboardTypeCompatDecimal()
            .textFieldStyle(.roundedBorder)
            .monospacedDigit()
            .accessibilityLabel("Starting balance")
          Text("$0 is fine — adjust anytime.")
            .font(.caption)
            .foregroundStyle(Color.beginnerMuted)
          if balanceCents == nil {
            Text("That amount didn't parse — try like 125.50.")
              .font(.footnote)
              .foregroundStyle(Color.beginnerWarning)
          }
          if let errorText {
            Text(errorText)
              .font(.footnote)
              .foregroundStyle(Color.beginnerWarning)
              .fixedSize(horizontal: false, vertical: true)
          }

          Button { addWallet() } label: {
            Text("Add wallet")
              .font(.subheadline.bold())
              .frame(maxWidth: .infinity, minHeight: 38)
          }
          .buttonStyle(.borderedProminent)
          .tint(Color.beginnerAccentFill)
          .disabled(balanceCents == nil)

          Button("Cancel") { dismiss() }
            .font(.footnote)
            .foregroundStyle(Color.beginnerMuted)
            .buttonStyle(.plain)
            .frame(minHeight: 44)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .background(Color.beginnerBackground)
      .navigationTitle("Add a wallet")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
            .frame(minHeight: 44)
        }
      }
    }
    .denFullCard()
  }

  private func addWallet() {
    guard let balance = balanceCents else { return }
    let trimmed = nicknameText.trimmingCharacters(in: .whitespacesAndNewlines)
    let nickname = trimmed.isEmpty ? kind.title : trimmed
    guard let id = store.addAccount(
      kind: kind.accountKind, subtype: kind.subtype,
      nickname: nickname, startingBalance: balance)
    else {
      errorText = "That wallet didn't save. Check the name and try again."
      return
    }
    onAdded(id)
    dismiss()
  }
}

// MARK: - Graduate confirm

private struct BeginnerGraduateSheet: View {
  var onConfirm: () -> Void
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          Text("Switch to full Dollar Den?")
            .font(.title2.bold())
            .accessibilityAddTraits(.isHeader)
          Text("You'll get budgets, accounts, charts, and sync. Your data comes with you — nothing is deleted.")
            .font(.footnote)
            .foregroundStyle(Color.beginnerMuted)
            .fixedSize(horizontal: false, vertical: true)

          Button {
            dismiss()
            onConfirm()
          } label: {
            Text("Switch to full version")
              .font(.subheadline.bold())
              .frame(maxWidth: .infinity, minHeight: 38)
          }
          .buttonStyle(.borderedProminent)
          .tint(Color.beginnerAccentFill)

          Button("Stay in Beginner") { dismiss() }
            .font(.subheadline.bold())
            .foregroundStyle(Color.beginnerMuted)
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity)
            .frame(minHeight: 52)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .background(Color.beginnerBackground)
      .navigationTitle("Full version")
    }
    .denFullCard()
  }
}

// MARK: - Decimal pad (iOS) / plain field (other platforms)

private extension View {
  /// `decimalKeyboard()` lives in `MonthlyPlanView.swift`; this wrapper keeps
  /// the beginner sheets readable while staying a no-op off iOS.
  @ViewBuilder
  func keyboardTypeCompatDecimal() -> some View {
    self.decimalKeyboard()
  }
}
