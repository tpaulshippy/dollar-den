import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

#if canImport(PhotosUI)
  import PhotosUI
#endif

// MARK: - Offline import flow (plan 02 §5)
//
// Accounts → Import → mapper → preview → commit. Everything on-device:
// parse + dedupe in memory, commit in one batch through existing
// transaction envelopes (never requires sync).

extension UTType {
  static var importBank: [UTType] {
    var types: [UTType] = [
      .commaSeparatedText, .tabSeparatedText, .plainText, .data,
      // Statements and screenshots ride the same picker: PDF text layers,
      // scanned pages, and card-app screenshots all feed the document
      // pipeline in DocumentTextExtractor.
      .pdf, .image,
    ]
    for ext in ["qif", "ofx", "qfx", "xml", "png", "jpg", "jpeg", "heic", "heif"] {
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
  /// True only for the document pipeline (PDF / screenshot). Gates the
  /// reconciliation panel, the read-text disclosure, and per-row editing —
  /// CSV/QIF/OFX imports keep their existing shape exactly.
  @State private var isDocumentImport = false
  /// The document as parsed, for the panel and disclosure. A snapshot:
  /// fixing a row reclassifies it, but the printed checks stay as read.
  @State private var documentResult: DocumentImportResult? = nil
  /// Extraction is synchronous and heavy, so it runs off the main thread;
  /// this drives the in-card progress state and disables commit.
  @State private var isReadingDocument = false
  /// Bumped on every new pick so a slow read that finishes after the
  /// person picked something else can't overwrite the new session.
  @State private var documentGeneration = 0
  /// Row being fixed in the edit sheet (document imports only).
  @State private var editingRow: ImportedRow? = nil
  /// The in-flight detached extraction. Stored (not fire-and-forget) so a
  /// superseding pick, Close, or disappearance can actually cancel the
  /// work — a detached task nobody holds can never see cancellation, and
  /// the extractor's `Task.isCancelled` checks would be dead wiring.
  @State private var documentTask: Task<Result<DocumentImportResult, Error>, Never>? = nil
  #if canImport(PhotosUI)
    @State private var photoLoadTask: Task<Void, Never>? = nil
  #endif
  /// Upper bound on bytes read into memory for one import. Statements and
  /// screenshots are a few MB; 50 MB is generous headroom that still stops
  /// a ProRAW/TIFF pick from freezing the main thread or jetsam-killing
  /// the app during decode.
  private static let maxImportBytes = 50 * 1024 * 1024
  #if canImport(PhotosUI)
    @State private var showingPhotoPicker = false
    @State private var photoItem: PhotosPickerItem? = nil
  #endif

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
            Button("Close") {
              cancelInFlightReads()
              dismiss()
            }
          }
          if committedCount == nil, !rows.isEmpty {
            ToolbarItem(placement: .confirmationAction) {
              Button("Import \(freshCount)") {
                commit()
              }
              .disabled(freshCount == 0 || isReadingDocument)
              .accessibilityHint(
                isReadingDocument
                  ? "Still reading your document on this device"
                  : "Imports the new rows into this account")
            }
          }
        }
        .fileImporter(
          isPresented: $showingPicker, allowedContentTypes: UTType.importBank,
          allowsMultipleSelection: false
        ) { result in
          handlePick(result)
        }
        #if canImport(PhotosUI)
          .photosPicker(
            isPresented: $showingPhotoPicker,
            selection: $photoItem,
            matching: .images,
            photoLibrary: .shared()
          )
          .onChange(of: photoItem) { _, item in
            loadPhoto(item)
          }
        #endif
        .sheet(item: $editingRow) { row in
          ImportedRowEditSheet(row: row, accounts: store.openAccounts) { updated in
            applyRowEdit(updated)
          }
        }
        .onDisappear { cancelInFlightReads() }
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
    } else if isReadingDocument {
      readingCard
    } else if rows.isEmpty {
      if isDocumentImport, let result = documentResult {
        documentEmptyView(result)
      } else {
        VStack(spacing: 12) {
          Image(systemName: "tray.and.arrow.down")
            .font(.largeTitle).foregroundStyle(.secondary)
          Text("Import bank activity")
            .font(.headline)
          Text("CSV, QIF, OFX, QFX, CAMT.053, a PDF statement, or a screenshot — read on this device, never uploaded. Duplicates are skipped automatically.")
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
            .frame(minHeight: 44)
            .accessibilityHint("Pick a bank export, a PDF statement, or a screenshot")
          photoPickerButton
          if isCSV, !sniffedGrid.isEmpty {
            Text("Tip: exports with a header row map cleanly. The mapper below remembers your layout per account.")
              .font(.caption).foregroundStyle(.secondary)
          }
        }
        .padding()
      }
    } else {
      List {
        if isDocumentImport, let result = documentResult {
          Section { DocumentReconciliationPanel(result: result) }
          Section { DocumentReadTextDisclosure(text: result.text) }
        }
        if isCSV {
          Section("Columns") { mapperSection }
        }
        Section("Preview") { previewSection }
      }
    }
  }

  /// In-card progress while a document is being read off the main thread.
  /// Commit is disabled for the duration (toolbar + `commit()` guard).
  private var readingCard: some View {
    // denBase behind the denCard (DenA11y rule: an unpaired denCard
    // vanishes against the default light background).
    ZStack {
      Color.denBase.ignoresSafeArea()
      VStack(spacing: 12) {
        ProgressView()
          .accessibilityHidden(true)
        Text("Reading on this device…")
          .font(.headline)
        Text("This can take a moment for a scanned page or a screenshot. Nothing leaves your device.")
          .font(.footnote).foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
        if !filename.isEmpty {
          Text(filename)
            .font(.caption).foregroundStyle(.secondary)
            .lineLimit(1)
        }
      }
      .padding(24)
      .frame(maxWidth: .infinity)
      .background(
        RoundedRectangle(cornerRadius: 16)
          .fill(Color.denCard)
      )
      .padding()
    }
    .accessibilityElement(children: .combine)
    .accessibilityLabel(
      filename.isEmpty
        ? "Reading on this device. This can take a moment for a scanned page or a screenshot. Nothing leaves your device."
        : "Reading \(filename) on this device. This can take a moment for a scanned page or a screenshot. Nothing leaves your device.")
    .accessibilityAddTraits(.updatesFrequently)
  }

  @ViewBuilder
  private var photoPickerButton: some View {
    #if canImport(PhotosUI)
      Button("Choose a screenshot") { showingPhotoPicker = true }
        .buttonStyle(.bordered)
        .frame(minHeight: 44)
        .accessibilityLabel("Choose a screenshot")
        .accessibilityHint("Pick a screenshot from your photos to read on this device")
    #endif
  }

  /// A document came back with no usable rows (unknown layout, or a scan
  /// that stayed stubborn): say so plainly, show what was read, and offer
  /// the pickers again instead of dead-ending on the generic empty state.
  private func documentEmptyView(_ result: DocumentImportResult) -> some View {
    ScrollView {
      VStack(spacing: 12) {
        Image(systemName: "doc.questionmark")
          .font(.largeTitle).foregroundStyle(.secondary)
          .accessibilityHidden(true)
        Text("Couldn't find transactions in that document")
          .font(.headline)
          .multilineTextAlignment(.center)
        Text(
          result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "We couldn't read any words from that document, so there was nothing to turn into rows. Try a clearer copy, or choose a different file."
            : "We read the words, but couldn't turn them into rows you can import. It may be a layout this version doesn't read yet, or a scan that didn't come through clearly.")
          .font(.footnote).foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
        ForEach(result.notes.indices, id: \.self) { i in
          Text(result.notes[i]
            .replacingOccurrences(of: "on-device OCR", with: "on-device scanning")
            .replacingOccurrences(of: "OCR", with: "scanning"))
            .font(.footnote).foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        if let err = parseError {
          Text(err).font(.footnote).foregroundStyle(.red)
            .multilineTextAlignment(.center)
        }
        if result.hasMismatch {
          // Rows all dropped but a printed total exists: show the check
          // so the loss reads as a mismatch, not a clean empty result.
          DocumentReconciliationPanel(result: result)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        VStack(alignment: .leading, spacing: 8) {
          Divider()
          DocumentReadTextDisclosure(text: result.text)
        }
        Button("Choose file") { showingPicker = true }
          .buttonStyle(.borderedProminent)
          .frame(minHeight: 44)
          .accessibilityHint("Pick a bank export, a PDF statement, or a screenshot")
        photoPickerButton
      }
      .padding(20)
      .frame(maxWidth: .infinity)
      .background(
        RoundedRectangle(cornerRadius: 16)
          .fill(Color.denCard)
      )
      .padding()
    }
    // denBase pairing for the denCard above (DenA11y rule).
    .background(Color.denBase)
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
      let depositNickname: String? =
        r.accountHint != nil
        ? (r.accountID.flatMap { store.account(id: $0) } ?? account)?.nickname
        : nil
      let depositA11ySuffix = depositNickname.map { ", deposit account \($0)" } ?? ""
      HStack {
        Button {
          toggleExcluded(r)
        } label: {
          Image(systemName: excluded ? "square" : "checkmark.square.fill")
            .foregroundStyle(excluded ? Color.secondary : Color.green)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(excluded ? "Include \(r.payee) in import" : "Exclude \(r.payee) from import")
        .accessibilityHint(excluded ? "Currently excluded from this import." : "Currently included in this import.")
        // Document rows: the text+amount stack is its own combined
        // VoiceOver element (payee, income/spending, included state in
        // one stop); the checkbox and Fix buttons stay separate stops.
        // Under the outer `.contain` below, a label on the container
        // itself would be lost — that is the bug this inner element fixes.
        HStack(spacing: 8) {
          VStack(alignment: .leading, spacing: 1) {
            Text(r.payee).font(.subheadline).lineLimit(isDocumentImport ? 2 : 1)
            Text(String("\(r.date.formatted(.dateTime.month(.abbreviated).day())) · \(r.memo)".prefix(80)))
              .font(.caption).foregroundStyle(.secondary).lineLimit(isDocumentImport ? 2 : 1)
            if r.accountHint != nil, let depositNickname {
              Text("Deposit account: \(depositNickname)")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
          }
          Spacer()
          // Non-color inflow cue: "+" prefix (VoiceOver names income/spend).
          Text((inflow ? "+" : "") + Money.string(cents: abs(r.amountCents)))
            .font(.subheadline).monospacedDigit()
            .foregroundStyle(r.amountCents > 0 ? Color.primary : Color.green)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(r.payee), \(inflow ? "income" : "spending") of \(Money.string(cents: abs(r.amountCents)))\(depositA11ySuffix), \(excluded ? "excluded from" : "included in") this import")
        if isDocumentImport {
          Button {
            editingRow = r
          } label: {
            Image(systemName: "pencil")
              .frame(minWidth: 44, minHeight: 44)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .foregroundStyle(.secondary)
          .accessibilityLabel("Fix \(r.payee)")
          .accessibilityHint(
            r.accountHint != nil
              ? "Fix the name, amount, date, or deposit account before importing"
              : "Fix the name, amount, or date before importing")
        }
      }
      // Document rows keep the edit button reachable on its own; other
      // imports keep the single combined element they have today.
      .accessibilityElement(children: isDocumentImport ? .contain : .combine)
      .accessibilityLabel("\(r.payee), \(inflow ? "income" : "spending") of \(Money.string(cents: abs(r.amountCents)))\(depositA11ySuffix), \(excluded ? "excluded from" : "included in") this import")
    case .duplicate(let r, let reason):
      let depositNickname: String? =
        r.accountHint != nil
        ? (r.accountID.flatMap { store.account(id: $0) } ?? account)?.nickname
        : nil
      let depositA11ySuffix = depositNickname.map { ", deposit account \($0)" } ?? ""
      HStack {
        Image(systemName: "minus.circle").foregroundStyle(.secondary)
        HStack(spacing: 8) {
          VStack(alignment: .leading, spacing: 1) {
            Text(r.payee).font(.subheadline).foregroundStyle(.secondary)
              .lineLimit(isDocumentImport ? 2 : 1)
            Text(reason).font(.caption).foregroundStyle(.secondary)
              .lineLimit(isDocumentImport ? 2 : 1)
            if r.accountHint != nil, let depositNickname {
              Text("Deposit account: \(depositNickname)")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
          }
          Spacer()
          Text(Money.string(cents: abs(r.amountCents)))
            .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(r.payee), \(Money.string(cents: abs(r.amountCents)))\(depositA11ySuffix), skipped: \(reason)")
        // A row misread *into* a duplicate is exactly the row that needs
        // fixing; applyRowEdit reclassifies it after the save.
        if isDocumentImport {
          Button {
            editingRow = r
          } label: {
            Image(systemName: "pencil")
              .frame(minWidth: 44, minHeight: 44)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .foregroundStyle(.secondary)
          .accessibilityLabel("Fix \(r.payee)")
          .accessibilityHint(
            r.accountHint != nil
              ? "Fix the name, amount, date, or deposit account — this row was read as a duplicate"
              : "Fix the name, amount, or date — this row was read as a duplicate")
        }
      }
      .accessibilityElement(children: isDocumentImport ? .contain : .combine)
      .accessibilityLabel("\(r.payee), \(Money.string(cents: abs(r.amountCents)))\(depositA11ySuffix), skipped: \(reason)")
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
      // Declared-size guard before the synchronous load: reading a huge
      // file on the main thread freezes the UI before any progress card
      // can appear. The post-load count check covers unknown sizes.
      if let declared = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
        declared > Self.maxImportBytes
      {
        parseError = "That file is too large to import here — choose a smaller statement or screenshot."
        return
      }
      guard let data = try? Data(contentsOf: url) else {
        parseError = "Couldn't read that file."
        return
      }
      guard !data.isEmpty else { rawDataEmpty = true; return }
      guard data.count <= Self.maxImportBytes else {
        parseError = "That file is too large to import here — choose a smaller statement or screenshot."
        return
      }
      if isDocumentSource(filename: filename, data: data) {
        let isPDF = ext == "pdf" || data.starts(with: Array("%PDF".utf8))
        startDocumentImport(filename: filename, data: data, isPDF: isPDF)
        return
      }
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

  // MARK: - Document import (PDF / screenshot)

  /// PDF (by extension or magic bytes) and images go to the document
  /// pipeline; everything else keeps its existing parser above.
  private func isDocumentSource(filename: String, data: Data) -> Bool {
    if data.starts(with: Array("%PDF".utf8)) { return true }
    // Sniff the bytes for any image type ImageIO recognizes. The picker
    // admits all of `.image` (BMP, AVIF, extension-less files, ...);
    // an extension list alone lets those fall through to the CSV text
    // path and error confusingly.
    if let source = CGImageSourceCreateWithData(data as CFData, nil),
      CGImageSourceGetType(source) != nil
    {
      return true
    }
    let ext = (filename as NSString).pathExtension.lowercased()
    return ["pdf", "png", "jpg", "jpeg", "heic", "heif", "gif", "webp", "tiff", "tif", "bmp", "avif"]
      .contains(ext)
  }

  #if canImport(PhotosUI)
    /// A photo picked from the library arrives as `Data` with no file URL;
    /// from here it feeds the exact same document pipeline as a file pick.
    private func loadPhoto(_ item: PhotosPickerItem?) {
      guard let item else { return }
      // Clear the selection so picking the same screenshot again re-fires.
      photoItem = nil
      resetImportState()
      filename = "Screenshot"
      isDocumentImport = true
      isCSV = false
      isReadingDocument = true
      documentGeneration += 1
      let generation = documentGeneration
      let name = filename
      photoLoadTask = Task {
        let loaded = try? await item.loadTransferable(type: Data.self)
        await MainActor.run {
          guard generation == self.documentGeneration else { return }
          if let data = loaded, !data.isEmpty, data.count <= Self.maxImportBytes {
            self.startDocumentImport(filename: name, data: data, isPDF: false)
          } else if let data = loaded, !data.isEmpty {
            self.isReadingDocument = false
            self.parseError = "That screenshot is too large to import here — choose a smaller one."
            self.announceToVoiceOver(self.parseError ?? "")
          } else {
            self.isReadingDocument = false
            self.parseError = "Couldn't read that screenshot. Try choosing it again."
            self.announceToVoiceOver(self.parseError ?? "")
          }
        }
      }
    }
  #endif

  /// Read a document off the main thread, then apply its rows on it.
  ///
  /// Extraction is synchronous and heavy (PDFKit geometry, on-device
  /// scanning of page images), so it runs in a detached task; only the
  /// state writes hop back to the main actor. A PDF whose text layer
  /// parsed to nothing (`unknown`, no rows, no scanning involved) gets
  /// one automatic retry as a scanned page before we show anything.
  private func startDocumentImport(filename: String, data: Data, isPDF: Bool) {
    resetImportState()
    self.filename = filename.isEmpty ? (isPDF ? "Statement.pdf" : "Screenshot") : filename
    isDocumentImport = true
    isCSV = false
    guard !data.isEmpty else { rawDataEmpty = true; return }
    guard data.count <= Self.maxImportBytes else {
      parseError = "That file is too large to import here — choose a smaller statement or screenshot."
      return
    }
    isReadingDocument = true
    documentGeneration += 1
    let generation = documentGeneration
    let name = self.filename
    let bytes = data
    let pdfFlag = isPDF
    // The detached task is stored so reset/Close/disappear can cancel it
    // (the generation check below only drops superseded *results*).
    let extraction = Task.detached(priority: .userInitiated) { () -> Result<DocumentImportResult, Error> in
      do {
        var result = DocumentImporter.parse(
          try DocumentTextExtractor.extract(filename: name, data: bytes))
        if pdfFlag, result.kind == .unknown, result.rows.isEmpty, !result.usedOCR {
          let retry = DocumentImporter.parse(DocumentTextExtractor.forceOCR(bytes))
          // Never replace a read that produced text with an empty one:
          // a worse OCR pass must not erase what the text layer gave us.
          let retryIsEmpty = retry.rows.isEmpty
            && retry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          let originalIsEmpty = result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          if !retryIsEmpty || originalIsEmpty { result = retry }
        }
        return .success(result)
      } catch {
        return .failure(error)
      }
    }
    documentTask = extraction
    Task {
      let outcome = await extraction.value
      await MainActor.run {
        guard generation == self.documentGeneration else { return }
        self.documentTask = nil
        self.isReadingDocument = false
        switch outcome {
        case .success(let result):
          self.documentResult = result
          self.rows = result.rows
          for i in self.rows.indices
          where self.rows[i].accountHint != nil && self.rows[i].accountID == nil {
            self.rows[i].accountID =
              self.store.resolveAccount(forImportHint: self.rows[i].accountHint)
              ?? self.accountID
          }
          self.reclassify()
          if self.rows.isEmpty {
            self.announceToVoiceOver("Reading finished. No transactions found in that document.")
          } else {
            self.announceToVoiceOver(
              "Reading finished. \(self.rows.count) rows found, \(self.freshCount) new.")
          }
        case .failure(let error):
          if (error as? DocumentTextError) == .locked {
            self.parseError = "That PDF is password-protected. Remove the password, then choose it again."
          } else {
            self.parseError = "Couldn't read that document. Try a clearer copy, or choose a different file."
          }
          self.announceToVoiceOver(self.parseError ?? "")
        }
      }
    }
  }

  /// Cancel any in-flight photo load / extraction. Called on a new pick
  /// (via `resetImportState`), on Close, and on disappear — the work
  /// itself, not just its result application, should stop.
  private func cancelInFlightReads() {
    documentTask?.cancel()
    documentTask = nil
    #if canImport(PhotosUI)
      photoLoadTask?.cancel()
      photoLoadTask = nil
    #endif
  }

  /// One-shot VoiceOver announcement for async outcomes (house pattern:
  /// DeviceEnrollmentView / TrustSettings). No-op off iOS.
  private func announceToVoiceOver(_ message: String) {
    #if canImport(UIKit)
      UIAccessibility.post(notification: .announcement, argument: message)
    #endif
  }

  /// A fixed row keeps its row id; its bank id is rebuilt from the
  /// corrected fields, so include/exclude state is carried over
  /// explicitly below. Dedupe then re-runs on the corrected values.
  private func applyRowEdit(_ updated: ImportedRow) {
    guard let idx = rows.firstIndex(where: { $0.id == updated.id }) else { return }
    // Capture exclusion BEFORE the fid is regenerated below: exclusion is
    // keyed on the fid, and an edit that changes date/amount changes the
    // fid — without this, fixing an excluded row silently re-includes it.
    let oldExclusionKey = exclusionKey(for: rows[idx])
    let wasExcluded = excludedKeys.contains(oldExclusionKey)
    var fixed = updated
    if let kind = documentResult?.kind {
      fixed.financialID = DocumentImporter.regeneratedFID(
        for: fixed, kind: kind, existing: fixed.financialID)
    }
    // An edit can land a row on a sibling's fid (same day/amount/payee);
    // disambiguate with the parser's occurrence suffix so the row is not
    // stranded as an in-batch duplicate with no way to fix it.
    if let fid = fixed.financialID, !fid.isEmpty {
      var candidate = fid
      var occurrence = 2
      while rows.contains(where: { $0.id != fixed.id && $0.financialID == candidate }) {
        candidate = "\(fid)#\(occurrence)"
        occurrence += 1
      }
      fixed.financialID = candidate
    }
    rows[idx] = fixed
    if wasExcluded {
      excludedKeys.remove(oldExclusionKey)
      excludedKeys.insert(exclusionKey(for: fixed))
    }
    if let result = documentResult,
      !result.notes.contains(where: { $0.hasPrefix("You changed a row") })
    {
      documentResult?.notes.append(
        "You changed a row after it was read — the totals above describe the original read.")
    }
    reclassify()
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
    // Group by effective account (a hinted leg's resolved account, else
    // this flow's account) so each leg dedupes against its own account;
    // merge back in original row order.
    var groups: [UUID: [Int]] = [:]
    for (idx, row) in rows.enumerated() {
      let effective = row.accountID.flatMap { store.account(id: $0)?.id } ?? accountID
      groups[effective, default: []].append(idx)
    }
    var decisionsByIndex: [Int: ImportDecision] = [:]
    for (effective, indices) in groups {
      let groupRows = indices.map { rows[$0] }
      let classified = ImportDedupe.classify(
        groupRows,
        existing: store.transactions.filter { $0.accountID == effective },
        deletedFIDs: DeletedFIDStore.load(forAccount: effective),
        allowReimportDeleted: allowReimportDeleted)
      for (pos, idx) in indices.enumerated() {
        decisionsByIndex[idx] = classified[pos]
      }
    }
    decisions = rows.indices.compactMap { decisionsByIndex[$0] }
    // A hinted leg's fid does not encode its account: if it was Fixed
    // into another account on first import (or resolution changed
    // since), the per-account classify above can't see the existing
    // row and would import it fresh — double-counting the deposit.
    // Exact fids of hinted legs are therefore also checked globally.
    let (globalLive, globalDeleted) = ImportDedupe.allAccountFIDs(
      in: store.transactions, deletedRaw: DeletedFIDStore.load())
    for idx in rows.indices where idx < decisions.count {
      guard rows[idx].accountHint != nil,
        let fid = rows[idx].financialID, !fid.isEmpty
      else { continue }
      switch decisions[idx] {
      case .fresh(let r), .reimportable(let r):
        if globalLive.contains(fid) {
          decisions[idx] = .duplicate(r, reason: "Already imported")
        } else if !allowReimportDeleted, globalDeleted.contains(fid) {
          decisions[idx] = .duplicate(
            r, reason: "Deleted earlier — enable Re-import deleted to restore")
        }
      case .duplicate:
        continue
      }
    }
  }

  private func commit() {
    guard !isReadingDocument else { return }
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
    cancelInFlightReads()
    rows = []
    decisions = []
    skippedInfo = nil
    excludedKeys = []
    sniffedGrid = []
    rawText = ""
    parseError = nil
    rawDataEmpty = false
    committedCount = nil
    isDocumentImport = false
    documentResult = nil
    isReadingDocument = false
    editingRow = nil
    // Invalidate any in-flight document read from the previous pick.
    documentGeneration += 1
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
