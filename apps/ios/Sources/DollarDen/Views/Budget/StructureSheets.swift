import Foundation
import SwiftUI

#if canImport(UIKit)
  import UIKit
#endif

// MARK: - Budget structure sheets (plan 11 §4.2–4.3)
//
// Add/rename/move/delete for groups and categories, plus the budget-item
// detail sheet (On hand hero, activity, footer). All writes go through
// the plan-11 store CRUD (offline-first + `.structure` envelope); delete
// undo is view-level state restored via the store's restore APIs.

/// Lightweight haptic helper (plan 11 §4.4): success on cover, light on
/// destructive confirms. No-ops off-iOS (macOS previews/tests).
public enum BudgetHaptics {
  public static func success() {
    #if canImport(UIKit)
      UINotificationFeedbackGenerator().notificationOccurred(.success)
    #endif
  }

  public static func light() {
    #if canImport(UIKit)
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
    #endif
  }
}

// MARK: Add group

public struct AddGroupSheet: View {
  @ObservedObject var store: BudgetStore
  @Environment(\.dismiss) private var dismiss
  @State private var name = ""

  public init(store: BudgetStore) {
    self.store = store
  }

  private var trimmed: String {
    name.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Generic adders stay out of the Income group (its categories back
  /// paycheck expectations via the Add-income flow).
  private var targetGroups: [CategoryGroup] {
    store.month.groups.filter { !$0.isIncomeGroup }
  }

  private var error: String? {
    if trimmed.isEmpty { return nil }
    if CategoryGroup.isIncomeGroupName(trimmed),
      store.month.groups.contains(where: \.isIncomeGroup)
    {
      return "There is already an Income group — add your category there instead."
    }
    return nil
  }

  public var body: some View {
    NavigationStack {
      Form {
        Section("Group name") {
          TextField("e.g. Giving", text: $name)
            .accessibilityLabel("Group name")
          if let error {
            Text(error)
              .font(.footnote)
              .foregroundStyle(.red)
          }
        }
        Section {
          Text("Groups organize your plan — add categories inside each group next.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      }
      .navigationTitle("Add group")
      .denFullCard()
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Add") {
            if store.addGroup(name: trimmed) != nil {
              BudgetHaptics.light()
              dismiss()
            }
          }
          .disabled(trimmed.isEmpty || error != nil)
        }
      }
    }
  }
}

// MARK: Add category

public struct AddCategorySheet: View {
  @ObservedObject var store: BudgetStore
  public var initialGroupID: UUID?
  @Environment(\.dismiss) private var dismiss
  @State private var groupID: UUID?
  @State private var name = ""
  @State private var plannedText = ""
  /// Optional identity (salvaged from #10): emoji is never required.
  @State private var emojiText = ""
  @State private var colorHex: String?

  public init(store: BudgetStore, initialGroupID: UUID? = nil) {
    self.store = store
    self.initialGroupID = initialGroupID
    self._groupID = State(initialValue: initialGroupID)
  }

  private var trimmed: String {
    name.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Generic adders stay out of the Income group (its categories back
  /// paycheck expectations via the Add-income flow).
  private var targetGroups: [CategoryGroup] {
    store.month.groups.filter { !$0.isIncomeGroup }
  }

  private var plannedCents: Int? {
    let t = plannedText.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.isEmpty { return 0 }
    return centsFromDollars(t)
  }

  public var body: some View {
    NavigationStack {
      Form {
        Section("Group") {
          if targetGroups.isEmpty {
            Text("No groups yet — add a group first.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          } else {
            Picker("Group", selection: $groupID) {
              Text("Choose a group").tag(nil as UUID?)
              ForEach(targetGroups) { group in
                Text(group.name)
                  .lineLimit(1)
                  .truncationMode(.tail)
                  .tag(group.id as UUID?)
              }
            }
            #if os(iOS)
              .pickerStyle(.navigationLink)
            #endif
          }
        }
        Section("Category") {
          TextField("e.g. Groceries", text: $name)
            .accessibilityLabel("Category name")
          MoneyField(
            label: "Planned amount", text: $plannedText, allowZero: true)
        }
        Section("Identity (optional)") {
          TextField("Emoji (optional)", text: $emojiText)
            .accessibilityLabel("Category emoji, optional")
            .onChange(of: emojiText) { _, new in
              let clamped = CategoryIdentity.normalizeEmoji(new) ?? ""
              if clamped != new { emojiText = clamped }
            }
          IdentityColorPicker(selection: $colorHex)
        }
      }
      .navigationTitle("Add category")
      .denFullCard()
      .onAppear {
        if groupID == nil {
          let fallback = targetGroups.first(where: { $0.id == initialGroupID })
            ?? targetGroups.first
          groupID = fallback?.id
        }
      }
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Add") {
            guard let groupID, !trimmed.isEmpty else { return }
            if store.addCategory(
              groupID: groupID, name: trimmed, planned: plannedCents ?? 0,
              emoji: emojiText, colorHex: colorHex) != nil
            {
              BudgetHaptics.light()
              dismiss()
            }
          }
          .disabled(groupID == nil || trimmed.isEmpty || plannedCents == nil)
        }
      }
    }
  }
}

// MARK: Rename (group, category, or institution). `allowBlank` clears to
// "" (institution); names stay non-blank by default. `validate` surfaces an
// inline error for names the store would silently refuse (e.g. renaming
// toward "Income" while another income group exists) — Save stays off
// instead of no-op'ing on tap.
public struct RenameSheet: View {
  public var title: String
  public var initialName: String
  public var allowBlank: Bool
  public var onSave: (String) -> Void
  public var validate: ((String) -> String?)?
  @Environment(\.dismiss) private var dismiss
  @State private var name: String

  public init(
    title: String, initialName: String, allowBlank: Bool = false,
    onSave: @escaping (String) -> Void,
    validate: ((String) -> String?)? = nil
  ) {
    self.title = title
    self.initialName = initialName
    self.allowBlank = allowBlank
    self.onSave = onSave
    self.validate = validate
    self._name = State(initialValue: initialName)
  }

  private var trimmed: String {
    name.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var validationError: String? {
    validate?(trimmed)
  }

  public var body: some View {
    NavigationStack {
      Form {
        Section("Name") {
          TextField("Name", text: $name)
            .accessibilityLabel(title)
          if let validationError {
            Text(validationError)
              .font(.footnote)
              .foregroundStyle(.red)
          }
        }
      }
      .navigationTitle(title)
      .denFullCard()
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") {
            if trimmed != initialName || (allowBlank && trimmed.isEmpty) {
              onSave(trimmed)
            }
            dismiss()
          }
          .disabled(
            !allowBlank && trimmed.isEmpty || validationError != nil)
        }
      }
    }
  }
}

// MARK: Budget-item detail

/// Budget-item detail sheet (plan 11 §2): On hand hero, spent-of-planned,
/// due-date chip for funds, fund toggle entry, activity this month
/// (actuals, incl. split children) with a spent footer, and manage actions
/// (rename, hide/unhide, delete with confirm).
public struct BudgetItemDetailSheet: View {
  @ObservedObject var store: BudgetStore
  public var categoryID: UUID
  public var onDelete: ((BudgetCategory) -> Void)?
  @Environment(\.dismiss) private var dismiss
  @State private var renaming = false
  @State private var confirmingDelete = false
  @State private var showFundDetails = false
  /// Identity editor state (salvaged from #10): seeded from the category on
  /// appear, saved explicitly via "Save identity".
  @State private var identityEmoji = ""
  @State private var identityColor: String?
  @AppStorage("dd.discreetAmounts") private var discreet = false

  public init(
    store: BudgetStore, categoryID: UUID,
    onDelete: ((BudgetCategory) -> Void)? = nil
  ) {
    self.store = store
    self.categoryID = categoryID
    self.onDelete = onDelete
  }

  private var category: BudgetCategory? {
    store.month.groups.flatMap(\.categories).first(where: { $0.id == categoryID })
  }

  private var groupName: String? {
    store.month.groups.first(where: { group in
      group.categories.contains(where: { $0.id == categoryID })
    })?.name
  }

  private var activity: [BudgetTransaction] {
    store.transactions.filter { tx in
      guard tx.deletedAt == nil, !tx.isOpeningBalance, tx.transferID == nil else {
        return false
      }
      if tx.categoryID == categoryID { return true }
      return tx.splits?.contains(where: { $0.categoryID == categoryID }) == true
    }.sorted(by: { $0.date > $1.date })
  }

  /// Trashed (restorable) rows referencing this category. The Activity list
  /// shows live rows only while the footer (`spent`) stays historical — so
  /// when live activity is empty but trashed rows exist, say so instead of
  /// claiming nothing happened.
  private var trashedActivityCount: Int {
    store.trashedTransactions.filter { tx in
      if tx.categoryID == categoryID { return true }
      return tx.splits?.contains(where: { $0.categoryID == categoryID }) == true
    }.count
  }

  private func activityAmount(_ tx: BudgetTransaction) -> Int {
    if let splits = tx.splits, !splits.isEmpty {
      return splits.filter { $0.categoryID == categoryID }.reduce(0) {
        $0 + $1.amountCents
      }
    }
    return tx.amountCents
  }

  public var body: some View {
    NavigationStack {
      Group {
        if let category {
          detailForm(category)
        } else {
          Text("This budget item no longer exists.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      }
      .navigationTitle(category?.name ?? "Budget item")
      .denFullCard()
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Done") { dismiss() }
        }
      }
      .sheet(isPresented: $renaming) {
        if let category {
          RenameSheet(title: "Rename category", initialName: category.name) { newName in
            store.renameCategory(id: category.id, name: newName)
          }
        }
      }
      .sheet(isPresented: $showFundDetails) {
        FundDetailsSheet(store: store, categoryID: categoryID)
      }
      .confirmationDialog(
        "Delete this category?",
        isPresented: $confirmingDelete,
        titleVisibility: .visible
      ) {
        Button("Delete category", role: .destructive) {
          if let category {
            BudgetHaptics.light()
            onDelete?(category)
            store.deleteCategory(id: category.id)
            dismiss()
          }
        }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text(
          "Planned money for this category returns to Ready to place. Past transactions keep their history."
        )
      }
    }
  }

  private func detailForm(_ category: BudgetCategory) -> some View {
    let progress =
      category.planned > 0
      ? Double(category.spent) / Double(category.planned) : 0
    let fund = store.fundState(for: category.id)
    return Form {
      Section {
        VStack(alignment: .leading, spacing: 4) {
          Text("On hand")
            .font(.caption)
            .foregroundStyle(.secondary)
          Text(Money.string(cents: category.remaining))
            .font(.largeTitle.bold())
            .monospacedDigit()
            .foregroundStyle(category.isOverspent ? .red : .primary)
          Text(
            "\(Money.string(cents: category.spent)) spent of \(Money.string(cents: category.planned)) planned"
          )
          .font(.footnote)
          .monospacedDigit()
          .foregroundStyle(.secondary)
          BudgetProgressBar(
            progress: progress,
            tint: category.isOverspent ? .red : .green
          )
          .accessibilityLabel(
            "Spent \(Money.string(cents: category.spent)) of \(Money.string(cents: category.planned)) planned"
          )
        }
        .padding(.vertical, 4)
      }
      if let groupName {
        Section("Group") {
          HStack {
            Label("Group", systemImage: "folder")
            Spacer()
            Text(groupName)
              .foregroundStyle(.secondary)
          }
        }
      }
      if let fund, fund.isAlive {
        Section("Fund") {
          HStack {
            Label("Current vs Target", systemImage: "star.circle")
            Spacer()
            Text(
              "\(Money.string(cents: category.remaining)) of \(fund.targetAmount.map { Money.string(cents: $0) } ?? "no target")"
            )
            .monospacedDigit()
            .foregroundStyle(.secondary)
          }
          if let due = fund.dueDate {
            HStack {
              Label("Due", systemImage: "calendar")
              Spacer()
              Text(due.formatted(.dateTime.month(.abbreviated).day().year()))
                .foregroundStyle(.secondary)
            }
          }
          Button("Fund details") { showFundDetails = true }
            .foregroundStyle(.green)
            .buttonStyle(.plain)
        }
      } else {
        Section("Fund") {
          Button("Make this a fund") { showFundDetails = true }
            .foregroundStyle(.green)
            .buttonStyle(.plain)
          Text("Funds track Current vs Target for saving goals.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      }
      Section("Activity This Month") {
        if activity.isEmpty {
          if trashedActivityCount > 0 {
            Text("Only trashed rows mention this category — restore them from Trash to see them here. The spent total below still counts their history.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          } else {
            Text("No spending yet — transactions in this category appear here.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        } else {
          ForEach(activity) { tx in
            HStack {
              VStack(alignment: .leading, spacing: 1) {
                Text(tx.payee)
                  .font(.subheadline)
                Text(tx.date.formatted(.dateTime.month(.abbreviated).day()))
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
              Spacer()
              Text(discreetAmount(Money.string(cents: activityAmount(tx)), redacted: discreet))
                .font(.subheadline)
                .monospacedDigit()
            }
            .accessibilityLabel(
              "\(tx.payee), \(Money.string(cents: activityAmount(tx)))")
          }
        }
      }
      Section {
        HStack {
          Text("Spent total")
            .font(.subheadline.bold())
          Spacer()
          Text(discreetAmount(Money.string(cents: category.spent), redacted: discreet))
            .font(.subheadline.bold())
            .monospacedDigit()
            .foregroundStyle(category.isOverspent ? .red : .primary)
        }
        .accessibilityLabel(
          "Spent total, \(Money.string(cents: category.spent))")
      }
      Section("Identity") {
        if store.isClosed {
          Label("This month is locked — reopen it to change identity.", systemImage: "lock.fill")
            .font(.footnote)
            .foregroundStyle(.secondary)
        } else {
          TextField("Emoji (optional)", text: $identityEmoji)
            .accessibilityLabel("Category emoji, optional")
            .onChange(of: identityEmoji) { _, new in
              let clamped = CategoryIdentity.normalizeEmoji(new) ?? ""
              if clamped != new { identityEmoji = clamped }
            }
          IdentityColorPicker(selection: $identityColor)
          Button("Save identity") {
            store.setCategoryIdentity(
              id: category.id, emoji: identityEmoji, colorHex: identityColor)
          }
          .buttonStyle(.bordered)
          .foregroundStyle(.green)
          .frame(minHeight: 44)
          .disabled(identityEmoji == (category.emoji ?? "") && identityColor == category.colorHex)
          .accessibilityHint("Save the emoji and color for \(category.name)")
        }
      }
      .onAppear {
        identityEmoji = category.emoji ?? ""
        identityColor = category.colorHex
      }
      Section("Manage") {
        if store.isClosed {
          Label("This month is locked — reopen it to rename, hide, or delete.", systemImage: "lock.fill")
            .font(.footnote)
            .foregroundStyle(.secondary)
        } else {
          Button("Rename") { renaming = true }
            .buttonStyle(.plain)
          Button(category.isHidden ? "Unhide" : "Hide") {
            store.setCategoryHidden(id: category.id, hidden: !category.isHidden)
          }
          .buttonStyle(.plain)
          if category.isHidden {
            Text("Hidden categories stay in totals and appear in a Hidden section.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          } else {
            Text(
              "Hiding warns but allows a nonzero balance — the row moves to a Hidden section."
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
          }
          Button("Delete", role: .destructive) { confirmingDelete = true }
            .buttonStyle(.plain)
        }
      }
    }
  }
}

// MARK: Identity color picker

/// Small curated palette (salvaged from #10, plan 03): one-tap color dots
/// plus a "Default" reset. Never required — categories read fine in green.
public struct IdentityColorPicker: View {
  @Binding public var selection: String?

  public init(selection: Binding<String?>) {
    self._selection = selection
  }

  public var body: some View {
    LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 12)], spacing: 12) {
      Button {
        selection = nil
      } label: {
        ZStack {
          Circle()
            .strokeBorder(Color.secondary, lineWidth: 1)
            .frame(width: 28, height: 28)
          if selection == nil {
            Image(systemName: "checkmark")
              .font(.caption.bold())
              .foregroundStyle(.secondary)
          }
        }
      }
      .frame(width: 44, height: 44)
      .contentShape(Rectangle())
      .buttonStyle(.plain)
      .accessibilityLabel("Default color")
      ForEach(Array(CategoryIdentity.palette.enumerated()), id: \.element) { item in
        Button {
          selection = item.element
        } label: {
          ZStack {
            Circle()
              .fill(CategoryIdentity.color(hex: item.element))
              .frame(width: 28, height: 28)
            if selection?.uppercased() == item.element {
              Image(systemName: "checkmark")
                .font(.caption.bold())
                .foregroundStyle(CategoryIdentity.isLight(hex: item.element) ? .black : .white)
            }
          }
        }
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
        .buttonStyle(.plain)
        .accessibilityLabel("Color \(item.offset + 1) of 11")
      }
    }
    .padding(.vertical, 4)
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Category color")
  }
}

// MARK: - True-expense autopilot (plan 01 §4, pure client)

#if canImport(UserNotifications)
  import UserNotifications
#endif

/// Local-only nudge helper (plan 01 §4): true-expense countdown reminders
/// ride `UNUserNotificationCenter` — no server, no new envelope. Best-effort:
/// denied permission or missing notification support skips silently.
public enum TrueExpenseNudge {
  /// Stable identifier per category (one pending nudge per bill at a time).
  public static func identifier(for categoryID: UUID) -> String {
    "true-expense-\(categoryID.uuidString)"
  }

  public static func schedule(
    categoryID: UUID, categoryName: String, dueDate: Date, monthlyCents: Int
  ) {
    #if canImport(UserNotifications)
      let center = UNUserNotificationCenter.current()
      // Cancel-before-schedule: re-saving a bill replaces its nudge instead
      // of stacking duplicates.
      center.removePendingNotificationRequests(withIdentifiers: [identifier(for: categoryID)])
      center.getNotificationSettings { settings in
        guard settings.authorizationStatus == .authorized else { return }
        let content = UNMutableNotificationContent()
        content.title = "\(categoryName) due soon"
        content.body =
          "Set aside \(Money.string(cents: monthlyCents)) — due \(dueDate.formatted(.dateTime.month(.abbreviated).day()))."
        content.sound = .default
        var comps = Calendar.current.dateComponents(
          [.year, .month, .day], from: dueDate.addingTimeInterval(-7 * 24 * 3600))
        comps.hour = 9
        guard let fire = Calendar.current.date(from: comps), fire > Date() else {
          return
        }
        let trigger = UNCalendarNotificationTrigger(
          dateMatching: Calendar.current.dateComponents(
            [.year, .month, .day, .hour], from: fire),
          repeats: false)
        let request = UNNotificationRequest(
          identifier: identifier(for: categoryID),
          content: content, trigger: trigger)
        center.add(request)
      }
    #endif
  }

  public static func requestPermission() {
    #if canImport(UserNotifications)
      UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) {
        _, _ in
      }
    #endif
  }
}

/// Testable true-expense math (plan 01 §4): the monthly need for a total over
/// N months, rounded UP so the goal always fully funds on time ($720/6mo →
/// $120/mo; $1000/6mo → $16,667/mo… i.e. 16667¢ — ceiling never under-funds).
/// Internal for `@testable` coverage; the sheet calls through.
public enum TrueExpenseMath {
  public static func monthlyNeed(totalCents: Int, months: Int) -> Int? {
    guard totalCents > 0, months >= 1, months <= 60 else { return nil }
    return (totalCents + months - 1) / months
  }
}

/// True-expense input (plan 01 §4): `$720 / 6mo car insurance due Jun` →
/// auto-creates the `$120/mo` plan (planned amount + fund target + due date
/// via the existing fund APIs) with a countdown and a local nudge.
///
/// No new envelope or model field: the target rides `FundState`
/// (`targetAmount`/`dueDate`) and the monthly need rides the category's
/// `planned` amount — both pre-existing, month-scoped, LWW-convergent.
public struct TrueExpenseSheet: View {
  @ObservedObject var store: BudgetStore
  @Environment(\.dismiss) private var dismiss
  @State private var categoryID: UUID?
  @State private var totalText = ""
  @State private var monthsText = "6"
  @State private var dueDate = Calendar.current.date(
    byAdding: .month, value: 6, to: Date()) ?? Date()
  @State private var confirmingOverwrite = false

  public init(store: BudgetStore) {
    self.store = store
  }

  private var expenseCategories: [BudgetCategory] {
    store.month.groups.filter { !$0.isIncomeGroup }.flatMap(\.categories)
  }

  private var totalCents: Int? {
    guard let cents = centsFromDollars(totalText), cents > 0 else { return nil }
    return cents
  }

  private var months: Int? {
    guard let n = Int(monthsText.trimmingCharacters(in: .whitespacesAndNewlines)),
      n >= 1, n <= 60
    else { return nil }
    return n
  }

  /// Monthly need, rounded UP so the goal is always fully funded on time
  /// ($720/6mo → $120/mo; $1000/6mo → $166.67/mo). Through `TrueExpenseMath`
  /// so tests cover the production path.
  private var monthlyCents: Int? {
    guard let total = totalCents, let n = months else { return nil }
    return TrueExpenseMath.monthlyNeed(totalCents: total, months: n)
  }

  private var daysLeft: Int? {
    let days = Calendar.current.dateComponents(
      [.day], from: Calendar.current.startOfDay(for: Date()),
      to: Calendar.current.startOfDay(for: dueDate)).day
    return days
  }

  private var countdown: String? {
    guard let days = daysLeft else { return nil }
    if days < 0 { return "overdue" }
    if days == 0 { return "due today" }
    if days == 1 { return "due tomorrow" }
    return "due in \(days) days"
  }

  public var body: some View {
    NavigationStack {
      Form {
        Section("Bill") {
          if expenseCategories.isEmpty {
            Text("No categories yet — add a category first, then spread its bill.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          } else {
            Picker("Category", selection: $categoryID) {
              Text("Choose a category").tag(nil as UUID?)
              ForEach(expenseCategories) { cat in
                Text(cat.name).tag(cat.id as UUID?)
              }
            }
            .accessibilityLabel("Bill category")
          }
          MoneyField(label: "Total amount", text: $totalText, allowZero: false)
          TextField("Months to save (1–60)", text: $monthsText)
            .integerKeyboard()
            .accessibilityLabel("Months to save, 1 to 60")
          DatePicker("Due date", selection: $dueDate, displayedComponents: .date)
            .accessibilityLabel("Bill due date")
        }
        if let monthly = monthlyCents, let countdown {
          Section("Plan") {
            HStack {
              Text("Set aside each month")
              Spacer()
              Text(Money.string(cents: monthly))
                .font(.headline)
                .monospacedDigit()
            }
            .accessibilityLabel(
              "Set aside \(Money.string(cents: monthly)) each month")
            Text("\(countdown) · \(dueDate.formatted(.dateTime.month(.wide).day().year()))")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        }
        Section {
          Text("Saving a little each month beats a surprise bill. We set the monthly plan + goal + due date, and nudge you a week before it's due (on this device only).")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      }
      .navigationTitle("True expense")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") {
            guard let categoryID, totalCents != nil,
              monthlyCents != nil
            else { return }
            guard !store.isClosed else { dismiss(); return }
            // Never silently clobber an existing plan: a nonzero planned
            // amount that differs from the computed need asks first
            // (replace vs add to what's there).
            if let current = expenseCategories.first(where: { $0.id == categoryID }),
              current.planned > 0, current.planned != monthlyCents
            {
              confirmingOverwrite = true
            } else {
              save(replacingPlanned: true)
            }
          }
          .disabled(
            categoryID == nil || monthlyCents == nil || store.isClosed)
        }
      }
      .confirmationDialog(
        "This category already has a plan",
        isPresented: $confirmingOverwrite,
        titleVisibility: .visible
      ) {
        Button("Replace with \(savePreview())") { save(replacingPlanned: true) }
        Button("Add to existing plan") { save(replacingPlanned: false) }
        Button("Cancel", role: .cancel) {}
      } message: {
        if let categoryID,
          let current = expenseCategories.first(where: { $0.id == categoryID }),
          let monthly = monthlyCents
        {
          Text(
            "\(current.name) already plans \(Money.string(cents: current.planned)) — the true expense needs \(Money.string(cents: monthly)) a month."
          )
        }
      }
    }
  }

  /// Save-time preview for the overwrite confirm ("Replace with $120.00").
  private func savePreview() -> String {
    monthlyCents.map { Money.string(cents: $0) } ?? "the monthly need"
  }

  /// The sheet's save path: fund target + due via `setFundState`, monthly
  /// need via `setPlanned` (replace or add to the existing plan), then the
  /// local nudge. Permission is requested here at Save time — opening the
  /// sheet never prompts.
  private func save(replacingPlanned: Bool) {
    guard let categoryID, let total = totalCents,
      let monthly = monthlyCents
    else { return }
    guard !store.isClosed else { dismiss(); return }
    TrueExpenseNudge.requestPermission()
    store.setFundState(
      categoryID: categoryID, isFund: true,
      targetAmount: total, dueDate: dueDate)
    if replacingPlanned {
      store.setPlanned(categoryID: categoryID, cents: monthly)
    } else if let current = expenseCategories.first(where: { $0.id == categoryID }) {
      store.setPlanned(categoryID: categoryID, cents: current.planned + monthly)
    }
    if let cat = expenseCategories.first(where: { $0.id == categoryID }) {
      TrueExpenseNudge.schedule(
        categoryID: categoryID, categoryName: cat.name, dueDate: dueDate,
        monthlyCents: monthly)
    }
    dismiss()
  }
}

// MARK: - Plan 01+03: paycheck timeline + balancer preview + gentle cover
//
// Allocation math lives in the store — `timelinePaychecks` /
// `timelineBills` / `autoAllocateBills` are the single source of truth
// (covered by PaycheckTimelineTests): paychecks come from
// `liveExpectations` (paycheckGroupingID-merged split deposits, held-for-
// next-month rows excluded), bills from dated fund rows + planned envelopes
// (hidden categories excluded, dead funds' due dates ignored). The timeline
// rail, per-check cards, and SafeSpend badges compose from that one
// computation; manual "move to check" picks ride view-local overrides on
// top (never written back — reopening re-auto-sorts).

/// Timeline rail + per-check cards (plan 01 §3): horizontal paycheck dots
/// connected by a rail, each card listing its bills with a SafeSpend badge.
/// Renderer-safe: plain stacks + shapes, no ScrollView (the caller scrolls).
public struct PaycheckTimelineView: View {
  @ObservedObject var store: BudgetStore
  public var onAddIncome: () -> Void
  /// View-local manual overrides (categoryID → cardID): context-menu "Move
  /// to check" picks applied on top of the store auto-allocation. Never
  /// persisted — the store re-auto-sorts on next open.
  @State private var overrides: [UUID: UUID] = [:]

  public init(store: BudgetStore, onAddIncome: @escaping () -> Void = {}) {
    self.store = store
    self.onAddIncome = onAddIncome
  }

  private var cards: [BudgetStore.PaycheckCard] { store.timelinePaychecks }

  /// Bills per card: the store auto-allocation with view-local overrides
  /// applied on top, each card's list in due order (same rule as
  /// `timelineBills`, so manual re-sorts match).
  private var billsByCard: [UUID: [BudgetStore.PaycheckBill]] {
    var out = store.autoAllocateBills()
    guard !overrides.isEmpty else { return out }
    let order = Dictionary(
      uniqueKeysWithValues: store.timelineBills.enumerated().map {
        ($0.element.categoryID, $0.offset)
      })
    for (categoryID, targetCardID) in overrides {
      guard cards.contains(where: { $0.id == targetCardID }) else { continue }
      for key in out.keys {
        out[key]?.removeAll(where: { $0.categoryID == categoryID })
      }
      if let bill = store.timelineBills.first(where: { $0.categoryID == categoryID }) {
        out[targetCardID, default: []].append(bill)
      }
    }
    for key in out.keys {
      out[key]?.sort(by: {
        (order[$0.categoryID] ?? Int.max) < (order[$1.categoryID] ?? Int.max)
      })
    }
    return out
  }

  private func safeSpend(for card: BudgetStore.PaycheckCard) -> Int {
    store.safeSpend(
      checkAmount: card.amountCents, allocatedBills: billsByCard[card.id] ?? [])
  }

  public var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Paycheck timeline, \(cards.count) paycheck\(cards.count == 1 ? "" : "s")")
        .font(.subheadline.bold())
        .accessibilityAddTraits(.isHeader)
      if cards.isEmpty {
        VStack(spacing: 8) {
          Image(systemName: "calendar.badge.clock")
            .font(.title2)
            .foregroundStyle(.secondary)
          Text("Add a paycheck to see your timeline")
            .font(.subheadline.bold())
          Text("Each check shows its bills and what's safe to spend.")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
          Button { onAddIncome() } label: {
            Label("Add income", systemImage: "plus.circle.fill")
              .font(.subheadline.bold())
          }
          .buttonStyle(.plain)
          .foregroundStyle(.green)
          .accessibilityLabel("Add income")
          .accessibilityHint("Add the first expected paycheck")
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
        .accessibilityLabel("No paychecks yet. Add a paycheck to see your timeline.")
      } else {
        safeTodayHero
        timelineRail
        ForEach(cards) { check in
          paycheckCard(check)
        }
        if !overrides.isEmpty {
          Button("Auto-sort") { overrides.removeAll() }
            .font(.footnote.bold())
            .buttonStyle(.plain)
            .foregroundStyle(.green)
            .accessibilityLabel("Auto-sort bills")
            .accessibilityHint("Clear manual moves and re-sort bills by due date")
        }
      }
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.denCard)
    )
    .accessibilityElement(children: .contain)
  }

  /// Safe-today hero: the current check's SafeSpend (remaining of this
  /// check after its bills). Same number, new label — no spend tracking per
  /// check exists, so no proration is claimed.
  @ViewBuilder
  private var safeTodayHero: some View {
    if let current = store.currentTimelineCard(),
      let safe = store.safeToday()
    {
      HStack {
        Label("Safe this check", systemImage: "checkmark.shield")
          .font(.subheadline.bold())
        Spacer()
        Text(Money.string(cents: safe))
          .font(.headline)
          .monospacedDigit()
          .foregroundStyle(safe < 0 ? .red : .green)
      }
      .accessibilityLabel(
        "Safe this check, \(Money.string(cents: safe)), \(current.name)")
    }
  }

  /// Horizontal rail: dated dots joined by a line, undated trail at the end.
  private var timelineRail: some View {
    HStack(spacing: 0) {
      ForEach(Array(cards.enumerated()), id: \.element.id) { i, check in
        VStack(spacing: 4) {
          Circle()
            .fill(safeSpend(for: check) < 0 ? Color.red : Color.green)
            .frame(width: 12, height: 12)
            .overlay(Circle().stroke(Color.primary.opacity(0.2), lineWidth: 1))
            .accessibilityHidden(true)
          Text(railLabel(check, index: i))
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .accessibilityLabel("\(check.name), safe to spend \(Money.string(cents: safeSpend(for: check)))")
        if i < cards.count - 1 {
          Rectangle()
            .fill(Color.secondary.opacity(0.4))
            .frame(height: 2)
            .padding(.bottom, 20)
            .accessibilityHidden(true)
        }
      }
    }
  }

  private func railLabel(_ check: BudgetStore.PaycheckCard, index: Int) -> String {
    if let date = check.expectedDate {
      return date.formatted(.dateTime.month(.abbreviated).day())
    }
    return "Check \(index + 1)"
  }

  private func paycheckCard(_ check: BudgetStore.PaycheckCard) -> some View {
    let bills = billsByCard[check.id] ?? []
    let allocated = bills.reduce(0) { $0 + $1.amountCents }
    let safe = safeSpend(for: check)
    return VStack(alignment: .leading, spacing: 8) {
      HStack {
        VStack(alignment: .leading, spacing: 2) {
          Text(check.name)
            .font(.subheadline.bold())
          Text(
            check.expectedDate.map { $0.formatted(.dateTime.month(.abbreviated).day()) }
              ?? "Any time this month"
          )
          .font(.caption)
          .foregroundStyle(.secondary)
        }
        Spacer()
        Text(discreetAmount(Money.string(cents: check.amountCents)))
          .font(.subheadline.bold())
          .monospacedDigit()
      }
      if bills.isEmpty {
        Text("No bills on this check — all yours to place.")
          .font(.caption)
          .foregroundStyle(.secondary)
      } else {
        ForEach(bills) { bill in
          HStack {
            Text(bill.name)
              .font(.caption)
            Spacer()
            Text(discreetAmount(Money.string(cents: bill.amountCents)))
              .font(.caption)
              .monospacedDigit()
              .foregroundStyle(.secondary)
          }
          .contextMenu {
            ForEach(cards.filter { $0.id != check.id }) { other in
              Button("Move to \(other.name)") {
                overrides[bill.categoryID] = other.id
              }
            }
          }
          .accessibilityLabel(
            "\(bill.name), \(Money.string(cents: bill.amountCents))")
          .accessibilityHint("Long-press to move this bill to another check")
        }
        Divider()
        HStack {
          Text("Bills on this check")
            .font(.caption.bold())
          Spacer()
          Text(discreetAmount(Money.string(cents: allocated)))
            .font(.caption.bold())
            .monospacedDigit()
        }
      }
      SafeSpendBadge(cents: safe)
      if safe < 0 {
        Text("Over by \(discreetAmount(Money.string(cents: -safe))) — move a bill to the next check or trim a plan.")
          .font(.caption)
          .foregroundStyle(.red)
      }
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 10)
        .fill(Color.denCard)
    )
    .accessibilityLabel(
      "\(check.name), \(Money.string(cents: check.amountCents)), bills \(Money.string(cents: allocated)), safe to spend \(Money.string(cents: safe))")
  }
}

/// Balancer preview sheet (plan 01 §2): the waterfall list with per-row
/// reasons, total, and one `Apply` that funds each row in order. Never
/// overdraws Ready to place — the preview stops at zero.
public struct BalancerPreviewSheet: View {
  @ObservedObject var store: BudgetStore
  @Environment(\.dismiss) private var dismiss
  @State private var applied = false

  public init(store: BudgetStore) {
    self.store = store
  }

  private var dues: [UUID: Date] {
    var out: [UUID: Date] = [:]
    for group in store.month.groups {
      for cat in group.categories {
        // Dead fund rows (untoggled) never drive the waterfall — same
        // isAlive rule as `timelineBills`, one rule in both paths.
        if let due = store.fundState(for: cat.id).flatMap({ $0.isAlive ? $0.dueDate : nil }) { out[cat.id] = due }
      }
    }
    return out
  }

  private var suggestions: [WaterfallSuggestion] {
    waterfallSuggestions(
      month: store.month, fundDues: dues,
      leftToAssign: EnvelopeMath.leftToAssign(store.month))
  }

  public var body: some View {
    NavigationStack {
      ScrollView {
        previewContent
      }
      .navigationTitle("Auto-Assign preview")
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("Close") { dismiss() }
          }
          ToolbarItem(placement: .confirmationAction) {
            Button(applied ? "Applied ✓" : "Apply") {
              apply()
            }
            .disabled(suggestions.isEmpty || applied || store.isClosed)
          }
        }
    }
    .denFullCard()
  }

  private func apply() {
    for row in suggestions {
      guard
        let cat = store.month.groups.flatMap(\.categories)
          .first(where: { $0.id == row.categoryID })
      else { continue }
      store.setPlanned(
        categoryID: row.categoryID, cents: cat.planned + row.cents)
    }
    BudgetHaptics.success()
    applied = true
    dismiss()
  }

  /// Preview list without navigation chrome (screenshot harness renders
  /// this; `ImageRenderer` cannot host navigation containers or `List`).
  /// Plain stacks so on-device and CPU renders match.
  public var previewContent: some View {
    Group {
      if suggestions.isEmpty {
        VStack(spacing: 8) {
          Image(systemName: "wand.and.stars")
            .font(.largeTitle)
            .foregroundStyle(.secondary)
          Text("Nothing to auto-assign")
            .font(.headline)
          Text("Ready to place is empty — or every envelope already covers its spending. Nice.")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
        .accessibilityLabel("Nothing to auto-assign")
      } else {
        VStack(alignment: .leading, spacing: 12) {
          Text("Fund each row in order — already capped at Ready to place.")
            .font(.footnote)
            .foregroundStyle(.secondary)
          ForEach(suggestions) { row in
            HStack {
              VStack(alignment: .leading, spacing: 2) {
                Text(row.name)
                  .font(.subheadline)
                Text(row.reason.label)
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
              Spacer()
              Text(discreetAmount(Money.string(cents: row.cents)))
                .font(.subheadline.bold())
                .monospacedDigit()
            }
            .accessibilityLabel("\(row.name), add \(Money.string(cents: row.cents)), \(row.reason.label)")
            Divider()
          }
          HStack {
            Text("Total")
              .font(.subheadline.bold())
            Spacer()
            Text(
              discreetAmount(
                Money.string(cents: suggestions.reduce(0) { $0 + $1.cents }))
            )
            .font(.subheadline.bold())
            .monospacedDigit()
          }
        }
      }
    }
    .padding()
  }
}

/// Gentle overspend cover sheet (plan 01 §5): "$24 over — adjust or roll
/// over?" with one-tap `Cover all from leftovers` (each gap covered from
/// the largest remaining envelopes) plus per-row Cover. Never scolding.
public struct OverspendCoverSheet: View {
  @ObservedObject var store: BudgetStore
  @Environment(\.dismiss) private var dismiss

  public init(store: BudgetStore) {
    self.store = store
  }

  private var overspent: [BudgetCategory] {
    EnvelopeMath.overspentCategories(store.month)
  }

  private var totalGap: Int {
    overspent.reduce(0) { $0 + ($1.spent - $1.planned) }
  }

  private var leftovers: [BudgetCategory] {
    store.month.groups.filter { !$0.isIncomeGroup }.flatMap(\.categories)
      .filter { !$0.isOverspent && $0.remaining > 0 }
      .sorted(by: { $0.remaining > $1.remaining })
  }

  public var body: some View {
    NavigationStack {
      ScrollView {
        Group {
          if overspent.isEmpty {
            VStack(spacing: 8) {
              Image(systemName: "checkmark.circle")
                .font(.largeTitle)
                .foregroundStyle(.green)
              Text("Nothing overspent")
                .font(.headline)
              Text("Every dollar's spoken for 🎉")
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 32)
          } else {
            coverContent
          }
        }
      }
      .navigationTitle("Cover the gap")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Done") { dismiss() }
        }
      }
    }
    .denFullCard()
  }

  /// Sheet content without navigation chrome (screenshot harness renders
  /// this; `ImageRenderer` cannot host navigation containers).
  public var coverContent: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(EnvelopePace.gentleOverCopy(overCents: totalGap))
        .font(.headline)
        .accessibilityLabel(
          "\(Money.string(cents: totalGap)) over. Adjust or roll over?")
      Text("Pull from envelopes with room, or roll the minus into next month. No shame — plans bend.")
        .font(.footnote)
        .foregroundStyle(.secondary)
      Button {
        coverAll()
      } label: {
        Label("Cover all from leftovers", systemImage: "wand.and.stars")
          .font(.subheadline.bold())
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.borderedProminent)
      .disabled(leftovers.isEmpty || store.isClosed)
      .accessibilityHint("Cover every gap from the largest remaining envelopes")
      if leftovers.isEmpty {
        Text("No envelope has room right now — lower a planned amount first, or roll it over.")
          .font(.footnote)
          .foregroundStyle(.orange)
      }
      ForEach(overspent) { cat in
        HStack {
          VStack(alignment: .leading, spacing: 2) {
            Text(cat.name)
              .font(.subheadline.bold())
            Text(EnvelopePace.gentleOverCopy(overCents: cat.spent - cat.planned))
              .font(.caption)
              .foregroundStyle(.red)
          }
          Spacer()
          Button("Cover") {
            coverOne(cat)
          }
          .font(.footnote.bold())
          .buttonStyle(.plain)
          .foregroundStyle(.blue)
          .disabled(store.isClosed)
          .accessibilityLabel("Cover \(cat.name), over by \(Money.string(cents: cat.spent - cat.planned))")
        }
        .padding(.vertical, 4)
        Divider()
      }
    }
    .padding()
  }

  @discardableResult
  private func coverOne(_ target: BudgetCategory) -> Bool {
    var need = target.spent - target.planned
    guard need > 0 else { return false }
    var moved = false
    for source in leftovers where source.id != target.id {
      if need <= 0 { break }
      guard let live = store.month.groups.flatMap(\.categories)
        .first(where: { $0.id == source.id })
      else { continue }
      guard live.remaining > 0 else { continue }
      let give = min(live.remaining, need)
      store.coverOverspending(from: live.id, to: target.id, cents: give)
      need -= give
      moved = true
    }
    if need <= 0 { BudgetHaptics.success() }
    return moved
  }

  private func coverAll() {
    var moved = false
    for target in overspent {
      if coverOne(target) { moved = true }
    }
    if moved { BudgetHaptics.success() }
  }
}
