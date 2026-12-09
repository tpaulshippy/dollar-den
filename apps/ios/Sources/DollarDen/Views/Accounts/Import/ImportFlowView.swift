import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Offline import flow (plan 02 §5)
//
// Accounts → Import → mapper → preview → commit. Everything on-device:
// parse + dedupe in memory, commit in one batch through existing
// transaction envelopes (never requires sync).

extension UTType {
  static var importBank: [UTType] {
    var types: [UTType] = [.commaSeparatedText, .tabSeparatedText, .plainText, .data]
    for ext in ["qif", "ofx", "qfx", "xml"] {
      if let t = UTType(filenameExtension: ext) { types.append(t) }
    }
    return types
  }
}

public struct ImportFlowView: View {
  @ObservedObject var store: BudgetStore
  public var accountID: UUID
  @Environment(\.dismiss) private var dismiss

  @State private var showingPicker = true
  @State private var filename = ""
  @State private var rawText = ""
  @State private var rawDataEmpty = false
  @State private var profile = CSVProfile()
  @State private var sniffedGrid: [[String]] = []
  @State private var rows: [ImportedRow] = []
  @State private var decisions: [ImportDecision] = []
  @State private var skippedInfo: String? = nil
  /// Rows the user excluded from this import. Keyed by STABLE identity
  /// (bank fid, else day + amount + payee + memo) — never `ImportedRow.id`,
  /// which is a fresh UUID per parse, so mapper tweaks (reparse) keep
  /// exclusions instead of evaporating them. Content-keyed rows that are
  /// full duplicates share one key (both exclude together — documented).
  @State private var excludedKeys: Set<String> = []
  @State private var allowReimportDeleted = false
  @State private var committedCount: Int? = nil
  @State private var parseError: String? = nil
  @State private var isCSV = true

  public init(store: BudgetStore, accountID: UUID) {
    self.store = store
    self.accountID = accountID
  }

  private var account: Account? { store.account(id: accountID) }

  public var body: some View {
    NavigationStack {
      content
        .navigationTitle("Import to \(account?.nickname ?? "account")")
        #if os(iOS)
          .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("Close") { dismiss() }
          }
          if committedCount == nil, !rows.isEmpty {
            ToolbarItem(placement: .confirmationAction) {
              Button("Import \(freshCount)") {
                commit()
              }
              .disabled(freshCount == 0)
            }
          }
        }
        .fileImporter(
          isPresented: $showingPicker, allowedContentTypes: UTType.importBank,
          allowsMultipleSelection: false
        ) { result in
          handlePick(result)
        }
    }
  }

  @ViewBuilder
  private var content: some View {
    if let done = committedCount {
      VStack(spacing: 12) {
        Image(systemName: "checkmark.circle.fill")
          .font(.largeTitle).foregroundStyle(.green)
        Text("Imported \(done) transaction\(done == 1 ? "" : "s")")
          .font(.headline)
        Text("They're in this account now and sync with everything else. Duplicates were skipped.")
          .font(.footnote).foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
        Button("Done") { dismiss() }
          .buttonStyle(.borderedProminent)
          .padding(.top, 8)
      }
      .padding()
    } else if rows.isEmpty {
      VStack(spacing: 12) {
        Image(systemName: "tray.and.arrow.down")
          .font(.largeTitle).foregroundStyle(.secondary)
        Text("Import bank activity")
          .font(.headline)
        Text("CSV, QIF, OFX, QFX, or CAMT.053 — parsed on this device, never uploaded. Duplicates are skipped automatically.")
          .font(.footnote).foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
        if let err = parseError {
          Text(err).font(.footnote).foregroundStyle(.red)
        }
        if rawDataEmpty {
          Text("That file was empty — pick a bank export with transactions.")
            .font(.footnote).foregroundStyle(.red)
        }
        Button("Choose file") { showingPicker = true }
          .buttonStyle(.borderedProminent)
        if isCSV, !sniffedGrid.isEmpty {
          Text("Tip: exports with a header row map cleanly. The mapper below remembers your layout per account.")
            .font(.caption).foregroundStyle(.secondary)
        }
      }
      .padding()
    } else {
      List {
        if isCSV {
          Section("Columns") { mapperSection }
        }
        Section("Preview") { previewSection }
      }
    }
  }

  // MARK: - Mapper (CSV only)

  private var columnNames: [String] {
    let count = sniffedGrid.map(\.count).max() ?? 0
    return (0..<count).map { "Column \($0 + 1)" }
  }

  @ViewBuilder
  private var mapperSection: some View {
    Picker("Delimiter", selection: $profile.delimiter) {
      Text("Comma").tag(",")
      Text("Semicolon").tag(";")
      Text("Tab").tag("\t")
      Text("Pipe").tag("|")
    }
    .onChange(of: profile.delimiter) { _, _ in reparseCSV() }
    Toggle("First row is a header", isOn: $profile.hasHeader)
      .onChange(of: profile.hasHeader) { _, _ in reparseCSV() }
    Picker("Date format", selection: $profile.dateFormat) {
      Text("Auto").tag("auto")
      Text("yyyy-MM-dd").tag("yyyy-MM-dd")
      Text("MM/dd/yyyy").tag("MM/dd/yyyy")
      Text("dd/MM/yyyy").tag("dd/MM/yyyy")
      Text("dd.MM.yyyy").tag("dd.MM.yyyy")
      Text("ISO-8601").tag("yyyy-MM-dd'T'HH:mm:ssXXXXX")
    }
    .onChange(of: profile.dateFormat) { _, _ in reparseCSV() }
    columnPicker("Date", selection: $profile.dateColumn)
    columnPicker("Payee", selection: $profile.payeeColumn)
    if profile.usesDebitCreditPair {
      columnPicker("Debit (out)", selection: $profile.debitColumn, allowNone: true)
      columnPicker("Credit (in)", selection: $profile.creditColumn, allowNone: true)
      Button("Use single amount column") {
        profile.debitColumn = -1; profile.creditColumn = -1
        profile.amountColumn = min(profile.dateColumn == 0 ? 1 : 0, max(0, columnNames.count - 1))
        reparseCSV()
      }
    } else {
      columnPicker("Amount", selection: $profile.amountColumn)
      Button("Use debit / credit columns") {
        profile.amountColumn = -1
        profile.debitColumn = 0; profile.creditColumn = -1
        reparseCSV()
      }
    }
    columnPicker("Note", selection: $profile.noteColumn, allowNone: true)
    columnPicker("Check #", selection: $profile.checkColumn, allowNone: true)
    Toggle("Flip signs (credit-positive export)", isOn: $profile.flipSigns)
      .onChange(of: profile.flipSigns) { _, _ in reparseCSV() }
    Toggle("Amounts end with DR/CR", isOn: $profile.splitDebitCreditSuffix)
      .onChange(of: profile.splitDebitCreditSuffix) { _, _ in reparseCSV() }
    Button("Remember this layout") {
      profile.save(accountID: accountID)
    }
    .buttonStyle(.plain).foregroundStyle(.green)
    if !sniffedGrid.isEmpty {
      VStack(alignment: .leading, spacing: 2) {
        Text("File sample").font(.caption).foregroundStyle(.secondary)
        ForEach(sniffedGrid.prefix(3).indices, id: \.self) { i in
          Text(sniffedGrid[i].joined(separator: " · "))
            .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
      }
    }
  }

  private func columnPicker(_ title: String, selection: Binding<Int>, allowNone: Bool = false) -> some View {
    Picker(title, selection: selection) {
      if allowNone { Text("None").tag(-1) }
      ForEach(columnNames.indices, id: \.self) { i in
        Text(columnNames[i]).tag(i)
      }
    }
    .onChange(of: selection.wrappedValue) { _, _ in reparseCSV() }
  }

  // MARK: - Preview

  /// Stable exclusion identity (P1-4): bank fid when the file carries one,
  /// else the content tuple. Both survive reparse (new UUIDs per parse),
  /// so exclusions carry across mapper tweaks.
  private func exclusionKey(for row: ImportedRow) -> String {
    if let fid = row.financialID, !fid.isEmpty { return "fid:\(fid)" }
    let day = CSVParser.dayNumber(for: row.date)
    return "row:\(day):\(row.amountCents):\(row.payee)|\(row.memo)"
  }

  private func isExcluded(_ row: ImportedRow) -> Bool {
    excludedKeys.contains(exclusionKey(for: row))
  }

  private func toggleExcluded(_ row: ImportedRow) {
    let key = exclusionKey(for: row)
    if excludedKeys.contains(key) { excludedKeys.remove(key) }
    else { excludedKeys.insert(key) }
  }

  private var freshCount: Int {
    decisions.filter {
      switch $0 {
      case .fresh(let r), .reimportable(let r): return !isExcluded(r)
      case .duplicate: return false
      }
    }.count
  }

  private var duplicateCount: Int {
    decisions.filter {
      if case .duplicate = $0 { return true }
      return false
    }.count
  }

  private struct PreviewRow: Identifiable {
    let id: UUID
    let decision: ImportDecision
  }

  private var previewRows: [PreviewRow] {
    decisions.map { PreviewRow(id: decisionID($0), decision: $0) }
  }

  @ViewBuilder
  private var previewSection: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text("\(rows.count) rows · \(freshCount) new · \(duplicateCount) duplicate\(duplicateCount == 1 ? "" : "s") skipped")
        .font(.subheadline.bold())
      Text("Fuzzy dedupe: same amount, date within ±7 days, matching payee. Exact bank IDs always win.")
        .font(.caption).foregroundStyle(.secondary)
      if let skipped = skippedInfo {
        Text(skipped)
          .font(.caption).foregroundStyle(.secondary)
      }
    }
    Toggle("Re-import deleted (opt-in)", isOn: $allowReimportDeleted)
      .onChange(of: allowReimportDeleted) { _, _ in reclassify() }
    ForEach(previewRows, id: \.id) { row in
      previewDecisionView(row.decision)
    }
  }

  @ViewBuilder
  func previewDecisionView(_ decision: ImportDecision) -> some View {
    switch decision {
    case .fresh(let r), .reimportable(let r):
      let excluded = isExcluded(r)
      let inflow = r.amountCents < 0
      HStack {
        Button {
          toggleExcluded(r)
        } label: {
          Image(systemName: excluded ? "square" : "checkmark.square.fill")
            .foregroundStyle(excluded ? Color.secondary : Color.green)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(excluded ? "Include \(r.payee) in import" : "Exclude \(r.payee) from import")
        .accessibilityHint(excluded ? "Currently excluded from this import." : "Currently included in this import.")
        VStack(alignment: .leading, spacing: 1) {
          Text(r.payee).font(.subheadline).lineLimit(1)
          Text(String("\(r.date.formatted(.dateTime.month(.abbreviated).day())) · \(r.memo)".prefix(80)))
            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        Spacer()
        // Non-color inflow cue: "+" prefix (VoiceOver names income/spend).
        Text((inflow ? "+" : "") + Money.string(cents: abs(r.amountCents)))
          .font(.subheadline).monospacedDigit()
          .foregroundStyle(r.amountCents > 0 ? Color.primary : Color.green)
      }
      .accessibilityElement(children: .combine)
      .accessibilityLabel("\(r.payee), \(inflow ? "income" : "spending") of \(Money.string(cents: abs(r.amountCents))), \(excluded ? "excluded from" : "included in") this import")
    case .duplicate(let r, let reason):
      HStack {
        Image(systemName: "minus.circle").foregroundStyle(.secondary)
        VStack(alignment: .leading, spacing: 1) {
          Text(r.payee).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
          Text(reason).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        Spacer()
        Text(Money.string(cents: abs(r.amountCents)))
          .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
      }
      .accessibilityElement(children: .combine)
      .accessibilityLabel("\(r.payee), \(Money.string(cents: abs(r.amountCents))), skipped: \(reason)")
    }
  }

  private func decisionID(_ d: ImportDecision) -> UUID {
    switch d {
    case .fresh(let r): return r.id
    case .duplicate(let r, _): return r.id
    case .reimportable(let r): return r.id
    }
  }

  // MARK: - Logic

  private func handlePick(_ result: Result<[URL], Error>) {
    switch result {
    case .failure(let e):
      parseError = e.localizedDescription
    case .success(let urls):
      guard let url = urls.first else { return }
      // New pick = new session: drop the previous file's rows/decisions
      // FIRST, so an empty/unreadable file can't leave stale rows behind.
      resetImportState()
      filename = url.lastPathComponent
      let ext = url.pathExtension.lowercased()
      isCSV = ext == "csv" || ext == "tsv" || ext == "txt" || ext.isEmpty
      let needAccess = url.startAccessingSecurityScopedResource()
      defer { if needAccess { url.stopAccessingSecurityScopedResource() } }
      guard let data = try? Data(contentsOf: url) else {
        parseError = "Couldn't read that file."
        return
      }
      guard !data.isEmpty else { rawDataEmpty = true; return }
      if isCSV {
        rawText = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        let sniffed = CSVParser.sniff(rawText)
        if let saved = CSVProfile.load(accountID: accountID) {
          profile = saved
        } else {
          profile = sniffed.profile
          if ext == "tsv" { profile.delimiter = "\t" }
        }
        sniffedGrid = sniffed.preview
        reparseCSV()
      } else {
        do {
          rows = try ImportDispatcher.parse(filename: filename, data: data)
          sniffedGrid = []
          reclassify()
          if rows.isEmpty { parseError = "No transactions found in \(filename)." }
        } catch {
          parseError = "Couldn't parse \(filename): \(error)"
        }
      }
    }
  }

  private func reparseCSV() {
    let report = CSVParser.parseWithReport(rawText, profile: profile)
    rows = report.rows
    skippedInfo = report.summary
    if rows.isEmpty, !rawText.isEmpty {
      parseError = "No rows matched — check the Date and Amount columns."
    } else {
      parseError = nil
    }
    reclassify()
  }

  private func reclassify() {
    let deleted = DeletedFIDStore.load()
    decisions = ImportDedupe.classify(
      rows, existing: store.transactions.filter { $0.accountID == accountID },
      deletedFIDs: deleted, allowReimportDeleted: allowReimportDeleted)
  }

  private func commit() {
    let fresh = decisions.compactMap { d -> ImportedRow? in
      switch d {
      case .fresh(let r), .reimportable(let r):
        return isExcluded(r) ? nil : r
      case .duplicate: return nil
      }
    }
    // CSV only: QIF/OFX/CAMT have no mapper state, and saving the default
    // profile here would clobber the account's remembered CSV layout.
    if isCSV { profile.save(accountID: accountID) }
    committedCount = store.commitImportedTransactions(fresh, accountID: accountID)
  }

  /// New pick = new session (P1-7): stale rows/decisions must never
  /// survive an empty or unreadable file.
  private func resetImportState() {
    rows = []
    decisions = []
    skippedInfo = nil
    excludedKeys = []
    sniffedGrid = []
    rawText = ""
    parseError = nil
    rawDataEmpty = false
    committedCount = nil
  }
}

// MARK: - CSV export (safety valve)

#if canImport(UIKit)
  import UIKit

  public struct ExportCSVShareSheet: UIViewControllerRepresentable {
    public var csv: String
    public var filename: String

    public init(csv: String, filename: String) {
      self.csv = csv
      self.filename = filename
    }

    public func makeUIViewController(context: Context) -> UIActivityViewController {
      if let url = writeTempFile() {
        return UIActivityViewController(activityItems: [url], applicationActivities: nil)
      }
      // Temp write failed (disk full, sandbox): share the raw text so the
      // export is never silently lost.
      return UIActivityViewController(activityItems: [csv], applicationActivities: nil)
    }

    public func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}

    private func writeTempFile() -> URL? {
      let url = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
      do {
        try csv.write(to: url, atomically: true, encoding: .utf8)
        return url
      } catch {
        return nil
      }
    }
  }
#else
  /// macOS/test fallback: writes the CSV to a temp file and shows its path
  /// (ShareSheet is UIKit-only; the iOS target gets the real sheet).
  public struct ExportCSVShareSheet: View {
    public var csv: String
    public var filename: String

    public init(csv: String, filename: String) {
      self.csv = csv
      self.filename = filename
    }

    public var body: some View {
      VStack(spacing: 12) {
        Image(systemName: "square.and.arrow.up")
          .font(.largeTitle).foregroundStyle(.secondary)
        Text("Export ready (\(filename))")
          .font(.headline)
        Text("ShareSheet export is available on iOS. \(csv.components(separatedBy: "\n").count - 1) rows.")
          .font(.footnote).foregroundStyle(.secondary)
      }
      .padding()
    }
  }
#endif
