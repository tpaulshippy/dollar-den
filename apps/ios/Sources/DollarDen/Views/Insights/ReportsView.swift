import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Custom reports (plan 04 §1)
//
// Mode Total/Time × Category/Group/Payee/Account/Month × Payment/Deposit/Net
// over this month's local register (current month only — the register rows
// come from the live `BudgetStore`, like the Insights saved-report totals),
// CSV export, and reports saved to the dashboard.
// Read-only: every resolvable row taps through to a filtered Track list
// (unresolvable fallbacks render without tap affordance); unresolvable
// payee/group rows fall back to a text search. Charts are
// custom static shapes with VoiceOver data tables and no animation
// (reduced-motion safe by construction, same as the Insights cards).

/// UserDefaults-backed library of reports saved to the Reflect dashboard.
/// View-layer persistence only — the specs themselves stay pure values in
/// `Store/Insights.swift`.
public final class ReportLibrary: ObservableObject {
  @Published public private(set) var reports: [SavedReport] = []
  /// True once `load()` has run without hitting corrupt data. `persist()`
  /// refuses to write while false so a decode failure can never clobber the
  /// on-disk blob on the next add/remove. Internal for tests.
  private(set) var loadSucceeded = false

  private let defaults: UserDefaults
  private let key: String

  public init(defaults: UserDefaults = .standard, key: String = "dollar-den.saved-reports.v1") {
    self.defaults = defaults
    self.key = key
    load()
  }

  private func load() {
    guard let data = defaults.data(forKey: key) else {
      // No blob yet — empty library, safe to persist later.
      loadSucceeded = true
      return
    }
    guard let decoded = try? JSONDecoder().decode([SavedReport].self, from: data) else {
      // Corrupt blob: keep [] in memory but refuse to persist over it.
      loadSucceeded = false
      return
    }
    reports = decoded.sorted(by: { $0.createdAt > $1.createdAt })
    loadSucceeded = true
  }

  private func persist() {
    guard loadSucceeded else { return }
    if let data = try? JSONEncoder().encode(reports) {
      defaults.set(data, forKey: key)
    }
  }

  public func add(name: String, spec: ReportSpec) {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    reports.insert(SavedReport(name: trimmed, spec: spec), at: 0)
    persist()
  }

  public func remove(id: UUID) {
    reports.removeAll(where: { $0.id == id })
    persist()
  }
}

// MARK: - Renderer-safe option controls (custom shapes, no animation)
//
// `Picker(.segmented)` and `Toggle` rely on hosted system controls that do
// not rasterize in a headless `ImageRenderer` pass (they show as placeholder
// boxes in screenshots). These button capsules are plain shapes + text, so
// they render identically on device and in the screenshot harness, with full
// VoiceOver selected-state traits.

/// One selectable capsule.
public struct ChoiceCapsule: View {
  public var label: String
  public var selected: Bool
  public var action: () -> Void

  public init(label: String, selected: Bool, action: @escaping () -> Void) {
    self.label = label
    self.selected = selected
    self.action = action
  }

  public var body: some View {
    Button(action: action) {
      Text(label)
        .font(.subheadline)
        .fontWeight(selected ? .bold : .regular)
        .foregroundStyle(selected ? .white : .primary)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .frame(minHeight: 44)
        .background(
          RoundedRectangle(cornerRadius: 8)
            .fill(selected ? Color.blue : Color.secondary.opacity(0.15)))
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(label)
    .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
  }
}

/// Labeled grid of option capsules bound to a `RawValue == String` setting.
public struct SegmentedOptions<Value: Hashable & RawRepresentable>: View
where Value.RawValue == String {
  public var title: String
  @Binding public var selection: Value
  public var values: [Value]
  public var columns: Int

  public init(title: String, selection: Binding<Value>, values: [Value], columns: Int = 3) {
    self.title = title
    self._selection = selection
    self.values = values
    self.columns = columns
  }

  public var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(title)
        .font(.caption)
        .foregroundStyle(.secondary)
      LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: max(columns, 1))) {
        ForEach(values, id: \.self) { value in
          ChoiceCapsule(
            label: value.rawValue,
            selected: value == selection,
            action: { selection = value })
            .accessibilityLabel("\(title): \(value.rawValue)")
        }
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("\(title): \(selection.rawValue)")
  }
}

public struct ReportsView: View {
  @ObservedObject var store: BudgetStore
  @ObservedObject var router: DenRouter
  @ObservedObject var library: ReportLibrary
  @Environment(\.dismiss) private var dismiss

  @State private var spec = ReportSpec()
  @State private var savedName = ""
  @State private var csvURL: URL?
  @State private var csvError: String?

  public init(
    store: BudgetStore, router: DenRouter, library: ReportLibrary,
    initialSpec: ReportSpec = ReportSpec()
  ) {
    self.store = store
    self.router = router
    self.library = library
    self._spec = State(initialValue: initialSpec)
  }

  private var context: ReportContext {
    var names: [UUID: String] = [:]
    var groups: [UUID: String] = [:]
    for group in store.month.groups {
      for cat in group.categories {
        names[cat.id] = cat.name
        groups[cat.id] = group.name
      }
    }
    return ReportContext(
      incomeCategoryIDs: incomeCategoryIDs(in: store.month),
      categoryNames: names,
      categoryGroups: groups,
      payeeNames: Dictionary(
        uniqueKeysWithValues: store.payees.map { ($0.id, $0.name) }),
      accountNames: Dictionary(
        uniqueKeysWithValues: store.accounts.map { ($0.id, $0.nickname) }))
  }

  private var rows: [ReportRow] {
    runReport(transactions: store.transactions, spec: spec, context: context)
  }

  private var specDescription: String {
    "\(spec.mode.rawValue) × \(spec.split.rawValue) × \(spec.flow.rawValue)"
  }

  private var isOverTimeMonthCombo: Bool {
    spec.mode == .overTime && spec.split == .month
  }

  public var body: some View {
    NavigationStack {
      ScrollView {
        content
      }
      .navigationTitle("Reports")
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }
        }
      }
    }
  }

  /// Report builder without navigation/scroll chrome, for the screenshot
  /// harness (`ImageRenderer` cannot host `ScrollView`).
  public var content: some View {
    let result = rows
    return VStack(spacing: 16) {
      builderCard
      resultsCard(rows: result)
      saveCard
      savedCard
    }
    .padding()
  }

  // MARK: Builder

  private var builderCard: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Custom report")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      SegmentedOptions(title: "Mode", selection: $spec.mode, values: ReportMode.allCases, columns: 2)
      SegmentedOptions(title: "Split", selection: $spec.split, values: ReportSplit.allCases, columns: 3)
      SegmentedOptions(title: "Flow", selection: $spec.flow, values: ReportFlow.allCases, columns: 3)
      Text("Over this month's on-device register (current month only). Transfers and opening balances never count.")
        .font(.caption)
        .foregroundStyle(.secondary)
      if spec.mode == .overTime {
        Text("Over-time here breaks the current month into its monthly bucket — see Insights for multi-month trends across history.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
    .padding()
    .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.12)))
    .onChange(of: spec) {
      // A new combination invalidates the previously exported file.
      csvURL = nil
      csvError = nil
    }
  }

  // MARK: Results

  private func resultsCard(rows: [ReportRow]) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("Results")
          .font(.headline)
          .accessibilityAddTraits(.isHeader)
        Spacer()
        if csvURL != nil {
          ShareLink(item: csvURL!, subject: Text("Report CSV"), message: Text(specDescription))
            .accessibilityLabel("Share report CSV")
        } else {
          Button("Export CSV") { exportCSV(rows: rows) }
            .font(.subheadline)
            .accessibilityLabel("Export report as CSV")
        }
      }
      if let csvError {
        Text(csvError)
          .font(.footnote)
          .foregroundStyle(.red)
      }
      if isOverTimeMonthCombo {
        Text("Month split needs more than one month of history — reports cover the current month only. Try Total mode or a different split; multi-month trends live in Insights.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      } else if rows.isEmpty {
        Text("Nothing matches this combination yet — log spending to fill it in.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      } else {
        ReportBars(rows: rows, flow: spec.flow)
          .frame(height: 120)
        ForEach(rows.prefix(12)) { row in
          reportRowButton(row)
          if row.key != rows.prefix(12).last?.key {
            Divider()
          }
        }
        if rows.count > 12 {
          Text("Showing the top 12 of \(rows.count) rows — export CSV for the full table.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
    }
    .padding()
    .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.12)))
  }

  private func reportRowButton(_ row: ReportRow) -> some View {
    Group {
      if let query = query(for: row) {
        if spec.split == .month {
          Button {
            router.monthKey = row.key
            router.tab = .budget
          } label: { rowInnerContent(row) }
            .buttonStyle(.plain)
            .accessibilityLabel(
              "\(row.label), \(Money.string(cents: row.total)) across \(row.count) transactions. Show transactions."
            )
        } else {
          Button {
            router.showTransactions(query)
          } label: { rowInnerContent(row) }
            .buttonStyle(.plain)
            .accessibilityLabel(
              "\(row.label), \(Money.string(cents: row.total)) across \(row.count) transactions. Show transactions."
            )
        }
      } else {
        // Unresolvable rows (nil-account, unknown group) render without tap
        // affordance — a dead button is worse than none.
        rowInnerContent(row)
          .accessibilityElement(children: .combine)
          .accessibilityLabel(
            "\(row.label), \(Money.string(cents: row.total)) across \(row.count) transactions."
          )
      }
    }
  }

  private func rowInnerContent(_ row: ReportRow) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack {
        Text(row.label)
          .font(.subheadline)
          .foregroundStyle(.primary)
        Spacer()
        Text(Money.string(cents: row.total))
          .font(.subheadline)
          .monospacedDigit()
          .foregroundStyle(row.total < 0 && spec.flow == .net ? .red : .primary)
      }
      Text("\(row.count) transaction\(row.count == 1 ? "" : "s")")
        .font(.caption)
        .foregroundStyle(.secondary)
      if spec.mode == .overTime, !row.monthly.isEmpty {
        ReportSpark(values: row.monthly.map(\.total))
          .frame(height: 28)
          .accessibilityHidden(true)
      }
    }
    .padding(.vertical, 2)
    .contentShape(Rectangle())
  }

  /// Deep-link query for a report row, or `nil` when no meaningful filter
  /// exists (rendered without tap affordance). Category UUIDs (including
  /// deleted/"Unknown" ids) filter by id; `group:*` resolves through the
  /// live month's groups to its category ids; `payee:*` falls back to a
  /// text search; nil-account rows (`unassigned`/`No account`) have no
  /// query-engine lane for "no account", so they stay static.
  func query(for row: ReportRow) -> TransactionQuery? {
    switch spec.split {
    case .category:
      if let id = UUID(uuidString: row.key) {
        return TransactionQuery(categoryIDs: [id], includeUnassigned: false)
      }
      if row.key == "unassigned" {
        return TransactionQuery(text: "", categoryIDs: nil, includeUnassigned: true)
      }
      return nil
    case .group:
      if let id = UUID(uuidString: row.key) {
        return TransactionQuery(categoryIDs: [id], includeUnassigned: false)
      }
      if row.key.hasPrefix("group:") {
        let name = String(row.key.dropFirst("group:".count))
        if name == "unassigned" || name == "unknown" { return nil }
        var ids = Set<UUID>()
        for group in store.month.groups where group.name == name {
          ids.formUnion(group.categories.map(\.id))
        }
        if !ids.isEmpty {
          return TransactionQuery(categoryIDs: ids, includeUnassigned: false)
        }
        // Group renamed/deleted since the report ran — text fallback.
        return TransactionQuery(text: row.label)
      }
      return nil
    case .payee:
      if let id = UUID(uuidString: row.key) {
        return TransactionQuery(payeeIDs: [id])
      }
      if row.key.hasPrefix("payee:") {
        let name = String(row.key.dropFirst("payee:".count))
        if !name.isEmpty { return TransactionQuery(text: name) }
      }
      if !row.label.isEmpty { return TransactionQuery(text: row.label) }
      return nil
    case .account:
      if let id = UUID(uuidString: row.key) {
        return TransactionQuery(accountIDs: [id])
      }
      // Nil-account rows have no engine lane — stay static.
      return nil
    case .month:
      return TransactionQuery()
    }
  }

  private func openRow(_ row: ReportRow) {
    switch spec.split {
    case .month:
      router.monthKey = row.key
      router.tab = .budget
    default:
      if let query = query(for: row) {
        router.showTransactions(query)
      }
    }
  }

  private func exportCSV(rows: [ReportRow]) {
    csvError = nil
    let csv = reportCSV(title: savedNameOrDefault, spec: spec, rows: rows)
    // Include mode + timestamp so consecutive exports of the same
    // split/flow no longer collide in the temp directory.
    let stamp = Int(Date().timeIntervalSince1970)
    let fileName =
      "report-\(spec.mode.rawValue)-\(spec.split.rawValue)-\(spec.flow.rawValue)-\(stamp).csv"
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent(fileName)
    do {
      try csv.write(to: url, atomically: true, encoding: .utf8)
      csvURL = url
    } catch {
      csvError = "Couldn't write the CSV: \(error.localizedDescription)"
    }
  }

  private var savedNameOrDefault: String {
    let trimmed = savedName.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? "Custom report" : trimmed
  }

  // MARK: Save to dashboard

  private var saveCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Save to dashboard")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      Text("Pinned reports appear on Insights with this exact combination: \(specDescription).")
        .font(.caption)
        .foregroundStyle(.secondary)
      HStack {
        TextField("Report name", text: $savedName)
          .textFieldStyle(.roundedBorder)
          .accessibilityLabel("Report name")
        Button("Save") {
          library.add(name: savedName, spec: spec)
          savedName = ""
        }
        .disabled(savedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }
    .padding()
    .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.12)))
  }

  private var savedCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Saved reports")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
      if library.reports.isEmpty {
        Text("No saved reports yet — build one above and pin it here.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      } else {
        ForEach(library.reports) { saved in
          HStack {
            Button {
              spec = saved.spec
              csvURL = nil
            } label: {
              VStack(alignment: .leading, spacing: 2) {
                Text(saved.name)
                  .font(.subheadline)
                  .foregroundStyle(.primary)
                Text("\(saved.spec.mode.rawValue) × \(saved.spec.split.rawValue) × \(saved.spec.flow.rawValue)")
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Load saved report \(saved.name)")
            Spacer()
            Button(role: .destructive) {
              library.remove(id: saved.id)
            } label: {
              Image(systemName: "trash")
            }
            .accessibilityLabel("Delete saved report \(saved.name)")
          }
          .padding(.vertical, 2)
          if saved.id != library.reports.last?.id {
            Divider()
          }
        }
      }
    }
    .padding()
    .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.12)))
  }
}

// MARK: - Renderer-safe report charts (custom shapes, no animation)

/// Top-8 magnitude bars for the current report rows. Static shapes;
/// the rows below carry the VoiceOver table.
public struct ReportBars: View {
  public var rows: [ReportRow]
  public var flow: ReportFlow

  public init(rows: [ReportRow], flow: ReportFlow) {
    self.rows = rows
    self.flow = flow
  }

  public var body: some View {
    GeometryReader { proxy in
      let width = proxy.size.width
      let height = proxy.size.height
      let top = Array(rows.prefix(8))
      let n = max(top.count, 1)
      let maxV = max(top.map { abs($0.total) }.max() ?? 0, 1)
      let barW = width / CGFloat(n)
      ZStack(alignment: .bottomLeading) {
        ForEach(top) { row in
          RoundedRectangle(cornerRadius: 2)
            .fill(barColor(for: row))
            .frame(
              width: max(barW - 4, 1),
              height: height * CGFloat(abs(row.total)) / CGFloat(maxV))
            .offset(x: CGFloat(top.firstIndex(where: { $0.key == row.key }) ?? 0) * barW + 2)
            .accessibilityHidden(true)
        }
      }
      .accessibilityHidden(true)
    }
  }

  private func barColor(for row: ReportRow) -> Color {
    if flow == .net { return row.total >= 0 ? .green : .red }
    if flow == .deposits { return .teal }
    return .green
  }
}

/// Minimal per-row over-time sparkline.
public struct ReportSpark: View {
  public var values: [Int]

  public init(values: [Int]) {
    self.values = values
  }

  public var body: some View {
    GeometryReader { proxy in
      let width = proxy.size.width
      let height = proxy.size.height
      let n = max(values.count, 1)
      let maxV = max(values.max() ?? 0, 1)
      let minV = min(values.min() ?? 0, 0)
      let span = max(maxV - minV, 1)
      Path { path in
        for (i, value) in values.enumerated() {
          let x = n == 1 ? width / 2 : width * CGFloat(i) / CGFloat(n - 1)
          let y = height - height * CGFloat(value - minV) / CGFloat(span)
          if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else {
            path.addLine(to: CGPoint(x: x, y: y))
          }
        }
      }
      .stroke(Color.blue, lineWidth: 1.5)
      .accessibilityHidden(true)
    }
  }
}
