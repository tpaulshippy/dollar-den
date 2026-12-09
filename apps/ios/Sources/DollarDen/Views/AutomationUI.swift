import Foundation
import SwiftUI

// MARK: - Automation UI (plan 02: templates, rules, schedules)
//
// Settings hosts the Rules + Templates lists; the Accounts tab hosts the
// Recurring rail (upcoming/due/missed); transactions gain a "Create rule"
// swipe; the split editor gains even/proportional distribution plus a
// full-screen editing surface. No changes to Today, the envelope grid,
// paycheck UI, import, reflect, or debt.

// MARK: - Shared pickers

/// All categories (expense + income) for rule/schedule/template pickers.
@MainActor
func allCategoryEntries(in store: BudgetStore) -> [(group: String, category: BudgetCategory)] {
  store.month.groups.flatMap { group in
    group.categories.map { (group: group.name, category: $0) }
  }
}

func isoDayString(_ date: Date) -> String {
  let parts = Calendar(identifier: .gregorian)
    .dateComponents([.year, .month, .day], from: date)
  return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
}

func dateFromISO(_ s: String) -> Date? {
  let parts = s.trimmingCharacters(in: .whitespacesAndNewlines)
    .split(separator: "-").compactMap { Int($0) }
  guard parts.count == 3 else { return nil }
  var comps = DateComponents()
  comps.year = parts[0]
  comps.month = parts[1]
  comps.day = parts[2]
  comps.hour = 12
  return Calendar(identifier: .gregorian).date(from: comps)
}

// MARK: - Rules

/// Settings entry: live rules with stage badges + add/edit/delete.
public struct RulesSection: View {
  @ObservedObject var store: BudgetStore

  public init(store: BudgetStore) { self.store = store }

  public var body: some View {
    Section("Rules") {
      if store.liveRules.isEmpty {
        Text("No rules yet — rules file transactions automatically (rename merchants, set categories, split leftovers).")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      ForEach(store.liveRules) { rule in
        NavigationLink {
          RuleEditorSheet(store: store, initial: rule, isNew: false)
        } label: {
          HStack {
            Text(rule.name)
            Spacer()
            Text(stageLabel(rule.stage))
              .font(.caption2.bold())
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(
                RoundedRectangle(cornerRadius: 6)
                  .fill(stageTint(rule.stage).opacity(0.15))
              )
              .foregroundStyle(stageTint(rule.stage))
              .accessibilityLabel("Stage \(stageLabel(rule.stage))")
          }
        }
      }
      NavigationLink {
        RuleEditorSheet(
          store: store,
          initial: BudgetRule(name: "", stage: .standard),
          isNew: true)
      } label: {
        Label("Add rule", systemImage: "plus")
      }
    }
  }

  private func stageLabel(_ stage: RuleStage) -> String {
    switch stage {
    case .pre: return "Before"
    case .standard: return "Default"
    case .post: return "After"
    }
  }

  private func stageTint(_ stage: RuleStage) -> Color {
    switch stage {
    case .pre: return .orange
    case .standard: return .secondary
    case .post: return .blue
    }
  }
}

public struct RuleEditorSheet: View {
  @ObservedObject var store: BudgetStore
  @State private var draft: BudgetRule
  private var isNew: Bool
  /// True when presented in a sheet (own NavigationStack) rather than pushed:
  /// shows Cancel/Save toolbar items. Push destinations keep the nav-bar back
  /// button + the in-Form save/delete buttons.
  private var isModal: Bool
  @State private var confirmingDelete = false
  @Environment(\.dismiss) private var dismiss

  public init(store: BudgetStore, initial: BudgetRule, isNew: Bool, isModal: Bool = false) {
    self.store = store
    _draft = State(initialValue: initial)
    self.isNew = isNew
    self.isModal = isModal
  }

  private var trimmedName: String {
    draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var hasConditions: Bool { !draft.conditions.isEmpty }

  private var isValid: Bool {
    !trimmedName.isEmpty && hasConditions && !draft.actions.isEmpty
  }

  /// Recent transactions the Matches preview evaluates against.
  private var recentTransactions: [BudgetTransaction] {
    Array(store.aliveTransactions.suffix(50))
  }

  private var matchSamples: [BudgetTransaction] {
    guard hasConditions else { return [] }
    let context = store.ruleContext()
    return recentTransactions.filter {
      RuleEngine.matches($0, rule: draft, context: context)
    }.prefix(3).map { $0 }
  }

  private var matchCount: Int {
    guard hasConditions else { return 0 }
    let context = store.ruleContext()
    return recentTransactions.filter {
      RuleEngine.matches($0, rule: draft, context: context)
    }.count
  }

  private var saveDisabled: Bool {
    guard isValid else { return true }
    // A rule matching nothing recent would never fire — require the author
    // to loosen a condition instead of saving a dead rule.
    return hasConditions && matchCount == 0
  }

  private func save() {
    if isNew {
      _ = store.addRule(draft)
    } else {
      store.updateRule(draft)
    }
    dismiss()
  }

  public var body: some View {
    Form {
      if isNew {
        Section {
          Text("Prefilled from a transaction — review the conditions and actions below, then save.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      }
      Section("Rule") {
        TextField("Name", text: $draft.name)
        Picker("Stage", selection: $draft.stage) {
          Text("Before (raw import text)").tag(RuleStage.pre)
          Text("Default").tag(RuleStage.standard)
          Text("After").tag(RuleStage.post)
        }
        Picker("Match", selection: $draft.conditionsOp) {
          Text("All conditions").tag(RuleConditionsOp.all)
          Text("Any condition").tag(RuleConditionsOp.any)
        }
        .pickerStyle(.segmented)
      }
      Section {
        ForEach(draft.conditions.indices, id: \.self) { i in
          ConditionRow(
            store: store,
            condition: Binding(
              get: { draft.conditions[i] },
              set: { draft.conditions[i] = $0 }))
        }
        .onDelete { draft.conditions.remove(atOffsets: $0) }
        Button {
          draft.conditions.append(RuleCondition(
            field: .importedPayee, op: .is, value: ""))
        } label: {
          Label("Add condition", systemImage: "plus.circle")
        }
        if !hasConditions {
          Text("Add at least one condition — a rule with no conditions would match every transaction.")
            .font(.footnote)
            .foregroundStyle(.red)
        }
      } header: {
        Text("When")
      }
      Section("Matches") {
        if !hasConditions {
          Text("Add a condition above to see which recent transactions this rule would file.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        } else if matchCount == 0 {
          Text("No recent transactions match — this rule would never fire. Loosen a condition before saving.")
            .font(.footnote)
            .foregroundStyle(.red)
        } else {
          Text("Matches \(matchCount) of \(recentTransactions.count) recent transactions.")
            .font(.footnote)
            .foregroundStyle(.secondary)
          ForEach(matchSamples) { tx in
            HStack {
              Text(tx.payee)
                .font(.subheadline)
              Spacer()
              Text(Money.string(cents: tx.amountCents))
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            }
          }
          if matchCount > 20 {
            Text("Broad rule — double-check it won't refile unrelated spending.")
              .font(.footnote)
              .foregroundStyle(.orange)
          }
        }
      }
      Section("Then") {
        ForEach(draft.actions.indices, id: \.self) { i in
          ActionRow(
            store: store,
            action: Binding(
              get: { draft.actions[i] },
              set: { draft.actions[i] = $0 }))
        }
        .onDelete { draft.actions.remove(atOffsets: $0) }
        Button {
          draft.actions.append(RuleAction(kind: .setCategory))
        } label: {
          Label("Add action", systemImage: "plus.circle")
        }
      }
      Section {
        Button(isNew ? "Add rule" : "Save rule", action: save)
          .disabled(saveDisabled)
        if !isNew {
          Button("Delete rule", role: .destructive) {
            confirmingDelete = true
          }
        }
      }
    }
    .navigationTitle(isNew ? "New rule" : "Edit rule")
    .inlineNavTitle()
    .confirmationDialog(
      "Delete this rule?", isPresented: $confirmingDelete,
      titleVisibility: .visible
    ) {
      Button("Delete rule", role: .destructive) {
        store.deleteRule(id: draft.id)
        dismiss()
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("“\(trimmedName)” will stop filing transactions. This cannot be undone.")
    }
    .toolbar {
      if isModal {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save", action: save)
            .disabled(saveDisabled)
        }
      }
    }
  }
}

private struct ConditionRow: View {
  @ObservedObject var store: BudgetStore
  @Binding var condition: RuleCondition

  private var ops: [RuleConditionOp] {
    switch condition.field {
    case .importedPayee, .payee, .notes, .categoryGroup:
      return [.is, .isNot, .contains, .notOneOf, .matches]
    case .tags:
      return [.hasTags, .contains, .is, .isNot, .notOneOf]
    case .account, .category:
      return [.is, .isNot, .notOneOf]
    case .date:
      return [.is, .isNot, .gt, .gte, .lt, .lte, .between]
    case .amount, .inflow, .outflow:
      return [.is, .isNot, .gt, .gte, .lt, .lte, .between]
    case .cleared:
      return [.is, .isNot]
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Picker("Field", selection: $condition.field) {
          ForEach(RuleField.allCases, id: \.self) { f in
            Text(fieldLabel(f)).tag(f)
          }
        }
        .pickerStyle(.menu)
        Picker("Operator", selection: $condition.op) {
          ForEach(ops, id: \.self) { o in Text(opLabel(o)).tag(o) }
        }
        .pickerStyle(.menu)
        .accessibilityLabel("Operator")
        .onChange(of: condition.field) { _, _ in
          if !ops.contains(condition.op) { condition.op = ops.first ?? .is }
        }
      }
      conditionValueControl
      if condition.op == .matches {
        Text("Regular expression, e.g. ^AMZN.*MARKETPLACE.")
          .font(.caption)
          .foregroundStyle(.secondary)
        if !condition.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          !isValidRegex(condition.value)
        {
          Text("That pattern doesn't compile — fix it before saving.")
            .font(.caption)
            .foregroundStyle(.red)
        }
      }
      if condition.field == .inflow {
        Text("Inflow = money in: income-group credits and transfer in-legs.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      if condition.field == .outflow {
        Text("Outflow = money out: positive spend outside income groups.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
    .padding(.vertical, 4)
  }

  @ViewBuilder
  private var conditionValueControl: some View {
    switch condition.field {
    case .category:
      Picker("Category", selection: $condition.value) {
        Text("No category").tag("")
        ForEach(allCategoryEntries(in: store), id: \.category.id) { entry in
          Text("\(entry.group) · \(entry.category.name)")
            .tag(entry.category.id.uuidString)
        }
      }
      .pickerStyle(.menu)
    case .account:
      Picker("Account", selection: $condition.value) {
        Text("No account").tag("")
        ForEach(store.accounts.filter { !$0.tombstone }) { account in
          Text(account.nickname).tag(account.id.uuidString)
        }
      }
      .pickerStyle(.menu)
    case .cleared:
      Picker("Cleared", selection: $condition.value) {
        Text("Cleared").tag("true")
        Text("Pending").tag("false")
      }
      .pickerStyle(.segmented)
    case .amount, .inflow, .outflow:
      TextField("Dollars", text: $condition.value)
        .textFieldStyle(.roundedBorder)
        .decimalKeyboard()
      Text("Amount in dollars, e.g. 25.00.")
        .font(.caption)
        .foregroundStyle(.secondary)
      if condition.op == .between {
        TextField("To", text: Binding(
          get: { condition.value2 ?? "" },
          set: { condition.value2 = $0 }))
          .textFieldStyle(.roundedBorder)
          .decimalKeyboard()
      }
    case .date:
      TextField("Date (YYYY-MM-DD)", text: $condition.value)
        .textFieldStyle(.roundedBorder)
      if condition.op == .between {
        TextField("To (YYYY-MM-DD)", text: Binding(
          get: { condition.value2 ?? "" },
          set: { condition.value2 = $0 }))
          .textFieldStyle(.roundedBorder)
      }
    default:
      TextField(condition.field == .tags ? "Tag (without #)" : "Value", text: $condition.value)
        .textFieldStyle(.roundedBorder)
      if condition.op == .between {
        TextField("To", text: Binding(
          get: { condition.value2 ?? "" },
          set: { condition.value2 = $0 }))
          .textFieldStyle(.roundedBorder)
      }
    }
  }

  private func isValidRegex(_ pattern: String) -> Bool {
    (try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])) != nil
  }

  private func opLabel(_ o: RuleConditionOp) -> String {
    switch o {
    case .is: return "is"
    case .isNot: return "is not"
    case .contains: return "contains"
    case .notOneOf: return "is none of"
    case .matches: return "matches regex"
    case .between: return "between"
    case .gt: return "more than"
    case .gte: return "at least"
    case .lt: return "less than"
    case .lte: return "at most"
    case .hasTags: return "has tag"
    }
  }

  private func fieldLabel(_ f: RuleField) -> String {
    switch f {
    case .importedPayee: return "Imported name"
    case .payee: return "Payee"
    case .account: return "Account"
    case .category: return "Category"
    case .categoryGroup: return "Group"
    case .date: return "Date"
    case .notes: return "Notes"
    case .tags: return "Tag"
    case .amount: return "Amount"
    case .inflow: return "Inflow"
    case .outflow: return "Outflow"
    case .cleared: return "Cleared"
    }
  }
}

private struct ActionRow: View {
  @ObservedObject var store: BudgetStore
  @Binding var action: RuleAction

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Picker("Action", selection: $action.kind) {
        Text("Set category").tag(RuleActionKind.setCategory)
        Text("Set payee").tag(RuleActionKind.setPayee)
        Text("Set account").tag(RuleActionKind.setAccount)
        Text("Set notes").tag(RuleActionKind.setNotes)
        Text("Prepend notes").tag(RuleActionKind.prependNotes)
        Text("Append notes").tag(RuleActionKind.appendNotes)
        Text("Set cleared").tag(RuleActionKind.setCleared)
        Text("Set date").tag(RuleActionKind.setDate)
        Text("Set split amount").tag(RuleActionKind.setSplitAmount)
        Text("Link schedule").tag(RuleActionKind.linkSchedule)
      }
      .pickerStyle(.menu)
      actionValueControl
    }
    .padding(.vertical, 4)
  }

  @ViewBuilder
  private var actionValueControl: some View {
    switch action.kind {
    case .setCategory:
      Picker("Category", selection: Binding(
        get: { action.value ?? "" },
        set: { action.value = $0 }))
      {
        Text("Choose item").tag("")
        ForEach(allCategoryEntries(in: store), id: \.category.id) { entry in
          Text("\(entry.group) · \(entry.category.name)")
            .tag(entry.category.id.uuidString)
        }
      }
      .pickerStyle(.menu)
    case .setAccount:
      Picker("Account", selection: Binding(
        get: { action.value ?? "" },
        set: { action.value = $0 }))
      {
        Text("No account").tag("")
        ForEach(store.accounts.filter { !$0.tombstone }) { account in
          Text(account.nickname).tag(account.id.uuidString)
        }
      }
      .pickerStyle(.menu)
    case .setPayee:
      TextField("Payee name", text: Binding(
        get: { action.value ?? "" },
        set: { action.value = $0 }))
        .textFieldStyle(.roundedBorder)
    case .setNotes, .prependNotes, .appendNotes:
      TextField("Text", text: Binding(
        get: { action.value ?? "" },
        set: { action.value = $0 }))
        .textFieldStyle(.roundedBorder)
    case .setCleared:
      Picker("Cleared", selection: Binding(
        get: { action.value ?? "true" },
        set: { action.value = $0 }))
      {
        Text("Cleared").tag("true")
        Text("Pending").tag("false")
      }
      .pickerStyle(.segmented)
    case .setDate:
      DatePicker(
        "Date",
        selection: Binding(
          get: { dateFromISO(action.value ?? "") ?? Date() },
          set: { action.value = isoDayString($0) }),
        displayedComponents: .date)
      Text("The transaction's date moves to the day you pick.")
        .font(.caption)
        .foregroundStyle(.secondary)
    case .linkSchedule:
      Picker("Schedule", selection: Binding(
        get: { action.value ?? "" },
        set: { action.value = $0 }))
      {
        Text("Choose schedule").tag("")
        ForEach(store.liveSchedules) { s in
          Text(s.name).tag(s.id.uuidString)
        }
      }
      .pickerStyle(.menu)
    case .setSplitAmount:
      Picker("Split category", selection: Binding(
        get: { action.value ?? "" },
        set: { action.value = $0 }))
      {
        Text("Choose item").tag("")
        ForEach(allCategoryEntries(in: store), id: \.category.id) { entry in
          Text("\(entry.group) · \(entry.category.name)")
            .tag(entry.category.id.uuidString)
        }
      }
      .pickerStyle(.menu)
      Picker("Mode", selection: Binding(
        get: { action.splitMode ?? .fixed },
        set: { action.splitMode = $0 }))
      {
        Text("Fixed").tag(SplitAmountMode.fixed)
        Text("Percent").tag(SplitAmountMode.percent)
        Text("Formula").tag(SplitAmountMode.formula)
        Text("Remainder").tag(SplitAmountMode.remainder)
      }
      .pickerStyle(.segmented)
      if action.splitMode != .remainder {
        if action.splitMode == .formula {
          TextField("Formula on total (e.g. total * 0.5)", text: Binding(
            get: { action.formula ?? "" },
            set: { action.formula = $0 }))
            .textFieldStyle(.roundedBorder)
          Text("Formula on the transaction total in cents — numbers, total, + − × ÷ and parentheses only.")
            .font(.caption)
            .foregroundStyle(.secondary)
        } else {
          TextField(
            action.splitMode == .percent ? "Percent (0–100)" : "Dollars of the transaction total",
            text: splitAmountText)
            .textFieldStyle(.roundedBorder)
            .decimalKeyboard()
          if splitAmountInvalid {
            Text("Enter a number zero or greater.")
              .font(.caption)
              .foregroundStyle(.red)
          }
          Text(splitModeHelp(action.splitMode ?? .fixed))
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      } else {
        Text("Gets whatever is left after the other split rows.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
  }

  /// Split amount as editable text: dollars for fixed (parsed through
  /// `centsFromDollars` like every other amount field), whole numbers for
  /// percent. The engine keeps storing integer cents/percent.
  private var splitAmountText: Binding<String> {
    Binding(
      get: {
        if action.splitMode == .percent {
          return action.amount.map(String.init) ?? ""
        }
        return action.amount.map(dollarsText) ?? ""
      },
      set: {
        if action.splitMode == .percent {
          let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
          action.amount = trimmed.isEmpty ? nil : Int(trimmed)
        } else {
          action.amount = $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? nil : centsFromDollars($0)
        }
      })
  }

  private var splitAmountInvalid: Bool {
    if action.splitMode == .percent {
      guard let n = action.amount else { return true }
      return n < 0
    }
    return action.amount == nil
  }

  private func splitModeHelp(_ mode: SplitAmountMode) -> String {
    switch mode {
    case .fixed:
      return "Fixed dollars of the transaction total for this category."
    case .percent:
      return "Percent of the transaction total (whole number, e.g. 50 for half)."
    case .formula:
      return "Formula on the transaction total."
    case .remainder:
      return "Gets whatever is left."
    }
  }
}

// MARK: - Templates

/// Settings entry: one collapsed row into the dedicated templates list.
/// The per-category editors live one level down so Settings never blows up
/// to dozens of rows.
public struct TemplatesSection: View {
  @ObservedObject var store: BudgetStore

  public init(store: BudgetStore) { self.store = store }

  private var budgetedCount: Int {
    store.month.groups.flatMap(\.categories).filter {
      !TemplateParser.parse(note: $0.goalDef).isEmpty
    }.count
  }

  private var totalCount: Int {
    store.month.groups.flatMap(\.categories).count
  }

  public var body: some View {
    Section("Templates") {
      NavigationLink {
        TemplatesListView(store: store)
      } label: {
        HStack {
          Text("Templates")
          Spacer()
          Text("\(budgetedCount) of \(totalCount) budgeted")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
      .accessibilityLabel("Templates, \(budgetedCount) of \(totalCount) categories budgeted")
      .accessibilityHint("Show the per-category template list")
    }
  }
}

/// Grouped, searchable template list: one row per category with live
/// template state. Per-category editors push one more level down.
public struct TemplatesListView: View {
  @ObservedObject var store: BudgetStore
  @State private var searchText = ""

  public init(store: BudgetStore) { self.store = store }

  private var filteredGroups: [(group: CategoryGroup, categories: [BudgetCategory])] {
    let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    return store.month.groups.compactMap { group in
      let cats = group.categories.filter { category in
        query.isEmpty
          || category.name.localizedCaseInsensitiveContains(query)
      }
      return cats.isEmpty ? nil : (group, cats)
    }
  }

  private var budgetedCount: Int {
    store.month.groups.flatMap(\.categories).filter {
      !TemplateParser.parse(note: $0.goalDef).isEmpty
    }.count
  }

  private var totalCount: Int {
    store.month.groups.flatMap(\.categories).count
  }

  public var body: some View {
    List {
      Section {
        Text("\(budgetedCount) of \(totalCount) categories budgeted. Templates fill planned amounts from #template notes — preview the diff before applying.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      ForEach(filteredGroups, id: \.group.id) { entry in
        Section(entry.group.name) {
          ForEach(entry.categories) { category in
            NavigationLink {
              TemplateEditorSheet(store: store, categoryID: category.id)
            } label: {
              templateRow(for: category)
            }
          }
        }
      }
    }
    .searchable(text: $searchText, prompt: "Category")
    .navigationTitle("Templates")
    .inlineNavTitle()
  }

  private func templateRow(for category: BudgetCategory) -> some View {
    HStack {
      VStack(alignment: .leading, spacing: 2) {
        Text(category.name)
        if !TemplateParser.checkSyntax(note: category.goalDef).isEmpty {
          Text("Needs attention")
            .font(.caption2.bold())
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.red.opacity(0.15)))
            .foregroundStyle(.red)
            .accessibilityLabel("Needs attention: template has a syntax error")
        }
      }
      Spacer()
      let count = TemplateParser.parse(note: category.goalDef).count
      if count > 0 {
        Text("\(count) template\(count == 1 ? "" : "s")")
          .font(.caption)
          .foregroundStyle(.secondary)
      } else {
        Text("No template")
          .font(.caption)
          .foregroundStyle(.tertiary)
      }
    }
  }
}

public struct TemplateEditorSheet: View {
  @ObservedObject var store: BudgetStore
  private var categoryID: UUID
  @State private var note: String
  @State private var mode: TemplateApplyMode = .applyOnlyZeros
  @State private var appliedMessage: String?
  @Environment(\.dismiss) private var dismiss

  public init(store: BudgetStore, categoryID: UUID) {
    self.store = store
    self.categoryID = categoryID
    _note = State(initialValue: store.month.groups.flatMap(\.categories)
      .first(where: { $0.id == categoryID })?.goalDef ?? "")
  }

  private var category: BudgetCategory? {
    store.month.groups.flatMap(\.categories).first(where: { $0.id == categoryID })
  }

  private var issues: [TemplateSyntaxIssue] {
    TemplateParser.checkSyntax(note: note)
  }

  private var preview: [TemplateAssignment] {
    store.templateAssignments(mode: mode)
      .filter { $0.categoryID == categoryID }
  }

  public var body: some View {
    Form {
      Section("Template note") {
        TextEditor(text: $note)
          .frame(minHeight: 120)
          .font(.body.monospaced())
        Text("#template 50 · up to 300 · repeat every 2 weeks starting 2025-01-04 · by 2025-12 · schedule NAME · average 3 months · copy from 12 months ago · 10% of all income · remainder 2 up to 40")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      if !issues.isEmpty {
        Section("Syntax") {
          ForEach(issues.indices, id: \.self) { i in
            Text("Line \(issues[i].line): \(issues[i].message)")
              .font(.footnote)
              .foregroundStyle(.red)
          }
        }
      }
      Section {
        Picker("Mode", selection: $mode) {
          Text("Fill empty only").tag(TemplateApplyMode.applyOnlyZeros)
          Text("Overwrite").tag(TemplateApplyMode.overwrite)
        }
        .pickerStyle(.segmented)
        Text("Only this category's planned amount changes — nothing else is touched.")
          .font(.caption)
          .foregroundStyle(.secondary)
      } header: {
        Text("Apply mode")
      }
      Section("Preview") {
        if let row = preview.first {
          HStack {
            Text(category?.name ?? "")
            Spacer()
            Text("\(Money.string(cents: row.previousPlanned)) → \(Money.string(cents: row.proposed))")
              .monospacedDigit()
          }
          if row.wasClamped {
            Text("Clamped: not enough funds left (priority rule never overdraws).")
              .font(.footnote)
              .foregroundStyle(.orange)
          }
          if row.delta == 0 {
            Text("No change.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        } else {
          Text("No template parsed — nothing to apply.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      }
      Section {
        Button("Save note") {
          store.setGoalDef(categoryID: categoryID, note: note)
          dismiss()
        }
        Button("Save & apply") {
          store.setGoalDef(categoryID: categoryID, note: note)
          let rows = store.templateAssignments(mode: mode)
            .filter { $0.categoryID == categoryID }
          let changed = store.applyTemplates(rows)
          // Stays on the sheet so the result is visible (dismissing here
          // destroyed the message before it ever rendered).
          appliedMessage = changed > 0
            ? "Applied — planned amount updated." : "Saved (no planned change)."
        }
        .disabled(!issues.isEmpty)
        if let appliedMessage {
          Text(appliedMessage)
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      }
    }
    .navigationTitle("Template")
    .inlineNavTitle()
  }
}

// MARK: - Schedules rail

/// Accounts-tab rail: due/missed/upcoming schedules + add/edit.
public struct SchedulesRailCard: View {
  @ObservedObject var store: BudgetStore
  @State private var editing: RecurSchedule?
  @State private var showingNew = false

  public init(store: BudgetStore) { self.store = store }

  public var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Label("Recurring", systemImage: "repeat")
          .font(.headline)
        Spacer()
        Button { showingNew = true } label: {
          Label("Add", systemImage: "plus.circle")
        }
        .buttonStyle(.plain)
        .font(.footnote.bold())
        .foregroundStyle(.green)
      }
      let rows = store.scheduleStatuses()
      if rows.isEmpty {
        Text("No recurring schedules — add one for rent, subscriptions, or paychecks.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      } else {
        ForEach(rows, id: \.schedule.id) { entry in
          Button { editing = entry.schedule } label: {
            scheduleRow(entry.schedule, status: entry.status)
          }
          .buttonStyle(.plain)
        }
      }
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.secondary.opacity(0.12)))
    .sheet(isPresented: $showingNew) {
      NavigationStack {
        ScheduleEditorSheet(
          store: store,
          initial: RecurSchedule(name: "", start: Date()),
          isNew: true,
          isModal: true)
      }
    }
    .sheet(item: $editing) { schedule in
      NavigationStack {
        ScheduleEditorSheet(store: store, initial: schedule, isNew: false, isModal: true)
      }
    }
  }

  private func scheduleRow(_ s: RecurSchedule, status: ScheduleStatus) -> some View {
    HStack {
      Circle()
        .fill(statusColor(status))
        .frame(width: 8, height: 8)
      VStack(alignment: .leading, spacing: 2) {
        Text(s.name)
          .font(.subheadline.bold())
        HStack(spacing: 4) {
          Text(statusLabel(status))
          Text("·")
          Text(s.nextDate, style: .date)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
      }
      Spacer()
      Text(Money.string(cents: s.amountCents))
        .font(.subheadline)
        .monospacedDigit()
    }
    .accessibilityLabel("\(s.name), \(Money.string(cents: s.amountCents)), \(statusLabel(status)) \(s.nextDate.formatted(date: .abbreviated, time: .omitted))")
  }

  private func statusColor(_ status: ScheduleStatus) -> Color {
    switch status {
    case .upcoming: return .secondary
    case .due: return .orange
    case .missed: return .red
    }
  }

  private func statusLabel(_ status: ScheduleStatus) -> String {
    switch status {
    case .upcoming: return "Upcoming"
    case .due: return "Due"
    case .missed: return "Missed"
    }
  }
}

public struct ScheduleEditorSheet: View {
  @ObservedObject var store: BudgetStore
  @State private var draft: RecurSchedule
  @State private var amountText: String
  @State private var useEndDate = false
  @State private var useMaxCount = false
  private var isNew: Bool
  private var isModal: Bool
  @State private var confirmingDelete = false
  @Environment(\.dismiss) private var dismiss

  public init(store: BudgetStore, initial: RecurSchedule, isNew: Bool, isModal: Bool = false) {
    self.store = store
    _draft = State(initialValue: initial)
    _amountText = State(initialValue: dollarsText(cents: initial.amountCents))
    _useEndDate = State(initialValue: initial.endDate != nil)
    _useMaxCount = State(initialValue: initial.maxOccurrences != nil)
    self.isNew = isNew
    self.isModal = isModal
  }

  private var parsedAmount: Int? {
    guard let cents = centsFromDollars(amountText), cents >= 0 else { return nil }
    return cents
  }

  private var isValid: Bool {
    !draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && parsedAmount != nil
  }

  public var body: some View {
    Form {
      Section("Schedule") {
        TextField("Name", text: $draft.name)
        TextField("Amount", text: $amountText)
          .decimalKeyboard()
        Picker("Repeats", selection: $draft.frequency) {
          Text("Weekly").tag(RecurFrequency.weekly)
          Text("Every 2 weeks").tag(RecurFrequency.biweekly)
          Text("Monthly").tag(RecurFrequency.monthly)
          Text("Quarterly").tag(RecurFrequency.quarterly)
          Text("Yearly").tag(RecurFrequency.yearly)
        }
        Stepper("Every \(draft.interval) period\(draft.interval == 1 ? "" : "s")", value: $draft.interval, in: 1...12)
        DatePicker("Starts", selection: $draft.start, displayedComponents: .date)
        Toggle("Skip weekends (post Friday)", isOn: $draft.skipWeekend)
        Toggle("Auto-post transaction", isOn: $draft.postsTransaction)
      }
      Section("Category & account") {
        Picker("Category", selection: Binding(
          get: { draft.categoryID?.uuidString ?? "" },
          set: { draft.categoryID = $0.isEmpty ? nil : UUID(uuidString: $0) }))
        {
          Text("None").tag("")
          ForEach(allCategoryEntries(in: store), id: \.category.id) { entry in
            Text("\(entry.group) · \(entry.category.name)")
              .tag(entry.category.id.uuidString)
          }
        }
        Picker("Account", selection: Binding(
          get: { draft.accountID?.uuidString ?? "" },
          set: { draft.accountID = $0.isEmpty ? nil : UUID(uuidString: $0) }))
        {
          Text("None").tag("")
          ForEach(store.accounts.filter { !$0.tombstone }) { account in
            Text(account.nickname).tag(account.id.uuidString)
          }
        }
      }
      Section("Next occurrence") {
        DatePicker(
          "Next", selection: $draft.nextDate, displayedComponents: .date)
        Button("Skip next (snooze one occurrence)") {
          // Advance the pointer without posting — the skipped occurrence
          // never backfills.
          var skipped = draft
          skipped.advance()
          draft.nextDate = skipped.nextDate
        }
        Text("Missed months fast-forward here automatically on open — skipping is only for one-offs.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      Section("Ends") {        Toggle("End date", isOn: $useEndDate)
        if useEndDate {
          DatePicker(
            "Ends",
            selection: Binding(
              get: { draft.endDate ?? Date() },
              set: { draft.endDate = $0 }),
            displayedComponents: .date)
        }
        Toggle("After N postings", isOn: $useMaxCount)
        if useMaxCount {
          Stepper(
            "\(draft.maxOccurrences ?? 12) postings",
            value: Binding(
              get: { draft.maxOccurrences ?? 12 },
              set: { draft.maxOccurrences = $0 }),
            in: 1...360)
        }
      }
      Section {
        Button(isNew ? "Add schedule" : "Save schedule", action: save)
          .disabled(!isValid)
        if !isNew {
          Button("Delete schedule", role: .destructive) {
            confirmingDelete = true
          }
        }
      }
    }
    .navigationTitle(isNew ? "New schedule" : "Edit schedule")
    .inlineNavTitle()
    .onChange(of: useEndDate) { _, on in
      // Default the end to one step past the next occurrence so flipping the
      // toggle on never starts at today (which could already be exhausted).
      if on, draft.endDate == nil {
        var stepped = draft
        stepped.advance()
        draft.endDate = stepped.nextDate
      }
    }
    .confirmationDialog(
      "Delete this schedule?", isPresented: $confirmingDelete,
      titleVisibility: .visible
    ) {
      Button("Delete schedule", role: .destructive) {
        store.deleteSchedule(id: draft.id)
        dismiss()
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("“\(draft.name)” leaves the recurring rail. Already-posted transactions stay.")
    }
    .toolbar {
      if isModal {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save", action: save)
            .disabled(!isValid)
        }
      }
    }
  }

  private func save() {
    guard let cents = parsedAmount else { return }
    draft.amountCents = cents
    draft.endDate = useEndDate ? draft.endDate : nil
    draft.maxOccurrences = useMaxCount ? (draft.maxOccurrences ?? 12) : nil
    if isNew {
      _ = store.addSchedule(draft)
    } else {
      store.updateSchedule(draft)
    }
    dismiss()
  }
}

// MARK: - Split editor (full-screen + distribute)

/// Split editor content shared by the inline entry sheet and the full-screen
/// surface (Dime fix: tappable cards, never a clipped frame).
public struct SplitEditorContent: View {
  @Binding var rows: [SplitDraft]
  var total: Int?
  var categories: [(group: String, category: BudgetCategory)]
  /// `nil` hides the expand affordance (already full-screen).
  var onExpand: (() -> Void)?

  public init(
    rows: Binding<[SplitDraft]>, total: Int?,
    categories: [(group: String, category: BudgetCategory)],
    onExpand: (() -> Void)? = nil
  ) {
    _rows = rows
    self.total = total
    self.categories = categories
    self.onExpand = onExpand
  }

  public var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if let total, rows.count > 1 {
        HStack {
          Button("Even split") {
            let amounts = SplitDistribute.even(total: total, count: rows.count)
            for i in rows.indices {
              rows[i].amountText = dollarsText(cents: amounts[i])
            }
          }
          .buttonStyle(.plain)
          .font(.footnote.bold())
          .foregroundStyle(.blue)
          Button("Proportional") {
            let weights = rows.map { centsFromDollars($0.amountText) ?? 0 }
            let base = weights.allSatisfy { $0 == 0 }
              ? Array(repeating: 1, count: rows.count) : weights
            let amounts = SplitDistribute.proportional(total: total, weights: base)
            for i in rows.indices {
              rows[i].amountText = dollarsText(cents: amounts[i])
            }
          }
          .buttonStyle(.plain)
          .font(.footnote.bold())
          .foregroundStyle(.blue)
          Spacer()
          if let onExpand {
            Button { onExpand() } label: {
              Label("Expand", systemImage: "arrow.up.left.and.arrow.down.right")
            }
            .buttonStyle(.plain)
            .font(.footnote)
            .foregroundStyle(.secondary)
          }
        }
      }
      ForEach($rows) { $row in
        VStack(alignment: .leading, spacing: 4) {
          Picker("Item", selection: $row.categoryID) {
            Text("Choose item").tag(nil as UUID?)
            ForEach(categories, id: \.category.id) { entry in
              Text(
                entry.category.remaining < 0
                  ? "\(entry.group) · \(entry.category.name) (\(Money.string(cents: entry.category.remaining)) left)"
                  : "\(entry.group) · \(entry.category.name)"
              )
              .tag(entry.category.id as UUID?)
            }
          }
          HStack {
            TextField("Amount", text: $row.amountText)
              .decimalKeyboard()
            Button {
              rows.removeAll(where: { $0.id == row.id })
            } label: {
              Image(systemName: "minus.circle")
                .foregroundStyle(.red)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove split row")
          }
        }
        .padding(.vertical, 4)
        Divider()
      }
      Button {
        if rows.count < 20 {
          rows.append(SplitDraft())
        }
      } label: {
        Label("Add split row", systemImage: "plus.circle")
          .font(.footnote)
          .foregroundStyle(.green)
      }
      .buttonStyle(.plain)
      .disabled(rows.count >= 20)
      if let total {
        let running = splitRowsTotal(rows)
        Text(
          running == total
            ? "Splits total \(Money.string(cents: running)) ✓"
            : "Splits total \(Money.string(cents: running)) — needs \(Money.string(cents: total))."
        )
        .font(.footnote)
        .monospacedDigit()
        .foregroundStyle(running == total ? .green : .orange)
      }
    }
  }
}
