import Foundation
import SwiftUI

// MARK: - Transaction entry sheets (plan 12 §2)
//
// One sheet for add + edit: type toggle (spending / income / transfer),
// amount, clamped date, payee autocomplete, last-used account default,
// budget-item picker (single, or multi-row split editor with remaining
// guidance + sum guard), transfer account pair, check field, notes, cleared
// toggle, and validation-first Save with inline errors (never a blocking
// alert; disabled Save explains itself via the first invalid caption).

/// Entry kind. Income arrives as positive amounts in income-group
/// categories (plan 05 semantics); transfers are account-pair moves that
/// never count as spending.
public enum EntryType: String, CaseIterable {
  case spending, income, transfer
}

/// One split row draft: a budget item + a dollars string. Pure for testing.
public struct SplitDraft: Equatable, Identifiable {
  public var id: UUID
  public var categoryID: UUID?
  public var amountText: String

  public init(id: UUID = UUID(), categoryID: UUID? = nil, amountText: String = "") {
    self.id = id
    self.categoryID = categoryID
    self.amountText = amountText
  }
}

/// Sum of valid split rows (invalid rows count 0 so the guard message shows
/// the gap honestly).
public func splitRowsTotal(_ rows: [SplitDraft]) -> Int {
  rows.reduce(0) { $0 + (centsFromDollars($1.amountText) ?? 0) }
}

/// First validation failure for the entry, or nil when savable. Pure —
/// covered by `TransactionEntryTests`.
public func entryValidation(
  type: EntryType,
  payee: String,
  amountCents: Int?,
  categoryID: UUID?,
  isIncomeCategory: Bool,
  transferFrom: UUID?,
  transferTo: UUID?,
  useSplits: Bool,
  splitRows: [SplitDraft]
) -> String? {
  if payee.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
    return "Enter a name."
  }
  guard let amountCents, amountCents > 0 else {
    return "Enter an amount greater than zero."
  }
  switch type {
  case .transfer:
    if transferFrom == nil || transferTo == nil {
      return "Choose both accounts."
    }
    if transferFrom == transferTo {
      return "Pick two different accounts."
    }
    return nil
  case .income:
    guard categoryID != nil else { return "Choose an income category." }
    if !isIncomeCategory { return "Income needs an income-group category." }
    return nil
  case .spending:
    if useSplits {
      if splitRows.count > 20 { return "Splits cap at 20 rows." }
      for row in splitRows {
        if row.categoryID == nil { return "Each split needs a budget item." }
        guard let cents = centsFromDollars(row.amountText), cents > 0 else {
          return "Each split needs an amount greater than zero."
        }
      }
      let total = splitRowsTotal(splitRows)
      if total != amountCents {
        return "Splits total \(Money.string(cents: total)) — needs \(Money.string(cents: amountCents))."
      }
      return nil
    }
    guard categoryID != nil else { return "Choose a budget item." }
    return nil
  }
}

/// Sign contract for the edit sheet (plan 02 §5 P0-1): the amount field
/// always edits the MAGNITUDE (unsigned, so `entryValidation` stays a pure
/// magnitude check), and save re-applies the stored sign. Imported income
/// rides as negative ordinary rows; manual income rides as positive rows in
/// an income-group category — preserving the stored sign round-trips both
/// without flipping -$2600 to +$2600 on a payee rename. Transfers keep
/// their own magnitude-only rule (see `save`, pair atomicity preserved).
public func preservedSignAmount(magnitudeCents: Int, originalAmountCents: Int) -> Int {
  originalAmountCents < 0 ? -magnitudeCents : magnitudeCents
}

/// Split children for the same contract: magnitudes from the rows take the
/// stored parent's sign, so a negative (income) parent keeps non-positive
/// children and passes `validatedSplits`. Pure for testing.
public func preservedSignSplits(_ rows: [SplitDraft], originalAmountCents: Int) -> [TransactionSplit] {
  let sign = originalAmountCents < 0 ? -1 : 1
  return rows.map { row in
    TransactionSplit(
      categoryID: row.categoryID,
      amountCents: sign * abs(centsFromDollars(row.amountText) ?? 0))
  }
}

/// Whether a category id lives in an income group. Pure for testing.
public func isIncomeCategoryID(_ id: UUID?, in month: BudgetMonth) -> Bool {
  guard let id else { return false }
  return month.groups.contains(where: { group in
    CategoryGroup.isIncomeGroupName(group.name)
      && group.categories.contains(where: { $0.id == id })
  })
}

/// Fixed transfer endpoints for the edit sheet (plan 12 review P1-2):
/// direction derives from the canonical signed pair — the positive leg
/// leaves the source account, the negative leg arrives into its own account.
/// Nil unless this is a transfer leg with both sides resolvable — the sheet
/// falls back to the live pickers (add flow) when nil. Covered by
/// `TransactionEntryTests`.
@MainActor
public func transferEditEndpoints(
  for tx: BudgetTransaction, in store: BudgetStore
) -> (from: String, to: String)? {
  guard tx.transferID != nil, let ownID = tx.accountID,
    let partnerID = tx.transferAccountID,
    let own = store.account(id: ownID)?.nickname,
    let partner = store.account(id: partnerID)?.nickname
  else { return nil }
  // Incoming leg (negative amount): money arrives from the partner account
  // into this leg's own account — reading it as own → partner would show the
  // direction backwards.
  if tx.amountCents < 0 { return (partner, own) }
  return (own, partner)
}

/// Add-or-edit sheet. Edit mode takes the stored row (transfer legs lock
/// type/accounts/category; splits stay editable with the sum guard).
/// `onGoAccounts` jumps to the Accounts tab (the presenter dismisses this
/// sheet first); it backs the no-accounts CTA in the account pickers.
public struct TransactionEntrySheet: View {
  @ObservedObject var store: BudgetStore
  public var existing: BudgetTransaction?
  public var onGoAccounts: (() -> Void)?
  @Environment(\.dismiss) private var dismiss

  @State private var type: EntryType = .spending
  @State private var typeLocked = false
  @State private var payee = ""
  @State private var payeeID: UUID?
  @State private var amount = ""
  @State private var categoryID: UUID?
  @State private var useSplits = false
  @State private var splitRows: [SplitDraft] = []
  @State private var splitFullScreen = false
  @State private var accountID: UUID?
  @State private var toAccountID: UUID?
  @State private var date = Date()
  @State private var note = ""
  @State private var checkNumber = ""
  @State private var cleared = false

  public init(
    store: BudgetStore, existing: BudgetTransaction? = nil,
    onGoAccounts: (() -> Void)? = nil
  ) {
    self.store = store
    self.existing = existing
    self.onGoAccounts = onGoAccounts
  }

  private var isEdit: Bool { existing != nil }

  private var expenseCategories: [(group: String, category: BudgetCategory)] {
    store.month.groups.filter { !CategoryGroup.isIncomeGroupName($0.name) }.flatMap { group in
      group.categories.map { (group: group.name, category: $0) }
    }
  }

  private var incomeCategories: [BudgetCategory] {
    store.month.groups.filter { CategoryGroup.isIncomeGroupName($0.name) }.flatMap(\.categories)
  }

  private var amountCents: Int? {
    guard let cents = centsFromDollars(amount), cents > 0 else { return nil }
    return cents
  }

  private var monthRange: ClosedRange<Date>? {
    let parts = store.month.monthKey.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 2 else { return nil }
    var comps = DateComponents()
    comps.year = parts[0]
    comps.month = parts[1]
    comps.day = 1
    let calendar = Calendar.current
    guard let start = calendar.date(from: comps),
      let next = calendar.date(byAdding: .month, value: 1, to: start)
    else { return nil }
    return start...(next.addingTimeInterval(-1))
  }

  private var firstError: String? {
    entryValidation(
      type: type,
      payee: payee,
      amountCents: amountCents,
      categoryID: categoryID,
      isIncomeCategory: isIncomeCategoryID(categoryID, in: store.month),
      transferFrom: accountID,
      transferTo: toAccountID,
      useSplits: useSplits,
      splitRows: splitRows)
  }

  private var typeLabel: String {
    switch type {
    case .spending: return "What did you spend?"
    case .income: return "What did you receive?"
    case .transfer: return "What are you moving?"
    }
  }

  private var nameLabel: String {
    switch type {
    case .spending: return "Payee"
    case .income: return "Source"
    case .transfer: return "Memo"
    }
  }

  public var body: some View {
    NavigationStack {
      Form {
        if !typeLocked {
          Section("Type") {
            Picker("Type", selection: $type) {
              Text("Spending").tag(EntryType.spending)
              Text("Income").tag(EntryType.income)
              Text("Transfer").tag(EntryType.transfer)
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("Entry type")
          }
        } else if type == .transfer {
          Section {
            Text("Transfer legs move together — accounts and category are fixed here.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        } else {
          Section {
            Text("Type is fixed on edits — trash and re-add to change it.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        }
        Section(typeLabel) {
          PayeeAutocompleteField(
            store: store, text: $payee, payeeID: $payeeID, categoryID: $categoryID)
          TextField("Amount", text: $amount)
            .decimalKeyboard()
        }
        if type == .transfer {
          transferSection
        } else if type == .income {
          incomeCategorySection
        } else {
          categorySection
        }
        if type != .transfer {
          AccountPickerSection(
            store: store, accountID: $accountID, onAddAccount: onGoAccounts)
        }
        Section("When (\(monthTitle(store.month.monthKey)))") {
          if let range = monthRange {
            DatePicker("Date", selection: $date, in: range, displayedComponents: .date)
            Text("Only dates in \(monthTitle(store.month.monthKey)) count toward this plan.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          } else {
            DatePicker("Date", selection: $date, displayedComponents: .date)
          }
        }
        Section("Note (optional)") {
          TextField("Note", text: $note)
        }
        if type != .transfer {
          Section("Check (optional)") {
            TextField("Check number", text: $checkNumber)
              .neverAutocapitalize()
            Text("Paper checks only — leave blank otherwise. Leading zeros are kept.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
          // Opening markers are always cleared (see the trash-button gate
          // below) — a toggle here would silently re-clear on save.
          if !(existing?.isOpeningBalance ?? false) {
            Section("Status") {
              Toggle("Cleared", isOn: $cleared)
              Text("New entries arrive pending — flip this once confirmed against your statement.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
          }
        }
        if isEdit, let existing, existing.transferID == nil,
          !existing.isOpeningBalance
        {
          Section {
            Button(role: .destructive) {
              store.trashTransaction(id: existing.id)
              dismiss()
            } label: {
              Label("Move to Trash", systemImage: "trash")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.red)
            .accessibilityHint("Moves this transaction to the trash; restore it later from Track → Trash")
          }
        }
        if let firstError {
          Section {
            Text(firstError)
              .font(.footnote)
              .foregroundStyle(.red)
              .accessibilityLabel("Cannot save yet: \(firstError)")
          }
        }
      }
      .navigationTitle(isEdit ? "Edit transaction" : (type == .transfer ? "Transfer" : "Add transaction"))
      .denFullCard()
      .onAppear(perform: seed)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save", action: save)
            .disabled(firstError != nil)
        }
      }
    }
  }

  // MARK: Sections

  private var transferSection: some View {
    // On transfer edit the pair is fixed (the store mirrors descriptors
    // only): static text instead of live pickers (P1-2).
    if isEdit, typeLocked, let existing,
      let ends = transferEditEndpoints(for: existing, in: store)
    {
      return AnyView(
        Section("Accounts") {
          Text("From \(ends.from) → To \(ends.to) (fixed)")
            .foregroundStyle(.secondary)
          Text("To move different accounts, trash this transfer and add a new one.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        })
    }
    return AnyView(
      Section("Accounts") {
        Picker("From", selection: $accountID) {
          Text("Choose account").tag(nil as UUID?)
          ForEach(store.openAccounts) { account in
            Text(account.nickname).tag(account.id as UUID?)
          }
        }
        Picker("To", selection: $toAccountID) {
          Text("Choose account").tag(nil as UUID?)
          ForEach(store.openAccounts) { account in
            Text(account.nickname).tag(account.id as UUID?)
          }
        }
        if store.openAccounts.count < 2 {
          Text("Transfers need two open accounts.")
            .font(.footnote)
            .foregroundStyle(.secondary)
          if let go = onGoAccounts {
            Button {
              go()
            } label: {
              HStack(spacing: 6) {
                Image(systemName: "plus.circle")
                Text("Add account")
              }
              .frame(minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityLabel("Add account")
            .accessibilityHint(
              store.openAccounts.isEmpty
                ? "Goes to the Accounts tab to create your first account"
                : "Goes to the Accounts tab to add another account"
            )
          }
        }
      })
  }

  private var incomeCategorySection: some View {
    Section("Income category") {
      if incomeCategories.isEmpty {
        Text("No income categories yet — add one in the Budget tab first.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      } else {
        Picker("Income category", selection: $categoryID) {
          ForEach(incomeCategories) { category in
            Text(category.name).tag(category.id as UUID?)
          }
        }
      }
    }
  }

  private var categorySection: some View {
    Section("Budget item") {
      if expenseCategories.isEmpty {
        Text("No categories yet — add some in the Budget tab first.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      } else {
        Picker("Budget item", selection: useSplitsBinding) {
          Text("Single item").tag(false)
          Text("Split").tag(true)
        }
        .pickerStyle(.segmented)
        if !useSplits {
          Picker("Category", selection: $categoryID) {
            ForEach(expenseCategories, id: \.category.id) { entry in
              singleItemLabel(entry)
                .tag(entry.category.id as UUID?)
            }
          }
        } else {
          splitEditor
        }
      }
    }
  }

  /// Single/multi toggle that keeps state coherent: turning splits off
  /// keeps the picked category; turning on seeds one row from it.
  private var useSplitsBinding: Binding<Bool> {
    Binding(
      get: { useSplits },
      set: { on in
        useSplits = on
        if on, splitRows.isEmpty {
          splitRows = [SplitDraft(categoryID: categoryID)]
        }
      }
    )
  }

  private func singleItemLabel(
    _ entry: (group: String, category: BudgetCategory)
  ) -> some View {
    let remaining = entry.category.remaining
    return Text(
      remaining < 0
        ? "\(entry.group) · \(entry.category.name) (\(Money.string(cents: remaining)) left)"
        : "\(entry.group) · \(entry.category.name)"
    )
  }

  /// Split editor (plan 12 §2, plan 02 polish): per-row budget-item picker
  /// with remaining guidance + amount, even/proportional distribution, a
  /// full-screen surface (never a clipped frame), and the running sum vs
  /// the total with the guard inline.
  private var splitEditor: some View {
    SplitEditorContent(
      rows: $splitRows, total: amountCents,
      categories: expenseCategories,
      onExpand: { splitFullScreen = true })
      #if os(iOS)
      .fullScreenCover(isPresented: $splitFullScreen) {
        NavigationStack {
          ScrollView {
            SplitEditorContent(
              rows: $splitRows, total: amountCents,
              categories: expenseCategories)
              .padding()
          }
          .navigationTitle("Split transaction")
          .toolbar {
            ToolbarItem(placement: .confirmationAction) {
              Button("Done") { splitFullScreen = false }
            }
          }
        }
      }
      #else
      .sheet(isPresented: $splitFullScreen) {
        NavigationStack {
          ScrollView {
            SplitEditorContent(
              rows: $splitRows, total: amountCents,
              categories: expenseCategories)
              .padding()
          }
          .navigationTitle("Split transaction")
          .toolbar {
            ToolbarItem(placement: .confirmationAction) {
              Button("Done") { splitFullScreen = false }
            }
          }
        }
      }
      #endif
  }

  // MARK: Seed + save

  private func seed() {
    if let existing {
      // Type is fixed on every edit (P1-1): switching to `.transfer` here
      // used to be silently discarded on save — trash and re-add instead.
      typeLocked = true
      if existing.transferID != nil {
        type = .transfer
        // Legs are account-fixed; the static pair text derives direction
        // from the signed amount (see `transferEditEndpoints`).
        accountID = existing.accountID
        toAccountID = existing.transferAccountID
      } else if isIncomeCategoryID(existing.categoryID, in: store.month) {
        type = .income
      } else {
        type = .spending
      }
      payee = existing.payee
      payeeID = existing.payeeID
      amount = dollarsText(cents: abs(existing.amountCents))
      categoryID = existing.categoryID
      if let splits = existing.splits, !splits.isEmpty {
        useSplits = true
        // Magnitudes only (see `preservedSignSplits`): a negative parent's
        // children seed unsigned so the magnitude guard passes, and save
        // re-applies the stored sign.
        splitRows = splits.map {
          SplitDraft(categoryID: $0.categoryID, amountText: dollarsText(cents: abs($0.amountCents)))
        }
      }
      accountID = existing.accountID
      date = existing.date
      note = existing.note
      checkNumber = existing.checkNumber ?? ""
      cleared = existing.cleared
    } else {
      if accountID == nil {
        accountID = store.defaultAccountID()
      }
      if let range = monthRange {
        date = min(max(date, range.lowerBound), range.upperBound)
      }
      cleared = false
    }
  }

  private func save() {
    guard firstError == nil, let cents = amountCents else { return }
    let trimmedPayee = payee.trimmingCharacters(in: .whitespacesAndNewlines)
    if isEdit, let original = existing {
      if original.transferID != nil {
        // Transfer legs: descriptors + date + magnitude only (the store
        // mirrors the partner; linkage and accounts stay fixed).
        var next = original
        next.date = date
        next.payee = trimmedPayee
        next.note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        next.amountCents = original.amountCents < 0 ? -cents : cents
        next.cleared = cleared
        store.updateTransaction(next)
        dismiss()
        return
      }
      var next = original
      next.date = date
      next.payee = trimmedPayee
      if let pid = payeeID, store.payee(id: pid)?.name != trimmedPayee {
        next.payeeID = nil
      } else {
        next.payeeID = payeeID
      }
      next.accountID = accountID
      if type == .spending, useSplits {
        // Sign-preserving (P0-1): magnitudes take the stored row's sign so
        // an imported-income split edit round-trips (see
        // `preservedSignSplits`).
        next.splits = preservedSignSplits(splitRows, originalAmountCents: original.amountCents)
        next.categoryID = nil
      } else {
        next.splits = nil
        next.categoryID = categoryID
      }
      // Sign-preserving (P0-1): the field edits the magnitude; the stored
      // sign rides through, so renaming an imported -$2600 row never flips
      // it to +$2600 (and manual positive income stays positive).
      next.amountCents = preservedSignAmount(magnitudeCents: cents, originalAmountCents: original.amountCents)
      next.note = note.trimmingCharacters(in: .whitespacesAndNewlines)
      next.checkNumber = BudgetTransaction.normalizeCheckNumber(checkNumber)
      next.cleared = cleared
      store.updateTransaction(next)
      dismiss()
      return
    }
    if type == .transfer {
      guard let from = accountID, let to = toAccountID else { return }
      if store.createTransfer(
        from: from, to: to, cents: cents, date: date, payee: trimmedPayee,
        note: note.trimmingCharacters(in: .whitespacesAndNewlines))
      {
        dismiss()
      }
      return
    }
    let linkedID: UUID? = payeeID.flatMap {
      store.payee(id: $0)?.name == trimmedPayee ? $0 : nil
    }
    let payeeDefault: UUID? = {
      if let pid = linkedID { return store.payee(id: pid)?.defaultCategoryID }
      return store.matchPayee(raw: trimmedPayee)?.defaultCategoryID
    }()
    let resolved = resolvedCategoryID(
      picked: categoryID, payeeDefault: payeeDefault, first: nil)
    store.addTransaction(
      BudgetTransaction(
        date: date,
        payee: trimmedPayee,
        categoryID: type == .spending && useSplits ? nil : resolved,
        amountCents: cents,
        note: note.trimmingCharacters(in: .whitespacesAndNewlines),
        checkNumber: BudgetTransaction.normalizeCheckNumber(checkNumber),
        cleared: cleared,
        payeeID: linkedID,
        accountID: accountID,
        splits: type == .spending && useSplits
          ? splitRows.map { row in
            TransactionSplit(
              categoryID: row.categoryID,
              amountCents: centsFromDollars(row.amountText) ?? 0)
          } : nil
      ))
    dismiss()
  }
}

// MARK: - Quick-add sheet (plan 03 §micro-interaction 1)
//
// Amount-first, 10-second target: a big currency-aware keypad, a
// recents-ordered category grid of full-screen cards, and one optional
// "what was it?" field (defaults to the category name). Prefilled with
// today's date and the last-used account, so the common path is three taps:
// open → pick a category → Save.
//
// Full-screen cards (not clipped): the grid scrolls inside a large-detent
// sheet, cards grow vertically (`minHeight`, no fixed height, 3-line limit)
// so Dynamic Type XXXL never clips. Static shapes only — Reduce Motion safe
// by construction. Discreet mode masks the remaining hints.

/// Recency-ordered expense categories for the quick-add grid. Categories
/// with recent use come first (most recent first); the rest sort by spend
/// (hot categories surface), then name. Pure for testing.
public func recentCategoryOrder(
  categories: [BudgetCategory],
  transactions: [BudgetTransaction],
  now: Date = Date(),
  limit: Int = 12
) -> [BudgetCategory] {
  var lastUsed: [UUID: Date] = [:]
  for tx in transactions where tx.isAlive {
    let ids: [UUID?] =
      if let splits = tx.splits, !splits.isEmpty {
        splits.map(\.categoryID)
      } else {
        [tx.categoryID]
      }
    for id in ids {
      guard let id else { continue }
      if let prev = lastUsed[id] {
        if tx.date > prev { lastUsed[id] = tx.date }
      } else {
        lastUsed[id] = tx.date
      }
    }
  }
  _ = now // Reserved for future recency windows (e.g. last-30d weighting).
  return categories.sorted { a, b in
    switch (lastUsed[a.id], lastUsed[b.id]) {
    case let (da?, db?):
      if da != db { return da > db }
    case (_?, nil):
      return true
    case (nil, _?):
      return false
    case (nil, nil):
      break
    }
    if a.spent != b.spent { return a.spent > b.spent }
    return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
  }
  .prefix(limit)
  .map { $0 }
}

/// One-shot save guard: the first tap wins, later taps are no-ops until
/// reset. QuickAddSheet holds one so a double-tap during the win-banner
/// delay can never insert the same row twice (P0-4). Tiny + pure for tests.
public final class SaveOnce {
  private var claimed = false

  public init() {}

  /// Returns true exactly once (the winning tap); false afterwards.
  public func tryClaim() -> Bool {
    guard !claimed else { return false }
    claimed = true
    return true
  }

  public func reset() { claimed = false }
}

/// Amount-first quick-add. Add flow only (edits keep `TransactionEntrySheet`).
public struct QuickAddSheet: View {
  @ObservedObject var store: BudgetStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  /// Same discreet flag as Today (shared AppStorage key, per-device).
  @AppStorage("dd.discreetToday") private var discreet = false

  @State private var amountText = ""
  @State private var categoryID: UUID?
  @State private var what = ""
  @State private var accountID: UUID?
  @State private var savedWin: Bool?
  @State private var seeded = false
  /// One-shot save guard (P0-4): set on the first Save so a second tap
  /// during the win-banner delay is a no-op and the button disables.
  @State private var saveGate = SaveOnce()
  /// Siri inbox notice (P0-1): unresolvable queued requests claimed on
  /// appear surface here instead of dropping silently. Successes land as
  /// rows (visible in recents) and need no banner.
  @State private var inboxNotice: String?
  /// Set on the first keypad press or category tap: validation errors stay
  /// a neutral hint until the user has interacted (the amount prefills, so
  /// an instant red "Pick a category." would scold on open).
  @State private var interacted = false

  /// Dynamic-Type-scaled amount size (not a fixed 44pt font): grows with
  /// larger text sizes instead of clipping at AX sizes.
  @ScaledMetric private var amountSize: CGFloat = 44

  /// Optional escape hatch to the full entry form (PR 12 bridge): transfers,
  /// splits, and edits stay in `TransactionEntrySheet`.
  public var onMoreOptions: (() -> Void)?

  /// Empty-grid escape hatch: the category grid dead-ends with no categories,
  /// so this 44pt button dismisses and hands the host a chance to route to
  /// Budget (hosts pass a `router.tab = .budget` flip; nil just dismisses).
  public var onOpenBudget: (() -> Void)?

  public init(store: BudgetStore) {
    self.store = store
  }

  /// Prefill init for quick-action / Siri launches (PR 12): maps the launch
  /// payload onto the amount + what fields. Without presets the sheet keeps
  /// the standard live path (`seed()` prefills the last amount on appear).
  /// Seeds in init (not only onAppear) so presets apply deterministically —
  /// including in the screenshot renderer, which never fires onAppear.
  public init(
    store: BudgetStore, presetPayee: String = "", presetCents: Int? = nil,
    onMoreOptions: (() -> Void)? = nil, onOpenBudget: (() -> Void)? = nil
  ) {
    self.store = store
    self.onMoreOptions = onMoreOptions
    self.onOpenBudget = onOpenBudget
    if !presetPayee.isEmpty {
      _what = State(initialValue: presetPayee)
    }
    if let presetCents, presetCents > 0 {
      _amountText = State(initialValue: dollarsText(cents: presetCents))
    }
    if !presetPayee.isEmpty || (presetCents ?? 0) > 0 {
      _accountID = State(initialValue: store.defaultAccountID())
      _seeded = State(initialValue: true)
    }
  }

  /// Harness/preview seeding (mirrors `preloadedTrend` in InsightsView):
  /// prefills amount + selection so shots show the 3-tap path. `nil`
  /// restores the live path (prefill last amount on appear). Same module
  /// only — the public add flow always starts blank-ish via `seed()`.
  init(store: BudgetStore, previewAmount: String? = nil, previewCategoryID: UUID? = nil) {
    self.store = store
    _amountText = State(initialValue: previewAmount ?? "")
    _categoryID = State(initialValue: previewCategoryID)
    _seeded = State(initialValue: previewAmount != nil || previewCategoryID != nil)
  }

  private var expenseCategories: [BudgetCategory] {
    store.month.groups.filter { !CategoryGroup.isIncomeGroupName($0.name) }
      .flatMap(\.categories).filter { !$0.isHidden }
  }

  /// Recency-overflow affordance (P1-5): the grid shows the 12 most
  /// relevant categories; when more exist a "Show all" toggle reveals the
  /// full recency-ordered list so the 13th+ category is never silently
  /// unreachable.
  @State private var showAllCategories = false

  private var orderedCategories: [BudgetCategory] {
    recentCategoryOrder(categories: expenseCategories, transactions: store.transactions)
  }

  private var allOrderedCategories: [BudgetCategory] {
    recentCategoryOrder(
      categories: expenseCategories, transactions: store.transactions, limit: expenseCategories.count)
  }

  private var visibleCategories: [BudgetCategory] {
    showAllCategories ? allOrderedCategories : orderedCategories
  }

  private var hiddenCategoryCount: Int {
    max(0, allOrderedCategories.count - orderedCategories.count)
  }

  private var amountCents: Int? {
    guard let cents = centsFromDollars(amountText), cents > 0 else { return nil }
    return cents
  }

  private var pickedCategory: BudgetCategory? {
    expenseCategories.first(where: { $0.id == categoryID })
  }

  private var firstError: String? {
    if amountCents == nil { return "Enter an amount." }
    if categoryID == nil { return "Pick a category." }
    return nil
  }

  private var monthRange: ClosedRange<Date>? {
    let parts = store.month.monthKey.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 2 else { return nil }
    var comps = DateComponents()
    comps.year = parts[0]
    comps.month = parts[1]
    comps.day = 1
    let calendar = Calendar.current
    guard let start = calendar.date(from: comps),
      let next = calendar.date(byAdding: .month, value: 1, to: start)
    else { return nil }
    return start...(next.addingTimeInterval(-1))
  }

  public var body: some View {
    NavigationStack {
      ScrollView {
        formContent
      }
      .navigationTitle("Quick add")
      .inlineNavTitle()
      .onAppear(perform: seed)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save", action: save)
            .disabled(firstError != nil || savedWin != nil)
        }
      }
    }
    .presentationDetents([.medium, .large])
    .presentationDragIndicator(.visible)
    .onAppear {
      claimInboxOnAppear()
    }
  }

  /// Sheet content without navigation/scroll chrome, for the screenshot
  /// harness (`ImageRenderer` cannot host those containers). Public for the
  /// harness only.
  public var formContent: some View {
    VStack(spacing: 16) {
      amountDisplay
      QuickAmountKeypad(text: $amountText, onKey: { interacted = true })
      categoryGrid
      whatField
      if onMoreOptions != nil {
        Button("More options (transfer, split, check…)") {
          dismiss()
          // Timed re-present (not same-runloop): the dismiss animation must
          // finish or the host's second sheet is dropped. VoiceOver focus
          // lands on the new sheet's title when it presents.
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            onMoreOptions?()
          }
        }
        .font(.footnote)
        .foregroundStyle(.blue)
        .buttonStyle(.plain)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityHint("Open the full entry form")
      }
      if let notice = inboxNotice {
        Text(notice)
          .font(.footnote)
          .foregroundStyle(.orange)
          .accessibilityLabel("Siri inbox: \(notice)")
      } else if let savedWin {
        winBanner(win: savedWin)
        // Reduce Motion keeps the sheet open on the banner (no auto-dismiss
        // flash); the user confirms with an explicit Done.
        if reduceMotion {
          Button("Done") { dismiss() }
            .buttonStyle(.borderedProminent)
            .frame(minHeight: 44)
            .accessibilityHint("Close the quick-add sheet")
        }
      } else if let firstError {
        Text(interacted ? firstError : "Enter an amount, pick a category, save.")
          .font(.footnote)
          .foregroundStyle(interacted ? .red : .secondary)
          .accessibilityLabel("Cannot save yet: \(firstError)")
      }
    }
    .padding()
  }

  // MARK: Sections

  private var amountDisplay: some View {
    VStack(spacing: 2) {
      Text(amountText.isEmpty ? Money.string(cents: 0) : formattedAmount)
        .font(.system(size: amountSize, weight: .bold, design: .rounded))
        .monospacedDigit()
        .minimumScaleFactor(0.5)
        .lineLimit(1)
      Text(dateLine)
        .font(.caption)
        .foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity)
    .accessibilityElement(children: .combine)
    .accessibilityLabel("Amount \(spokenAmount). \(dateLine)")
  }

  private var formattedAmount: String {
    if let cents = centsFromDollars(amountText) {
      return Money.string(cents: cents)
    }
    return amountText
  }

  private var spokenAmount: String {
    if let cents = amountCents {
      return Money.string(cents: cents)
    }
    return "nothing entered"
  }

  private var dateLine: String {
    let today = Date()
    let clamped: Date
    if let range = monthRange {
      clamped = min(max(today, range.lowerBound), range.upperBound)
    } else {
      clamped = today
    }
    let account = accountID.flatMap { id in
      store.openAccounts.first(where: { $0.id == id })?.nickname
    }
    let whereLine = account.map { " · \($0)" } ?? ""
    return "\(clamped.formatted(.dateTime.month(.abbreviated).day()))\(whereLine)"
  }

  private var categoryGrid: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Category")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      if visibleCategories.isEmpty {
        Text("No categories yet — add some in the Budget tab first.")
          .font(.footnote)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
        Button("Open Budget") {
          dismiss()
          onOpenBudget?()
        }
        .buttonStyle(.borderedProminent)
        .frame(minHeight: 44)
        .accessibilityHint("Close this sheet and open the Budget tab")
      } else {
        LazyVGrid(
          columns: [GridItem(.adaptive(minimum: 104), spacing: 10)], spacing: 10
        ) {
          ForEach(visibleCategories) { category in
            Button { pick(category) } label: {
              QuickCategoryCard(
                category: category, selected: category.id == categoryID,
                discreet: discreet
              )
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(category.id == categoryID ? .isSelected : [])
            .accessibilityLabel(
              "\(category.name), \(discreet ? "amount hidden" : "\(Money.string(cents: category.remaining)) left"). Pick category.")
          }
        }
        if !showAllCategories, hiddenCategoryCount > 0 {
          Button {
            showAllCategories = true
          } label: {
            Text("Show all \(allOrderedCategories.count) categories (+\(hiddenCategoryCount) more)")
              .font(.footnote.bold())
              .foregroundStyle(.blue)
              .frame(minHeight: 44)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel("Show all \(allOrderedCategories.count) categories")
          .accessibilityHint("Reveals categories beyond the 12 most recent")
        }
      }
    }
  }

  private var whatField: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text("What was it? (optional)")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      TextField(
        "Defaults to the category name", text: $what)
        .padding(10)
        .background(
          RoundedRectangle(cornerRadius: 10)
            .fill(Color.denCardSubtle)
        )
        .accessibilityLabel("What was it, optional")
        .accessibilityHint("Defaults to the category name when blank")
    }
  }

  private func winBanner(win: Bool) -> some View {
    HStack(spacing: 8) {
      Image(systemName: win ? "party.popper" : "info.circle")
        .foregroundStyle(win ? .green : .orange)
        .accessibilityHidden(true)
      Text(
        win ? "Under budget — nicely paced."
          : "Saved. Over plan — adjust or roll over when ready.")
        .font(.footnote)
        .foregroundStyle(win ? .green : .primary)
        .fixedSize(horizontal: false, vertical: true)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill((win ? Color.green : Color.orange).opacity(0.12))
    )
    .accessibilityLabel(
      win ? "Saved. Under budget." : "Saved. Over plan.")
  }

  // MARK: Keypad + save

  private func pick(_ category: BudgetCategory) {
    interacted = true
    if reduceMotion {
      categoryID = category.id
    } else {
      withAnimation(.easeInOut(duration: 0.15)) {
        categoryID = category.id
      }
      BudgetHaptics.light()
    }
  }

  /// Belt-and-suspenders inbox claim (P0-1): the activate path usually beats
  /// us here and this no-ops on an empty inbox; when the sheet opens first,
  /// queued Siri requests materialize now. Unresolvable names surface as a
  /// banner instead of dropping silently.
  private func claimInboxOnAppear() {
    let result = claimQuickAddInbox(into: store)
    guard result.succeeded > 0 || !result.failed.isEmpty else { return }
    if result.failed.isEmpty {
      return // Rows landed; they show in recents — no banner needed.
    }
    let names = result.failed.map(\.categoryName).joined(separator: ", ")
    inboxNotice =
      "Couldn't file \(result.failed.count) Siri request\(result.failed.count == 1 ? "" : "s") — unknown categor\(result.failed.count == 1 ? "y" : "ies"): \(names). Log it below instead."
  }

  private func seed() {
    guard !seeded else { return }
    seeded = true
    accountID = store.defaultAccountID()
    // 3-tap path: prefill the last amount so open → category → Save works.
    // Spending-only sheet: skip income rows (P1-7) — an income prefill would
    // mislead the category grid, which lists expense categories only.
    // (Siri handoff needs no prefill here: `claimInboxOnAppear` already
    // materialized queued requests into rows before this ran.)
    if let last = store.transactions
      .filter({
        $0.isAlive && !$0.isOpeningBalance
          && !isIncomeCategoryID($0.categoryID, in: store.month)
          && !($0.splits ?? []).contains(where: {
            isIncomeCategoryID($0.categoryID, in: store.month)
          })
      })
      .sorted(by: { $0.date > $1.date }).first
    {
      amountText = dollarsText(cents: abs(last.amountCents))
    }
  }

  private func save() {
    // One-shot (P0-4): the first Save wins; a second tap during the win
    // banner delay is a no-op, and the button disables via savedWin.
    guard saveGate.tryClaim() else { return }
    guard let cents = amountCents, let category = pickedCategory else { return }
    var today = Date()
    if let range = monthRange {
      today = min(max(today, range.lowerBound), range.upperBound)
    }
    let trimmed = what.trimmingCharacters(in: .whitespacesAndNewlines)
    store.addTransaction(
      BudgetTransaction(
        date: today,
        payee: trimmed.isEmpty ? category.name : trimmed,
        categoryID: category.id,
        amountCents: cents,
        accountID: accountID))
    let remaining = (expenseCategories.first(where: { $0.id == category.id })?.remaining) ?? 0
    savedWin = remaining >= 0
    // Reduce Motion: no haptics, no auto-dismiss flash — the banner stays up
    // with an explicit Done button (see `formContent`) so VoiceOver and
    // low-vision users get the confirmation before leaving.
    guard !reduceMotion else { return }
    // Success haptic only on a win; a neutral tap otherwise (an over-plan
    // save is not a celebration).
    if savedWin == true {
      BudgetHaptics.success()
    } else {
      BudgetHaptics.light()
    }
    // Let the win banner land for a beat, then close.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
      dismiss()
    }
  }
}

/// Big touch targets for the amount-first keypad. Static buttons (no
/// animation) — Reduce Motion safe by construction. Uses the device decimal
/// separator (P1-4) so comma-decimal locales type what `centsFromDollars`
/// parses.
private struct QuickAmountKeypad: View {
  @Binding var text: String
  var onKey: () -> Void = {}

  private var separator: String { Locale.current.decimalSeparator ?? "." }

  private var rows: [[String]] {
    let sep = separator
    return [
      ["1", "2", "3"],
      ["4", "5", "6"],
      ["7", "8", "9"],
      [sep, "0", "⌫"],
    ]
  }

  var body: some View {
    VStack(spacing: 8) {
      Text("Amount keypad")
        .font(.headline)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityAddTraits(.isHeader)
      ForEach(rows, id: \.self) { row in
        HStack(spacing: 8) {
          ForEach(row, id: \.self) { key in
            Button {
              press(key)
            } label: {
              Text(key)
                .font(.title2.bold())
                .monospacedDigit()
                .frame(maxWidth: .infinity)
                .frame(minHeight: 52)
                .background(
                  RoundedRectangle(cornerRadius: 10)
                    .fill(Color.denCardSubtle)
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(key == "⌫" ? "Delete last digit" : key)
          }
        }
      }
    }
    // Container (not label): every key stays individually reachable and the
    // header above names the group.
    .accessibilityElement(children: .contain)
  }

  private func press(_ key: String) {
    onKey()
    if key == "⌫" {
      if !text.isEmpty { text.removeLast() }
      return
    }
    let sep = separator
    if key == sep {
      if text.contains(sep) { return }
      text = text.isEmpty ? "0" + sep : text + sep
      return
    }
    // Cap: 7 integer digits + optional .cc (never traps the parser).
    let parts = text.split(separator: Character(sep), omittingEmptySubsequences: false)
    if parts.count == 2, parts[1].count >= 2 { return }
    if parts.count == 1 {
      let intDigits = parts[0].drop(while: { $0 == "0" }).count
      if intDigits >= 7 { return }
    }
    text += key
  }
}

// MARK: - iOS-only inline title (no-op on macOS so `swift build` keeps working)

extension View {
  @ViewBuilder
  func inlineNavTitle() -> some View {
    #if os(iOS)
      self.navigationBarTitleDisplayMode(.inline)
    #else
      self
    #endif
  }
}

/// Full-screen category card: grows vertically, never clips at XXXL.
private struct QuickCategoryCard: View {
  var category: BudgetCategory
  var selected: Bool
  var discreet: Bool

  var body: some View {
    VStack(spacing: 4) {
      Text(String(category.name.prefix(1)).uppercased())
        .font(.title3.bold())
        .frame(width: 36, height: 36)
        .background(Circle().fill(selected ? Color.accentColor : Color.secondary.opacity(0.15)))
        .foregroundStyle(selected ? .white : .primary)
        .accessibilityHidden(true)
      Text(category.name)
        .font(.subheadline.bold())
        .multilineTextAlignment(.center)
        .lineLimit(3)
        .minimumScaleFactor(0.8)
        .fixedSize(horizontal: false, vertical: true)
      Text(discreet ? "•••" : Money.string(cents: category.remaining))
        .font(.caption)
        .monospacedDigit()
        .foregroundStyle(category.isOverspent ? .red : .secondary)
    }
    .frame(maxWidth: .infinity, minHeight: 96)
    .padding(8)
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(selected ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.1))
        .stroke(selected ? Color.accentColor : Color.clear, lineWidth: 2)
    )
    .contentShape(Rectangle())
  }
}
