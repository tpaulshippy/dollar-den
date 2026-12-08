import Foundation
import SwiftUI

#if canImport(UIKit)
  import UIKit
#endif

// MARK: - Quick-add launch transport (plan 03, micro-interaction 1 + 2)
//
// Home quick actions and the LogCoffee Siri intent call `QuickAddInbox.post`:
// the payload is retained (cold-start safe) and a wake notification is posted.
// Each quick-add host (Today / Budget / Track) claims in its wake handler and
// on appear — but only when its own tab is selected, so exactly one host
// presents and hidden tabs never arm stale sheets. `claim` single-takes: the
// first claim wins, later callers get nil. No Budget-math changes — this file
// is entry UI only.

public extension Notification.Name {
  /// Wake signal: a quick-add request is (or may be) waiting in the inbox.
  /// Hosts must `QuickAddInbox.claim()` — never assume a payload exists.
  static let quickAddRequested = Notification.Name("dd.quickAddRequested")
}

/// Prefill payload for Siri / quick-action launches. Pure value — the views
/// map it onto `QuickAddSheet(presetPayee:presetCents:)`.
public struct LogCoffeeRequest {
  public var payee: String
  public var cents: Int?
  public init(payee: String = "Coffee", cents: Int? = nil) {
    self.payee = payee
    self.cents = cents
  }
}

/// Single-claim inbox for quick-add launches (fixes fan-out + cold-start
/// loss): `post` retains the newest request and wakes hosts; `claim` takes it
/// exactly once (first claimer wins, later claims return nil). Lock-guarded —
/// posts can arrive from intent/extension contexts. Covered by QuickAddTests.
public final class QuickAddInbox {
  private static let lock = NSLock()
  private static var pending: LogCoffeeRequest?

  public static func post(_ request: LogCoffeeRequest) {
    lock.lock()
    pending = request
    lock.unlock()
    NotificationCenter.default.post(name: .quickAddRequested, object: nil)
  }

  /// Take the pending request, if any. Exactly-once: the first claim wins.
  public static func claim() -> LogCoffeeRequest? {
    lock.lock()
    defer { lock.unlock() }
    let request = pending
    pending = nil
    return request
  }

  /// Test-only reset so suites never leak staged requests into each other.
  public static func resetForTesting() {
    lock.lock()
    pending = nil
    lock.unlock()
  }
}

// MARK: - Pure helpers (tested in QuickAddTests)

/// Keypad state is a cents digit-string (`"0"` = $0.00). Appending shifts the
/// decimal left — Dime-style: every tap is one digit, no locale parsing while
/// typing. Display goes through `Money.string` (currency-aware). Caps at
/// `maxAmountCents`; overflow and blank keys are ignored.
public func quickAddKeypadAppend(current: String, key: String) -> String {
  if key == "<" {
    let dropped = String(current.dropLast())
    return dropped.isEmpty ? "0" : dropped
  }
  let digits: String
  switch key {
  case "0", "1", "2", "3", "4", "5", "6", "7", "8", "9": digits = key
  case "00": digits = "00"
  default: return current
  }
  let base = current == "0" ? "" : current
  let next = base + digits
  // Keep the string short enough to parse as cents (cap + leading-zero trim).
  let trimmed = String(next.drop(while: { $0 == "0" }))
  let candidate = trimmed.isEmpty ? "0" : trimmed
  guard candidate.count <= 11, let value = Int(candidate), value <= maxAmountCents else {
    return current
  }
  return candidate
}

/// Recency ordering for the category grid (plan 03: recents-ordered). Expense
/// categories most recently spent in `transactions` (split children count for
/// their own category) come first; never-used categories keep their plan
/// order afterwards. Stable and deterministic for tests.
public func quickAddCategoryOrder(
  categoryIDs: [UUID], transactions: [BudgetTransaction]
) -> [UUID] {
  var lastSeen: [UUID: Date] = [:]
  var lastID: [UUID: String] = [:]
  for tx in transactions {
    let refs: [(UUID?, Date, String)] = {
      if let splits = tx.splits, !splits.isEmpty {
        return splits.map { ($0.categoryID, tx.date, tx.id.uuidString) }
      }
      return [(tx.categoryID, tx.date, tx.id.uuidString)]
    }()
    for (id, date, tie) in refs {
      guard let id else { continue }
      if let prev = lastSeen[id] {
        if date > prev || (date == prev && tie > (lastID[id] ?? "")) {
          lastSeen[id] = date
          lastID[id] = tie
        }
      } else {
        lastSeen[id] = date
        lastID[id] = tie
      }
    }
  }
  let used = categoryIDs.filter { lastSeen[$0] != nil }.sorted { a, b in
    let da = lastSeen[a]!, db = lastSeen[b]!
    if da != db { return da > db }
    return (lastID[a] ?? "") > (lastID[b] ?? "")
  }
  let unused = categoryIDs.filter { lastSeen[$0] == nil }
  return used + unused
}

/// Envelope-win check for the celebration (micro-interaction 8): the save
/// leaves the category within budget when the pre-save `remaining` covers the
/// new spend. The caller shows confetti + success haptic only on `true`;
/// Reduce Motion callers skip the animation and show the static win state.
public func quickAddEnvelopeWin(remainingBefore: Int, addedCents: Int) -> Bool {
  remainingBefore - addedCents >= 0
}

/// Reduce Motion gate for the celebration. No-ops off-iOS (macOS previews /
/// screenshot renderer treat motion as allowed unless the test opts out).
public func quickAddReduceMotion() -> Bool {
  #if canImport(UIKit)
    return UIAccessibility.isReduceMotionEnabled
  #else
    return false
  #endif
}

// MARK: - Single-row undo banner

/// Undo banner for one swipe-to-delete (Track rows): restores exactly the
/// trashed row. Mirrors `BulkUndoBanner` copy so the two never disagree.
public struct SingleUndoBanner: View {
  public var message: String
  public var onUndo: () -> Void
  public var onDismiss: () -> Void

  public init(message: String, onUndo: @escaping () -> Void, onDismiss: @escaping () -> Void) {
    self.message = message
    self.onUndo = onUndo
    self.onDismiss = onDismiss
  }

  public var body: some View {
    HStack {
      Text(message)
        .font(.footnote)
      Spacer()
      Button("Undo", action: onUndo)
        .font(.footnote.bold())
      Button {
        onDismiss()
      } label: {
        Image(systemName: "xmark")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Dismiss")
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.secondary.opacity(0.12))
    )
    // No `.combine` here (or on BulkUndoBanner): the Undo and Dismiss
    // buttons must stay separately reachable for VoiceOver.
  }
}

// MARK: - Confetti

/// Lightweight confetti burst (no third-party): a deterministic scatter of
/// tinted dots that pops once on appear. When Reduce Motion is on the caller
/// renders the static win glyph instead — never animate here.
public struct ConfettiBurst: View {
  public var seed: Int

  public init(seed: Int = 0) {
    self.seed = seed
  }

  private var dots: [(x: Double, y: Double, color: Color, size: Double)] {
    let palette: [Color] = [.green, .blue, .orange, .pink, .yellow, .purple]
    var rng = UInt64(seed == 0 ? 42 : seed)
    func next() -> Double {
      rng = rng &* 6364136223846793005 &+ 1442695040888963407
      return Double((rng >> 33) & 0xFFFF) / Double(0xFFFF)
    }
    return (0..<28).map { i in
      (
        x: next() * 220 - 110,
        y: -next() * 120 - 10,
        color: palette[i % palette.count],
        size: 5 + next() * 6
      )
    }
  }

  public var body: some View {
    ZStack {
      ForEach(0..<dots.count, id: \.self) { i in
        Circle()
          .fill(dots[i].color)
          .frame(width: dots[i].size, height: dots[i].size)
          .offset(x: dots[i].x, y: dots[i].y)
          .opacity(0.9)
          .accessibilityHidden(true)
      }
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

// MARK: - Amount-first quick-add sheet (plan 03, micro-interaction 1)

/// Amount-first quick-add: big keypad, currency-aware total, recents-ordered
/// category grid, optional note. Prefilled date = today,
/// account = `defaultAccountID()`. Single-category spending/income fast path —
/// transfers, splits, and edits stay in `TransactionEntrySheet` ("More
/// options"). Validation-first Save with an inline error (never a blocking
/// alert); on an envelope win the sheet celebrates (~1s confetti card +
/// success haptic) before dismissing, otherwise it dismisses immediately with
/// a light haptic.
/// Receipt photos were deliberately removed (P1-1): collecting image data with
/// no `BudgetTransaction` attachment field or sync story would silently drop
/// the photo on save. Re-add only with a persisted attachment + sync story.
public struct QuickAddSheet: View {
  @ObservedObject var store: BudgetStore
  public var presetPayee: String
  public var presetCents: Int?
  public var onMoreOptions: (() -> Void)?

  @Environment(\.dismiss) private var dismiss
  @State private var digitCents = "0"
  @State private var payee = ""
  @State private var categoryID: UUID?
  @State private var note = ""
  @State private var accountID: UUID?
  @State private var didSeed = false
  @State private var celebratedWin = false
  /// Amount size scales with Dynamic Type (XXXL must not clip the total).
  @ScaledMetric private var amountSize: CGFloat = 48

  public init(
    store: BudgetStore, presetPayee: String = "", presetCents: Int? = nil,
    presetCategoryID: UUID? = nil,
    onMoreOptions: (() -> Void)? = nil
  ) {
    self.store = store
    self.presetPayee = presetPayee
    self.presetCents = presetCents
    self.onMoreOptions = onMoreOptions
    // Seed in init (not only onAppear) so presets apply deterministically —
    // including in the screenshot renderer, which never fires onAppear.
    if !presetPayee.isEmpty {
      _payee = State(initialValue: presetPayee)
    }
    if let presetCents, presetCents > 0 {
      _digitCents = State(initialValue: String(min(presetCents, maxAmountCents)))
    }
    if let presetCategoryID {
      _categoryID = State(initialValue: presetCategoryID)
    }
    _accountID = State(initialValue: store.defaultAccountID())
    _didSeed = State(initialValue: true)
  }

  private var cents: Int { Int(digitCents) ?? 0 }

  private var expenseEntries: [(group: String, category: BudgetCategory)] {
    store.month.groups.filter { !CategoryGroup.isIncomeGroupName($0.name) }.flatMap { group in
      group.categories.map { (group: group.name, category: $0) }
    }
  }

  private var orderedEntries: [(group: String, category: BudgetCategory)] {
    let order = quickAddCategoryOrder(
      categoryIDs: expenseEntries.map(\.category.id), transactions: store.transactions)
    let rank = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
    return expenseEntries.sorted {
      (rank[$0.category.id] ?? Int.max) < (rank[$1.category.id] ?? Int.max)
    }
  }

  private var firstError: String? {
    if cents <= 0 { return "Tap the keypad to enter an amount." }
    if categoryID == nil { return "Choose a budget item below." }
    return nil
  }

  private var winCategoryRemaining: Int? {
    guard let id = categoryID else { return nil }
    return store.month.groups.flatMap(\.categories).first(where: { $0.id == id })?.remaining
  }

  public var body: some View {
    NavigationStack {
      ScrollView {
        sheetColumn
          .padding()
      }
      .onAppear(perform: seed)
      .navigationTitle("Quick add")
      #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
      #endif
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save", action: save)
            .disabled(firstError != nil)
            .accessibilityHint(firstError ?? "Save this transaction")
        }
      }
    }
  }

  /// Sheet content without navigation chrome, for the screenshot harness
  /// (`ImageRenderer` cannot host `NavigationStack` or `ScrollView`).
  /// Public for the harness only — the app always presents `body`.
  public var sheetContent: some View {
    sheetColumn
      .padding()
  }

  private var sheetColumn: some View {
    VStack(spacing: 16) {
      amountHeader
      keypad
      categoryGrid
      detailFields
      if let firstError {
        Text(firstError)
          .font(.footnote)
          .foregroundStyle(.secondary)
          .accessibilityLabel("Cannot save yet: \(firstError)")
      }
      if celebratedWin {
        winCard
      }
    }
  }

  // MARK: Sections

  private var amountHeader: some View {
    VStack(spacing: 4) {
      TextField("What was it? (e.g. Coffee)", text: $payee)
        .font(.headline)
        .multilineTextAlignment(.center)
        .accessibilityLabel("Payee")
        .accessibilityHint("Who you paid, e.g. Coffee")
      Text(Money.string(cents: cents))
        .font(.system(size: amountSize, weight: .bold, design: .rounded))
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(0.5)
        .accessibilityLabel("Amount, \(Money.string(cents: cents))")
      Text("Today · \(accountName)")
        .font(.caption)
        .foregroundStyle(.secondary)
        .accessibilityLabel("Date today, account \(accountName)")
    }
    .frame(maxWidth: .infinity)
  }

  private var accountName: String {
    if let id = accountID, let nick = store.account(id: id)?.nickname { return nick }
    return "No account"
  }

  private var keypad: some View {
    let rows = [["1", "2", "3"], ["4", "5", "6"], ["7", "8", "9"], ["00", "0", "<"]]
    return VStack(spacing: 8) {
      ForEach(0..<rows.count, id: \.self) { r in
        HStack(spacing: 8) {
          ForEach(rows[r], id: \.self) { key in
            Button {
              digitCents = quickAddKeypadAppend(current: digitCents, key: key)
            } label: {
              Text(key == "<" ? "⌫" : key)
                .font(.title2)
                .monospacedDigit()
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(
                  RoundedRectangle(cornerRadius: 12)
                    .fill(Color.secondary.opacity(0.12))
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(key == "<" ? "Delete digit" : "Digit \(key)")
          }
        }
      }
    }
    .accessibilityLabel("Amount keypad")
  }

  private var categoryGrid: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Budget item")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      if orderedEntries.isEmpty {
        Text("No categories yet — add some in the Budget tab first.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      } else {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
          ForEach(orderedEntries, id: \.category.id) { entry in
            let selected = categoryID == entry.category.id
            Button {
              categoryID = entry.category.id
              if payee.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                payee = entry.category.name
              }
            } label: {
              VStack(alignment: .leading, spacing: 2) {
                Text(entry.category.name)
                  .font(.subheadline.bold())
                  .foregroundStyle(.primary)
                  .lineLimit(2)
                Text(Money.string(cents: entry.category.remaining) + " left")
                  .font(.caption)
                  .monospacedDigit()
                  .foregroundStyle(entry.category.remaining < 0 ? .red : .secondary)
              }
              .frame(maxWidth: .infinity, alignment: .leading)
              .padding(10)
              .background(
                RoundedRectangle(cornerRadius: 12)
                  .fill(selected ? Color.green.opacity(0.18) : Color.secondary.opacity(0.1))
              )
              .overlay(
                RoundedRectangle(cornerRadius: 12)
                  .stroke(selected ? Color.green : Color.clear, lineWidth: 2)
              )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
              "\(entry.category.name), \(Money.string(cents: entry.category.remaining)) left\(selected ? ", selected" : "")")
          }
        }
      }
    }
  }

  private var detailFields: some View {
    VStack(spacing: 12) {
      TextField("Note (optional)", text: $note)
        .textFieldStyle(.roundedBorder)
        .accessibilityLabel("Note, optional")
      if onMoreOptions != nil {
        Button("More options (transfer, split, check…)") {
          dismiss()
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            onMoreOptions?()
          }
        }
        .font(.footnote)
        .foregroundStyle(.blue)
        .buttonStyle(.plain)
        .accessibilityHint("Open the full entry form")
      }
    }
  }

  private var winCard: some View {
    VStack(spacing: 6) {
      if !quickAddReduceMotion() {
        ConfettiBurst()
          .frame(height: 60)
      }
      Label("Under budget 🎉", systemImage: "checkmark.circle.fill")
        .font(.headline)
        .foregroundStyle(.green)
        .accessibilityLabel("Saved. Under budget.")
    }
    .frame(maxWidth: .infinity)
    .padding()
    .background(RoundedRectangle(cornerRadius: 12).fill(Color.green.opacity(0.12)))
    .transition(.scale.combined(with: .opacity))
  }

  // MARK: Seed + save

  private func seed() {
    guard !didSeed else { return }
    didSeed = true
    accountID = store.defaultAccountID()
    if !presetPayee.isEmpty { payee = presetPayee }
    if let presetCents, presetCents > 0 { digitCents = String(min(presetCents, maxAmountCents)) }
  }

  private func save() {
    guard firstError == nil, cents > 0, let categoryID else { return }
    let remainingBefore = winCategoryRemaining ?? 0
    let trimmedPayee = payee.trimmingCharacters(in: .whitespacesAndNewlines)
    let resolvedPayee = trimmedPayee.isEmpty
      ? (store.month.groups.flatMap(\.categories).first(where: { $0.id == categoryID })?.name ?? "Expense")
      : trimmedPayee
    store.addTransaction(
      BudgetTransaction(
        date: Date(),
        payee: resolvedPayee,
        categoryID: categoryID,
        amountCents: cents,
        note: note.trimmingCharacters(in: .whitespacesAndNewlines),
        accountID: accountID
      ))
    // The win card renders inside this sheet: on a win, celebrate visibly
    // (~1.2s confetti + success haptic) before dismissing; otherwise dismiss
    // immediately with a light haptic. Haptics are gated on the actual win —
    // no success buzz for over-budget saves.
    if quickAddEnvelopeWin(remainingBefore: remainingBefore, addedCents: cents) {
      BudgetHaptics.success()
      withAnimation(quickAddReduceMotion() ? nil : .spring(response: 0.4)) {
        celebratedWin = true
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
        dismiss()
      }
    } else {
      BudgetHaptics.light()
      dismiss()
    }
  }
}
