import Foundation
import SwiftUI

#if canImport(UIKit)
  import UIKit
#elseif canImport(AppKit)
  import AppKit
#endif

// MARK: - Document import pieces (statement / pay stub / screenshot)
//
// The document half of ImportFlowView: the reconciliation panel that sits
// above the preview rows, the "See what it read" disclosure, and the
// per-row fix-up sheet. Everything here is presentation only — parsing
// and dedupe stay in StatementKit / ImportKit, and extraction stays in
// DocumentTextExtractor (called off the main thread by the flow).
//
// Copy rule for this file: warm and plain, short sentences, no jargon in
// the primary UI. "Scanned" and "on this device" are fine; the reading
// technology's name is not something a person needs spelled out here.

// MARK: - Reconciliation panel

/// "Is this what the statement says, and do the rows add up?" — the kind
/// in plain words, the printed header summary, one line per check, then
/// the parser's notes. A mismatch never blocks the import; it asks the
/// person to look before they tap Import.
public struct DocumentReconciliationPanel: View {
  public var result: DocumentImportResult

  public init(result: DocumentImportResult) {
    self.result = result
  }

  public var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(alignment: .top, spacing: 10) {
        Image(systemName: kindIcon)
          .font(.title3)
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          Text(kindTitle)
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
          Text(kindSubtitle)
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      }

      if result.hasMismatch {
        // Orange rides on the icon + tint only; the words stay .primary.
        // Orange text on a 12% orange fill fails contrast for small text
        // in light mode (house pattern: TrustStates/ErrorState).
        HStack(alignment: .top, spacing: 8) {
          Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(.orange)
            .accessibilityHidden(true)
          Text(
            hasChangedRowNote
              ? "A total below didn't match in the original read. You've changed a row since — the totals still describe that first read."
              : "Please check the amounts before importing — a total below doesn't match. You can still import if you're sure.")
            .font(.footnote.bold())
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
          RoundedRectangle(cornerRadius: 10)
            .fill(Color.orange.opacity(0.12))
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
          hasChangedRowNote
            ? "Warning: a total didn't match in the original read. You've changed a row since."
            : "Warning: please check the amounts before importing. A total doesn't match. You can still import if you're sure.")
      }

      if hasHeaderSummary {
        Divider()
        VStack(alignment: .leading, spacing: 6) {
          Text("On the statement")
            .font(.subheadline.bold())
            .accessibilityAddTraits(.isHeader)
          headerRow("Previous balance", result.header.previousBalanceCents)
          headerRow("Purchases", result.header.purchasesCents)
          // Payments/credits are stored signed (negative = money in, the
          // statement's own convention); as labeled amounts they read as
          // magnitudes — "Payments $500.00", not "Payments −$500.00".
          headerRow("Payments", result.header.paymentsCents.map(abs))
          headerRow("Credits", result.header.creditsCents.map(abs))
          headerRow("New balance", result.header.newBalanceCents)
        }
      }

      if !result.checks.isEmpty {
        Divider()
        VStack(alignment: .leading, spacing: 10) {
          Text("Do the rows add up?")
            .font(.subheadline.bold())
            .accessibilityAddTraits(.isHeader)
          ForEach(result.checks.indices, id: \.self) { i in
            checkRow(result.checks[i])
          }
        }
      }

      if !result.notes.isEmpty {
        Divider()
        VStack(alignment: .leading, spacing: 6) {
          ForEach(result.notes.indices, id: \.self) { i in
            Text(displayNote(result.notes[i]))
              .font(.footnote)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
      }
    }
    .accessibilityElement(children: .contain)
  }

  /// True once the flow has appended its "you changed a row" note: the
  /// checks are a snapshot of the original read, so the banner should
  /// say so instead of contradicting the fix in the present tense.
  private var hasChangedRowNote: Bool {
    result.notes.contains { $0.hasPrefix("You changed a row") }
  }

  // MARK: Kind words

  private var kindTitle: String {
    switch result.kind {
    case .statement: return "Statement"
    case .paystub: return "Pay stub"
    case .activityList: return "Screenshot activity"
    case .unknown: return "Document"
    }
  }

  private var kindSubtitle: String {
    switch result.kind {
    case .statement:
      return "Here's what the statement says, and whether the rows add up."
    case .paystub:
      return result.rows.count > 1
        ? "One paycheck split across accounts, as read from the document."
        : "One paycheck, as read from the document."
    case .activityList:
      return "Activity as it appeared on screen."
    case .unknown:
      return "We found the words, but no transactions yet."
    }
  }

  private var kindIcon: String {
    switch result.kind {
    case .statement: return "doc.text"
    case .paystub: return "doc.plaintext"
    case .activityList: return "iphone"
    case .unknown: return "doc.questionmark"
    }
  }

  // MARK: Header summary

  private var hasHeaderSummary: Bool {
    let h = result.header
    return h.previousBalanceCents != nil || h.purchasesCents != nil
      || h.paymentsCents != nil || h.creditsCents != nil
      || h.newBalanceCents != nil
  }

  @ViewBuilder
  private func headerRow(_ label: String, _ cents: Int?) -> some View {
    if let cents {
      HStack {
        Text(label)
          .font(.subheadline)
          .foregroundStyle(.secondary)
        Spacer()
        Text(Money.string(cents: cents))
          .font(.subheadline)
          .monospacedDigit()
      }
      .accessibilityElement(children: .combine)
      .accessibilityLabel("\(label), \(Money.string(cents: cents))")
    }
  }

  // MARK: Checks

  /// One reconciliation line. The state never rides on color alone: a
  /// match says so in words, a mismatch says "doesn't match", and a
  /// total the document never printed says it couldn't be checked.
  private func checkRow(_ check: StatementCheck) -> some View {
    let icon: String
    let tint: Color
    let detail: String
    if check.isMismatch {
      icon = "exclamationmark.triangle.fill"
      tint = .orange
      detail =
        "Printed \(Money.string(cents: check.printedCents ?? 0)), read \(Money.string(cents: check.parsedCents)) — doesn't match. Please check the amounts."
    } else if check.printedCents != nil, check.matches {
      icon = "checkmark.circle.fill"
      tint = .green
      // Equality checks say "matches". The pay-stub check is an inequality
      // (net pay must not exceed gross), so unequal amounts that pass must
      // not claim to match — the label above already states the test.
      if check.printedCents == check.parsedCents {
        detail =
          "Printed \(Money.string(cents: check.printedCents ?? 0)), read \(Money.string(cents: check.parsedCents)) — matches."
      } else {
        detail =
          "Printed \(Money.string(cents: check.printedCents ?? 0)), read \(Money.string(cents: check.parsedCents)) — this looks right."
      }
    } else {
      icon = "circle.dashed"
      tint = .secondary
      detail =
        "Read \(Money.string(cents: check.parsedCents)). The document didn't print a total to check against."
    }
    return HStack(alignment: .top, spacing: 8) {
      Image(systemName: icon)
        .foregroundStyle(tint)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 1) {
        Text(check.label)
          .font(.subheadline)
        Text(detail)
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel("\(check.label). \(detail)")
  }

  /// Parser notes are written for people, but keep the reading
  /// technology's name out of the primary UI ("scanned" says it plainly).
  private func displayNote(_ note: String) -> String {
    note
      .replacingOccurrences(of: "on-device OCR", with: "on-device scanning")
      .replacingOccurrences(of: "OCR", with: "scanning")
  }
}

// MARK: - "See what it read" disclosure

/// Collapsible raw text, exactly as read. Selectable, monospaced, in its
/// own scroll area, with a Copy button — and labelled as staying on this
/// device, because that's the whole point of reading it here.
public struct DocumentReadTextDisclosure: View {
  public var text: String
  @State private var expanded = false
  @State private var copied = false
  @State private var copyResetTask: Task<Void, Never>? = nil
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  public init(text: String, expanded: Bool = false) {
    self.text = text
    _expanded = State(initialValue: expanded)
  }

  public var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Button {
        expanded.toggle()
      } label: {
        HStack {
          Text("See what it read")
            .font(.subheadline.bold())
          Spacer()
          Image(systemName: expanded ? "chevron.up" : "chevron.down")
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel("See what it read")
      .accessibilityValue(expanded ? "Expanded" : "Collapsed")
      .accessibilityHint(
        expanded
          ? "Hide the text read from your document"
          : "Show the text read from your document. It stays on this device.")

      if expanded {
        Text("This is the text read on this device. Nothing here was sent anywhere.")
          .font(.footnote)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)

        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          Text("No text came through for this one.")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.vertical, 8)
        } else {
          // No container label/hint on the ScrollView: under container
          // semantics VoiceOver would hear the label instead of the text
          // (the whole point of this disclosure is proofreading the read).
          // The footnote above already carries the context.
          ScrollView(.vertical) {
            Text(text)
              .font(.system(.caption, design: .monospaced))
              .frame(maxWidth: .infinity, alignment: .leading)
              .padding(10)
              .textSelection(.enabled)
          }
          .frame(height: dynamicTypeSize.isAccessibilitySize ? 360 : 240)
          .background(
            RoundedRectangle(cornerRadius: 10)
              .fill(Color.denCardSubtle)
          )

          Button {
            copyTextToPasteboard(text)
            copied = true
            announceAccessibility("Copied")
            copyResetTask?.cancel()
            copyResetTask = Task {
              try? await Task.sleep(nanoseconds: 2_000_000_000)
              if !Task.isCancelled { copied = false }
            }
          } label: {
            Label(
              copied ? "Copied" : "Copy text",
              systemImage: copied ? "checkmark" : "doc.on.doc")
              .font(.footnote.bold())
              .frame(minHeight: 44)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .foregroundStyle(copied ? .green : .blue)
          .accessibilityLabel("Copy text")
          .accessibilityValue(copied ? "Copied" : "")
          .accessibilityHint(
            copied
              ? "Copied to the clipboard"
              : "Copies the text read from your document")
        }
      }
    }
    .accessibilityElement(children: .contain)
    .onDisappear { copyResetTask?.cancel() }
  }
}

/// One-shot VoiceOver announcement (house pattern). No-op off iOS.
func announceAccessibility(_ message: String) {
  #if canImport(UIKit)
    UIAccessibility.post(notification: .announcement, argument: message)
  #endif
}

/// Clipboard write without a third-party helper: UIKit on iOS, AppKit on
/// macOS (the SwiftPM macOS build has no UIKit).
func copyTextToPasteboard(_ text: String) {
  #if canImport(UIKit)
    UIPasteboard.general.string = text
  #elseif canImport(AppKit)
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    pasteboard.setString(text, forType: .string)
  #endif
}

// MARK: - Per-row fix-up (document imports only)

/// Fix one misread row before it commits: name, amount (money out /
/// money in, magnitude edited like the entry sheet), and date. The row
/// keeps its identity; the caller rebuilds its bank id from the corrected
/// fields and carries include/exclude + dedupe state across, then
/// reclassifies after saving.
public struct ImportedRowEditSheet: View {
  public var row: ImportedRow
  public var accounts: [Account]
  public var onSave: (ImportedRow) -> Void
  @Environment(\.dismiss) private var dismiss

  @State private var payee: String
  @State private var date: Date
  @State private var amountText: String
  @State private var isMoneyIn: Bool
  @State private var selectedAccountID: UUID?
  /// Initial picker selection for a hinted leg: the row's account when
  /// it is among `accounts`, else the first account.
  private let initialSelectedAccountID: UUID?

  /// The deposit-account picker only applies to a hinted leg when the
  /// caller supplied accounts to choose from.
  private var showsDepositAccountPicker: Bool {
    row.accountHint != nil && !accounts.isEmpty
  }

  private enum Field {
    case payee, amount
  }

  @FocusState private var focus: Field?

  /// Unsaved corrections exist: a swipe-to-dismiss must not silently
  /// discard them (Cancel stays the explicit exit).
  private var isDirty: Bool {
    payee.trimmingCharacters(in: .whitespacesAndNewlines) != row.payee
      || CSVParser.dayPrecision(date) != CSVParser.dayPrecision(row.date)
      || amountCents != abs(row.amountCents)
      || isMoneyIn != (row.amountCents < 0)
      || (showsDepositAccountPicker && selectedAccountID != initialSelectedAccountID)
  }

  /// The row exactly as read, shown read-only so clearing a field never
  /// destroys the only copy of what the document said.
  private var asReadText: String {
    "As read: \(row.payee) · \(row.amountCents < 0 ? "money in" : "money out") "
      + "\(Money.string(cents: abs(row.amountCents))) · "
      + "\(row.date.formatted(.dateTime.month(.abbreviated).day().year()))"
  }

  public init(
    row: ImportedRow, accounts: [Account] = [],
    onSave: @escaping (ImportedRow) -> Void
  ) {
    self.row = row
    self.accounts = accounts
    self.onSave = onSave
    _payee = State(initialValue: row.payee)
    _date = State(initialValue: row.date)
    _amountText = State(initialValue: dollarsText(cents: abs(row.amountCents)))
    // Imported rows are signed: negative = money in, positive = money out.
    _isMoneyIn = State(initialValue: row.amountCents < 0)
    // Keep the row's own account even when it is not in `accounts`
    // (closed mid-flow): the picker then shows no selection instead
    // of silently re-routing an amount-only fix to the first account.
    let initialAccountID = row.accountID ?? accounts.first?.id
    initialSelectedAccountID = initialAccountID
    _selectedAccountID = State(initialValue: initialAccountID)
  }

  private var amountCents: Int? {
    guard let cents = centsFromDollars(amountText), cents > 0 else { return nil }
    return cents
  }

  private var firstError: String? {
    if payee.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return "Give this a name."
    }
    if amountCents == nil {
      return "Enter an amount greater than zero."
    }
    return nil
  }

  public var body: some View {
    NavigationStack {
      Form {
        Section {
          Text(asReadText)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        Section("Name and date") {
          TextField("Payee name", text: $payee)
            .focused($focus, equals: .payee)
            .onSubmit { focus = .amount }
            .accessibilityLabel("Payee name")
          DatePicker("Date", selection: $date, displayedComponents: .date)
            .accessibilityLabel("Date")
        }
        Section("Amount") {
          Picker("Type", selection: $isMoneyIn) {
            Text("Money out").tag(false)
            Text("Money in").tag(true)
          }
          .pickerStyle(.segmented)
          .accessibilityLabel("Money out or money in")
          TextField("Amount", text: $amountText)
            .focused($focus, equals: .amount)
            .onSubmit { focus = nil }
            .decimalKeyboard()
            .monospacedDigit()
            .accessibilityLabel("Amount")
          Text(isMoneyIn ? "Money in — this will import as income." : "Money out — this will import as spending.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        if showsDepositAccountPicker, let hint = row.accountHint {
          Section("Deposit account") {
            Picker("Account", selection: $selectedAccountID) {
              ForEach(accounts) { acct in
                Text(acct.nickname).tag(acct.id as UUID?)
              }
            }
            .accessibilityLabel("Deposit account")
            Text("The stub says: \(hint)")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        }
        Section {
          Text("Fix anything that was misread. We'll check this row against what you already have again, then you can import.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        if let error = firstError {
          Section {
            Text(error)
              .font(.footnote)
              .foregroundStyle(.red)
              .accessibilityLabel("Cannot save yet: \(error)")
          }
        }
      }
      .navigationTitle("Fix this row")
      .denFullCard()
      .interactiveDismissDisabled(isDirty)
      .scrollDismissesKeyboard(.interactively)
      .onAppear { focus = .payee }
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save", action: save)
            .disabled(firstError != nil)
            .accessibilityHint(
              firstError.map { "Cannot save yet: \($0)" }
                ?? "Saves your fix and checks the row again")
        }
        #if os(iOS)
          // The decimal pad has no Done key; without this the amount
          // keyboard can only be dismissed by tapping another field.
          ToolbarItemGroup(placement: .keyboard) {
            Spacer()
            Button("Done") { focus = nil }
          }
        #endif
      }
    }
  }

  private func save() {
    guard let cents = amountCents else { return }
    var updated = row
    updated.payee = payee.trimmingCharacters(in: .whitespacesAndNewlines)
    updated.date = CSVParser.dayPrecision(date)
    updated.amountCents = isMoneyIn ? -cents : cents
    if showsDepositAccountPicker {
      updated.accountID = selectedAccountID
    }
    onSave(updated)
    dismiss()
  }
}
