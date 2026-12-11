import Foundation

// MARK: - Offline import kit (plan 02 §5)
//
// Per-account, on-device parsers for CSV / QIF / OFX / QFX / CAMT.053.
// Pure Foundation — no server, no network, never requires sync. The queue
// lives in memory (preview + commit directly); commit goes through
// `BudgetStore` envelopes in one batch (`commitImportedTransactions`).

/// One normalized bank row, before it becomes a `BudgetTransaction`.
public struct ImportedRow: Equatable, Identifiable {
  public let id: UUID
  /// Statement date (day precision is enough for dedupe windows).
  public var date: Date
  /// Raw payee/memo text from the file.
  public var payee: String
  /// Signed cents: positive = money OUT (spend), negative = money IN.
  /// Commits as a negative-amount ordinary row (the same shape
  /// `createTransfer` uses for the inbound leg); the apply and edit paths
  /// accept signed rows, so income survives sync and stays editable.
  public var amountCents: Int
  public var memo: String
  /// Stable bank id when the file carries one (OFX FITID, CAMT refs).
  /// Drives exact dedupe; fuzzy covers the rest. Placeholder values some
  /// banks emit (`NOTPROVIDED`, `N/A`, …) normalize to nil — every row
  /// would otherwise share one fid and dedupe the whole file.
  public var financialID: String?
  public var checkNumber: String?
  /// Sanitized distribution label from the document (e.g. "Checking
  /// ****1234") for one leg of a split paycheck. Never a full account
  /// number — digit runs of 5+ are masked by the parser before this is
  /// set. Nil for ordinary rows.
  public var accountHint: String?
  /// Target account for commit, set by the import flow (or the Fix
  /// sheet) when a hinted leg resolves to a specific account. Nil =
  /// the import flow's account (`commitImportedTransactions` parameter).
  public var accountID: UUID?

  /// Bank placeholder ids that carry no identity (uppercased, trimmed).
  public static let placeholderFIDs: Set<String> = [
    "NOTPROVIDED", "NOT PROVIDED", "N/A", "NA", "NONE", "UNKNOWN", "-", "--", "0",
  ]

  public init(
    id: UUID = UUID(), date: Date, payee: String, amountCents: Int,
    memo: String = "", financialID: String? = nil, checkNumber: String? = nil,
    accountHint: String? = nil, accountID: UUID? = nil
  ) {
    self.id = id
    self.date = date
    self.payee = payee
    self.amountCents = amountCents
    self.memo = memo
    self.accountHint = accountHint
    self.accountID = accountID
    if let raw = financialID?.trimmingCharacters(in: .whitespacesAndNewlines),
      !raw.isEmpty, !Self.placeholderFIDs.contains(raw.uppercased())
    {
      self.financialID = raw
    } else {
      self.financialID = nil
    }
    self.checkNumber = BudgetTransaction.normalizeCheckNumber(checkNumber)
  }
}

/// CSV column mapping remembered per account (plan 02 §5: columns,
/// date-format, delimiter, flip, split).
public struct CSVProfile: Codable, Equatable {
  public var delimiter: String // ",", ";", "\t", "|"
  public var hasHeader: Bool
  public var dateColumn: Int
  public var payeeColumn: Int
  /// Single-amount column mode (>= 0) vs debit/credit pair mode (-1).
  public var amountColumn: Int
  public var debitColumn: Int
  public var creditColumn: Int
  public var noteColumn: Int // -1 = none
  public var checkColumn: Int // -1 = none
  public var fidColumn: Int // -1 = none
  public var dateFormat: String // "auto", "yyyy-MM-dd", "MM/dd/yyyy", "dd/MM/yyyy", "dd.MM.yyyy", "ISO8601"
  /// Flip the sign convention (some banks export credit-positive).
  public var flipSigns: Bool
  /// Split single column "25.00 DR"/"10 CR"? When true, trailing DR/CR or
  /// leading "-" in the amount cell decides the sign.
  public var splitDebitCreditSuffix: Bool

  public init(
    delimiter: String = ",", hasHeader: Bool = true,
    dateColumn: Int = 0, payeeColumn: Int = 1, amountColumn: Int = 2,
    debitColumn: Int = -1, creditColumn: Int = -1,
    noteColumn: Int = -1, checkColumn: Int = -1, fidColumn: Int = -1,
    dateFormat: String = "auto", flipSigns: Bool = false,
    splitDebitCreditSuffix: Bool = false
  ) {
    self.delimiter = delimiter
    self.hasHeader = hasHeader
    self.dateColumn = dateColumn
    self.payeeColumn = payeeColumn
    self.amountColumn = amountColumn
    self.debitColumn = debitColumn
    self.creditColumn = creditColumn
    self.noteColumn = noteColumn
    self.checkColumn = checkColumn
    self.fidColumn = fidColumn
    self.dateFormat = dateFormat
    self.flipSigns = flipSigns
    self.splitDebitCreditSuffix = splitDebitCreditSuffix
  }

  public var usesDebitCreditPair: Bool { debitColumn >= 0 || creditColumn >= 0 }

  private static func key(accountID: UUID) -> String {
    "dd.csvProfile.\(accountID.uuidString)"
  }

  public static func load(accountID: UUID) -> CSVProfile? {
    guard let data = UserDefaults.standard.data(forKey: key(accountID: accountID)) else { return nil }
    return try? JSONDecoder().decode(CSVProfile.self, from: data)
  }

  public func save(accountID: UUID) {
    if let data = try? JSONEncoder().encode(self) {
      UserDefaults.standard.set(data, forKey: Self.key(accountID: accountID))
    }
  }
}

public enum ImportParseError: Error, Equatable {
  case emptyFile
  case unsupportedExtension(String)
  case noRows
}

/// One skipped CSV data row: why the lenient preview left it out.
/// Case names mirror #1's `ImportParseError` (`missingRequiredColumn` /
/// `badDate` / `badAmount`); the last two are preview-specific skips that
/// #1 threw on instead.
public enum CSVSkipReason: Equatable {
  case missingRequiredColumn(String)
  case badDate(String)
  case badAmount(String)
  case emptyPayeeOrMemo
  case zeroAmount

  /// Short human label for the preview ("bad date ×2").
  public var label: String {
    switch self {
    case .missingRequiredColumn(let c): return "missing \(c) column"
    case .badDate: return "bad date"
    case .badAmount: return "bad amount"
    case .emptyPayeeOrMemo: return "empty payee"
    case .zeroAmount: return "zero amount"
    }
  }
}

public struct CSVSkippedRow: Equatable {
  /// 1-based file line (header = line 1 when present).
  public var line: Int
  public var reason: CSVSkipReason

  public init(line: Int, reason: CSVSkipReason) {
    self.line = line
    self.reason = reason
  }
}

/// Lenient CSV result: parsed rows plus one entry per skipped data row.
/// `parse` is `parseWithReport(...).rows` — same leniency, no throws.
public struct CSVParseReport: Equatable {
  public var rows: [ImportedRow]
  public var skipped: [CSVSkippedRow]

  public init(rows: [ImportedRow], skipped: [CSVSkippedRow]) {
    self.rows = rows
    self.skipped = skipped
  }

  /// One-line preview caption, nil when nothing was skipped:
  /// "3 rows skipped (bad date ×2, zero amount ×1)".
  public var summary: String? {
    guard !skipped.isEmpty else { return nil }
    var order: [String] = []
    var counts: [String: Int] = [:]
    for s in skipped {
      let l = s.reason.label
      if counts[l] == nil { order.append(l) }
      counts[l, default: 0] += 1
    }
    let parts = order.map { "\($0) ×\(counts[$0]!)" }
    return "\(skipped.count) row\(skipped.count == 1 ? "" : "s") skipped (\(parts.joined(separator: ", ")))"
  }
}

// MARK: - CSV

public enum CSVParser {
  /// Parse with an explicit profile (mapper UI). Amount cells go through a
  /// locale-tolerant money read (strips $, commas, spaces). Lenient by
  /// design: bad rows are skipped, never thrown — see `parseWithReport`
  /// for the per-row reasons behind each skip.
  public static func parse(_ text: String, profile: CSVProfile) -> [ImportedRow] {
    parseWithReport(text, profile: profile).rows
  }

  /// Lenient parse plus skip diagnostics for the preview. Same rows as
  /// `parse`, plus one entry per skipped data row (1-based file line)
  /// explaining why. Reason names reuse #1's `ImportParseError` case names
  /// (`missingRequiredColumn` / `badDate` / `badAmount`) with two
  /// preview-specific additions (`emptyPayeeOrMemo`, `zeroAmount`).
  public static func parseWithReport(_ text: String, profile: CSVProfile) -> CSVParseReport {
    let delim = delimiterChar(profile.delimiter)
    let lines = splitLines(text)
    if lines.isEmpty { return CSVParseReport(rows: [], skipped: []) }
    var out: [ImportedRow] = []
    out.reserveCapacity(lines.count)
    var skipped: [CSVSkippedRow] = []
    for (index, line) in lines.enumerated() {
      let lineNumber = index + 1
      if profile.hasHeader, index == 0 { continue }
      if line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
      let cells = splitRow(line, delimiter: delim)
      guard let date = dateCell(cells, col: profile.dateColumn, format: profile.dateFormat) else {
        skipped.append(CSVSkippedRow(line: lineNumber, reason: .badDate(cell(cells, profile.dateColumn))))
        continue
      }
      let payee = cell(cells, profile.payeeColumn)
      let amount: Int?
      var amountDetail = ""
      if profile.usesDebitCreditPair {
        let dRaw = profile.debitColumn >= 0 ? cell(cells, profile.debitColumn) : ""
        let cRaw = profile.creditColumn >= 0 ? cell(cells, profile.creditColumn) : ""
        let d = profile.debitColumn >= 0 ? moneyCell(dRaw) : nil
        let c = profile.creditColumn >= 0 ? moneyCell(cRaw) : nil
        let dv = d ?? 0, cv = c ?? 0
        if d == nil, c == nil {
          amountDetail = [dRaw, cRaw].filter { !$0.isEmpty }.joined(separator: "/")
          amount = nil
        } else {
          amount = dv - cv // debit = out (positive), credit = in (negative)
        }
      } else {
        guard profile.amountColumn >= 0 else {
          skipped.append(CSVSkippedRow(line: lineNumber, reason: .missingRequiredColumn("amount")))
          continue
        }
        var raw = cell(cells, profile.amountColumn)
        amountDetail = raw
        var suffixOut: Bool? = nil
        if profile.splitDebitCreditSuffix {
          let upper = raw.uppercased()
          if upper.hasSuffix(" DR") || upper.hasSuffix(" DR.") { suffixOut = true; raw = String(raw.dropLast(3)) }
          else if upper.hasSuffix(" CR") || upper.hasSuffix(" CR.") { suffixOut = false; raw = String(raw.dropLast(3)) }
        }
        guard var cents = moneyCell(raw) else {
          skipped.append(CSVSkippedRow(line: lineNumber, reason: .badAmount(amountDetail)))
          continue
        }
        // Parenthesized negatives: (25.00) = money out.
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("(") && trimmed.hasSuffix(")") { cents = abs(cents) }
        if let s = suffixOut { cents = s ? abs(cents) : -abs(cents) }
        amount = cents
      }
      guard var cents = amount else {
        skipped.append(CSVSkippedRow(line: lineNumber, reason: .badAmount(amountDetail)))
        continue
      }
      if profile.flipSigns { cents = -cents }
      if cents == 0 {
        skipped.append(CSVSkippedRow(line: lineNumber, reason: .zeroAmount))
        continue
      }
      let memo = profile.noteColumn >= 0 ? cell(cells, profile.noteColumn) : ""
      let check = profile.checkColumn >= 0 ? cell(cells, profile.checkColumn) : nil
      let fid = profile.fidColumn >= 0 ? cell(cells, profile.fidColumn) : nil
      let cleanPayee = payee.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !cleanPayee.isEmpty || !memo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        skipped.append(CSVSkippedRow(line: lineNumber, reason: .emptyPayeeOrMemo))
        continue
      }
      out.append(ImportedRow(
        date: date, payee: cleanPayee.isEmpty ? memo : cleanPayee,
        amountCents: cents, memo: memo,
        financialID: (fid?.isEmpty == false) ? fid : nil,
        checkNumber: check))
    }
    return CSVParseReport(rows: out, skipped: skipped)
  }

  /// Header-name synonyms ported from #1's `guessMapping`: the common
  /// bank spellings per logical column. `sniff` uses these as a seed
  /// overlay when a header row is present; columns the names don't claim
  /// fall back to the content heuristic below. Matching is exact on the
  /// lowercased, trimmed header cell (same as #1), first-claim-wins in
  /// field priority order — so a lone `Memo` column reads as payee while
  /// `Description` + `Memo` together split payee/note. Sign convention
  /// stays this file's (ImportedRow positive = money OUT, opposite of #1);
  /// only the column *positions* are ported, never the sign math.
  static let headerSynonymsDate = ["date", "posted", "posting date", "transaction date"]
  static let headerSynonymsPayee = ["payee", "description", "merchant", "name", "memo"]
  static let headerSynonymsAmount = ["amount", "value", "net"]
  static let headerSynonymsDebit = ["debit", "withdrawal", "paid out", "out"]
  static let headerSynonymsCredit = ["credit", "deposit", "paid in", "in"]
  static let headerSynonymsFID = ["id", "fid", "fitid", "reference", "ref", "transaction id"]
  static let headerSynonymsNote = ["notes", "note", "details", "memo", "memo line"]
  static let headerSynonymsCheck = ["check", "check number", "cheque", "check #"]

  /// Single header-cell lookup for the overlay: exact normalized match,
  /// skipping columns an earlier (higher-priority) field already claimed.
  static func claimHeaderColumn(_ names: [String], in header: [String], used: inout Set<Int>) -> Int? {
    for (i, h) in header.enumerated() {
      guard !used.contains(i) else { continue }
      if names.contains(h.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)) {
        used.insert(i)
        return i
      }
    }
    return nil
  }

  /// Sniff delimiter + header + likely columns from the first rows.
  /// Powers the mapper's smart defaults (user still confirms).
  public static func sniff(_ text: String) -> (profile: CSVProfile, preview: [[String]]) {
    let lines = splitLines(text).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    let candidates = [",", ";", "\t", "|"]
    var best = ","
    var bestScore = -1
    for d in candidates {
      let counts = lines.prefix(5).map { splitRow($0, delimiter: Character(d)).count }
      guard let first = counts.first, first > 1 else { continue }
      let consistent = counts.filter { $0 == first }.count
      let score = consistent * 10 + first
      if score > bestScore { bestScore = score; best = d }
    }
    let delim = Character(best)
    let grid = lines.prefix(6).map { splitRow($0, delimiter: delim) }
    let colCount = grid.map(\.count).max() ?? 0
    // Header = first row has no parseable date AND no parseable money.
    var hasHeader = false
    if let first = grid.first {
      let anyDate = first.contains { parseDate($0, format: "auto") != nil }
      let anyMoney = first.contains { moneyCell($0) != nil }
      hasHeader = !anyDate && !anyMoney
    }
    let dataRows = hasHeader ? Array(grid.dropFirst()) : grid
    var dateCol = 0, payeeCol = 1, amountCol = min(2, max(0, colCount - 1))
    var bestDateHits = -1, bestMoneyHits = -1, bestTextLen = -1
    for col in 0..<colCount {
      let cells = dataRows.map { $0.count > col ? $0[col] : "" }
      let dateHits = cells.filter { parseDate($0, format: "auto") != nil }.count
      if dateHits > bestDateHits { bestDateHits = dateHits; dateCol = col }
      let moneyHits = cells.filter { moneyCell($0) != nil }.count
      if moneyHits > bestMoneyHits { bestMoneyHits = moneyHits; amountCol = col }
      let textLen = cells.reduce(0) { $0 + $1.count }
      let textCells = cells.filter { parseDate($0, format: "auto") == nil && moneyCell($0) == nil }
      if !textCells.isEmpty, textLen > bestTextLen, col != dateCol, col != amountCol {
        bestTextLen = textLen; payeeCol = col
      }
    }
    if payeeCol == dateCol || payeeCol == amountCol {
      payeeCol = (0..<colCount).first(where: { $0 != dateCol && $0 != amountCol }) ?? 1
    }
    // Header-name overlay: seed columns by bank header spellings, falling
    // back to the content heuristic above for unmatched columns.
    var noteCol = -1, checkCol = -1, fidCol = -1
    var pairDebit = -1, pairCredit = -1
    if hasHeader, let header = grid.first {
      var used = Set<Int>()
      let namedDate = claimHeaderColumn(headerSynonymsDate, in: header, used: &used)
      let namedPayee = claimHeaderColumn(headerSynonymsPayee, in: header, used: &used)
      let namedAmount = claimHeaderColumn(headerSynonymsAmount, in: header, used: &used)
      let namedDebit = claimHeaderColumn(headerSynonymsDebit, in: header, used: &used)
      let namedCredit = claimHeaderColumn(headerSynonymsCredit, in: header, used: &used)
      let namedFID = claimHeaderColumn(headerSynonymsFID, in: header, used: &used)
      let namedNote = claimHeaderColumn(headerSynonymsNote, in: header, used: &used)
      let namedCheck = claimHeaderColumn(headerSynonymsCheck, in: header, used: &used)
      if let c = namedDate { dateCol = c }
      if let c = namedPayee { payeeCol = c }
      else if payeeCol == dateCol || (amountCol >= 0 && payeeCol == amountCol) {
        // Heuristic payee pick collided with a name-seeded date/amount
        // column — re-pick among the leftovers.
        payeeCol = (0..<colCount).first(where: { $0 != dateCol && $0 != amountCol }) ?? payeeCol
      }
      if let a = namedAmount {
        // Single-amount header wins over a debit/credit pair (same
        // precedence as #1's parser: explicit `amount` first).
        amountCol = a
      } else if namedDebit != nil || namedCredit != nil {
        amountCol = -1
        pairDebit = namedDebit ?? -1
        pairCredit = namedCredit ?? -1
      }
      if let c = namedNote { noteCol = c }
      if let c = namedCheck { checkCol = c }
      if let c = namedFID { fidCol = c }
    }
    let profile = CSVProfile(
      delimiter: best, hasHeader: hasHeader,
      dateColumn: dateCol, payeeColumn: payeeCol, amountColumn: amountCol,
      debitColumn: pairDebit, creditColumn: pairCredit,
      noteColumn: noteCol, checkColumn: checkCol, fidColumn: fidCol)
    return (profile, grid)
  }

  // MARK: helpers

  static func delimiterChar(_ s: String) -> Character {
    if s == "\t" || s.lowercased() == "tab" { return "\t" }
    if s == ";" { return ";" }
    if s == "|" { return "|" }
    return ","
  }

  static func cell(_ cells: [String], _ col: Int) -> String {
    guard col >= 0, col < cells.count else { return "" }
    return cells[col].trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func splitLines(_ text: String) -> [String] {
    splitRecords(text)
  }

  /// Quote-aware record splitter (RFC 4180): a newline inside `"…"` stays
  /// in the field, so memo cells with embedded newlines survive instead of
  /// splicing the row in half. `\r\n` collapses to one break; `""` is an
  /// escaped quote, not a state change. A stray unbalanced quote degrades
  /// to joining the tail (documented; files that broken need the mapper).
  static func splitRecords(_ text: String) -> [String] {
    var records: [String] = []
    var cur = ""
    var inQuotes = false
    var i = text.startIndex
    while i < text.endIndex {
      let ch = text[i]
      if ch == "\"" {
        let next = text.index(after: i)
        if inQuotes, next < text.endIndex, text[next] == "\"" {
          cur.append("\"\"")
          i = text.index(after: next)
          continue
        }
        inQuotes.toggle()
        cur.append(ch)
        i = next
        continue
      }
      if (ch == "\n" || ch == "\r"), !inQuotes {
        let next = text.index(after: i)
        if next < text.endIndex,
          (ch == "\r" && text[next] == "\n") || (ch == "\n" && text[next] == "\r")
        {
          i = text.index(after: next)
        } else {
          i = next
        }
        records.append(cur)
        cur = ""
        continue
      }
      cur.append(ch)
      i = text.index(after: i)
    }
    records.append(cur)
    return records
  }

  /// Quote-aware row split (RFC 4180-lite): `"a, b",c` → ["a, b", "c"].
  /// Doubled quotes unescape.
  static func splitRow(_ line: String, delimiter: Character) -> [String] {
    var cells: [String] = []
    var cur = ""
    var inQuotes = false
    var i = line.startIndex
    while i < line.endIndex {
      let ch = line[i]
      if ch == "\"" {
        let next = line.index(after: i)
        if inQuotes, next < line.endIndex, line[next] == "\"" {
          cur.append("\""); i = line.index(after: next); continue
        }
        inQuotes.toggle(); i = next; continue
      }
      if ch == delimiter, !inQuotes {
        cells.append(cur); cur = ""; i = line.index(after: i); continue
      }
      cur.append(ch); i = line.index(after: i)
    }
    cells.append(cur)
    return cells.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
  }

  static func dateCell(_ cells: [String], col: Int, format: String) -> Date? {
    parseDate(cell(cells, col), format: format)
  }

  /// Day-precision for bank dates: the calendar day the FILE names, on
  /// every device. Parsers read day-only strings as UTC midnights, then
  /// this re-roots the y/m/d onto device-local midnight — otherwise every
  /// import in UTC− timezones lands a day early. Instants that carry real
  /// times (ISO-8601 with time) are untouched by the callers.
  static func dayPrecision(_ d: Date) -> Date {
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = TimeZone(secondsFromGMT: 0)!
    let comps = utc.dateComponents([.year, .month, .day], from: d)
    return Calendar.current.date(from: comps) ?? d
  }

  /// Days since 2001-01-01 in the device calendar (same epoch+calendar for
  /// both sides, so diffs are exact). One Calendar call per date; the fuzzy
  /// loop then compares integers instead of repeating calendar math per
  /// pair (1000×1000 pairs must stay <2s).
  static func dayNumber(for date: Date) -> Int {
    Calendar.current.dateComponents(
      [.day], from: Date(timeIntervalSinceReferenceDate: 0), to: date
    ).day ?? Int.min
  }

  /// Accepts the mapper's explicit formats plus a broad `auto` sweep:
  /// ISO-8601, yyyy-MM-dd, MM/dd/yyyy, dd/MM/yyyy, dd.MM.yyyy, MMM d yyyy,
  /// and 2-digit-year QIF forms (`MM/dd/yy`, `dd.MM.yy`, pivot 1970→2069).
  public static func parseDate(_ s: String, format: String) -> Date? {
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !t.isEmpty else { return nil }
    if format != "auto" {
      let f = DateFormatter()
      f.locale = Locale(identifier: "en_US_POSIX")
      f.timeZone = TimeZone(secondsFromGMT: 0)
      f.dateFormat = format
      if let d = f.date(from: t) {
        // Formats carrying a time keep the instant; day-only formats root
        // onto the named calendar day (see `dayPrecision`).
        return formatHasTime(format) ? d : dayPrecision(d)
      }
      return nil
    }
    // ISO-8601 first (with/without time). Gated on shape: the date-only
    // rule must see a real `yyyy-MM-dd` prefix, otherwise lenient field
    // widths turn "11/02/26" into year 11 (a QIF row from 2 AD).
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withFullDate, .withDashSeparatorInDate]
    let prefix10 = String(t.prefix(10))
    if prefix10.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil,
      let d = iso.date(from: prefix10)
    {
      return dayPrecision(d)
    }
    let isoFull = ISO8601DateFormatter()
    if let d = isoFull.date(from: t) { return d }
    // Four-digit-year formats only fire on four-digit years (same leniency
    // trap as above); 2-digit years fall through to the `yy` rules below.
    let hasFourDigitYear = t.range(of: #"\d{4}"#, options: .regularExpression) != nil
    let formats = ["yyyy-MM-dd", "yyyy/MM/dd", "MM/dd/yyyy", "dd/MM/yyyy", "dd.MM.yyyy", "MM-dd-yyyy", "dd-MM-yyyy", "MMM d, yyyy", "MMM d yyyy", "d MMM yyyy"]
    for fmt in formats {
      if fmt.contains("yyyy"), !hasFourDigitYear { continue }
      let f = DateFormatter()
      f.locale = Locale(identifier: "en_US_POSIX")
      f.timeZone = TimeZone(secondsFromGMT: 0)
      f.dateFormat = fmt
      if let d = f.date(from: t) { return dayPrecision(d) }
    }
    // 2-digit years (QIF `D11/02/26`): 1970-pivot window, 00–69 → 2000s.
    for fmt in ["MM/dd/yy", "dd.MM.yy", "MM-dd-yy"] {
      let f = DateFormatter()
      f.locale = Locale(identifier: "en_US_POSIX")
      f.timeZone = TimeZone(secondsFromGMT: 0)
      f.dateFormat = fmt
      f.twoDigitStartDate = Calendar(identifier: .gregorian).date(from: DateComponents(year: 1970, month: 1, day: 1))
      if let d = f.date(from: t) { return dayPrecision(d) }
    }
    // Bare 8-digit yyyymmdd.
    if t.count == 8, let n = Int(t) {
      let y = n / 10000, m = (n / 100) % 100, d = n % 100
      var comps = DateComponents(); comps.year = y; comps.month = m; comps.day = d
      comps.timeZone = TimeZone(secondsFromGMT: 0)
      if let date = Calendar(identifier: .gregorian).date(from: comps) {
        return dayPrecision(date)
      }
    }
    return nil
  }

  /// Whether a date format carries intraday time (mapper's ISO-8601 option
  /// does — those instants survive; day-only formats root to the day).
  /// Case-sensitive on purpose: `M` is month, `m` is minute.
  static func formatHasTime(_ format: String) -> Bool {
    format.contains("H") || format.contains("h") || format.contains("K")
      || format.contains("k") || format.contains("m") || format.contains("s")
      || format.contains("S") || format.contains("X") || format.contains("x")
      || format.contains("Z")
  }

  /// Locale-tolerant money → cents. Handles `$1,234.56` (US), `1.234,56`
  /// + `1234,56` (continental decimal comma), `(25.00)` parens, Swiss
  /// apostrophe grouping, and stray spaces/currency marks. A lone comma
  /// with a 3-digit fraction (`1,234`) keeps the US-thousands read; any
  /// other comma placement with no later dot reads as the decimal mark.
  /// Trailing/leading DR/CR handled by caller.
  public static func moneyCell(_ s: String) -> Int? {
    var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !t.isEmpty else { return nil }
    var negative = false
    if t.hasPrefix("(") && t.hasSuffix(")") {
      negative = true
      t = String(t.dropFirst().dropLast())
    }
    t = t.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.hasPrefix("-") { negative = true; t = String(t.dropFirst()) }
    else if t.hasPrefix("+") { t = String(t.dropFirst()) }
    // Currency marks are never grouping — drop them first.
    t = t.components(separatedBy: CharacterSet(charactersIn: "$£€¥₹")).joined()
    t = t.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !t.isEmpty else { return nil }
    // Decimal-comma detection: the last comma after the last dot (or a
    // lone comma with a non-thousands fraction) is the decimal mark.
    if let comma = t.lastIndex(of: ",") {
      let dot = t.lastIndex(of: ".")
      let frac = String(t[t.index(after: comma)...])
      let commaIsDecimal: Bool
      if let dot, dot > comma {
        commaIsDecimal = false // US "1,234.56"
      } else if dot == nil, frac.count == 3, frac.allSatisfy({ $0.isNumber }) {
        commaIsDecimal = false // US "1,234" thousands
      } else {
        commaIsDecimal = true // "1.234,56", "1234,56"
      }
      if commaIsDecimal {
        t = t.replacingOccurrences(of: ".", with: "")
        t = t.components(separatedBy: Self.groupingSet).joined()
        guard t.filter({ $0 == "," }).count == 1 else { return nil }
        t = t.replacingOccurrences(of: ",", with: ".")
      }
    }
    t = t.components(separatedBy: Self.groupingOrCommaSet).joined()
    guard !t.isEmpty, t.filter({ $0 == "." }).count <= 1,
      t.rangeOfCharacter(from: CharacterSet(charactersIn: "0123456789.").inverted) == nil
    else { return nil }
    guard let d = Decimal(string: t), !d.isNaN else { return nil }
    let scaled = d * 100
    var rounded = Decimal()
    var mut = scaled
    NSDecimalRound(&rounded, &mut, 0, .plain)
    let cents = NSDecimalNumber(decimal: rounded).intValue
    return negative ? -cents : cents
  }

  /// Grouping characters moneyCell drops (explicit escapes only — never
  /// invisible literals): space, underscore, apostrophe, NBSP, narrow
  /// NBSP, thin space (the same space variants `Money` normalizes).
  static let groupingSet = CharacterSet(charactersIn: " _'\u{00A0}\u{202F}\u{2009}")
  static let groupingOrCommaSet = groupingSet.union(CharacterSet(charactersIn: ","))
}

// MARK: - QIF

public enum QIFParser {
  /// Minimal QIF (!Type:Bank): D date, T amount, P payee, M memo, N check,
  /// ^ end. `C` (cleared status) is deliberately ignored — it carries no
  /// identity, so it must never become a `financialID`.
  ///
  /// Sign convention: QIF `T` follows the Quicken credit-positive read
  /// (deposits positive, withdrawals negative — e.g. `T-42.17` is $42.17
  /// OUT at Trader Joe's), the same family as OFX `TRNAMT` (see
  /// `OFXParser`, which keys off `TRNTYPE` and negates otherwise) and CAMT
  /// `CdtDbtInd` (DBIT = out). `ImportedRow` is outflow-positive, so `T`
  /// is negated on the way in — no per-account flip profile exists for QIF
  /// (unlike CSV `flipSigns`); a bank emitting outflow-positive QIF needs
  /// the parser revisited, not a silent pass-through.
  public static func parse(_ text: String) -> [ImportedRow] {
    var out: [ImportedRow] = []
    var date: Date?; var amount: Int?; var payee = ""; var memo = ""; var check: String?
    func flush() {
      if let d = date, let a = amount, a != 0 {
        let p = payee.trimmingCharacters(in: .whitespacesAndNewlines)
        let m = memo.trimmingCharacters(in: .whitespacesAndNewlines)
        if !p.isEmpty || !m.isEmpty {
          out.append(ImportedRow(date: d, payee: p.isEmpty ? m : p, amountCents: a, memo: m, checkNumber: check))
        }
      }
      date = nil; amount = nil; payee = ""; memo = ""; check = nil
    }
    for raw in text.components(separatedBy: .newlines) {
      let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !line.isEmpty else { continue }
      if line.hasPrefix("!") { continue }
      let code = line.prefix(1)
      let val = String(line.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
      switch code {
      case "D": date = CSVParser.parseDate(val, format: "auto")
      case "T": amount = CSVParser.moneyCell(val).map { -$0 } // credit-positive → outflow-positive
      case "P": payee = val
      case "M": memo = memo.isEmpty ? val : memo + " " + val
      case "N": check = val
      case "^": flush()
      default: break // incl. C (cleared flag) — never identity
      }
    }
    flush()
    return out
  }
}

// MARK: - OFX / QFX (SGML)

public enum OFXParser {
  /// Parses OFX 1.x SGML (and QFX — same grammar). Pulls every STMTTRN:
  /// DTPOSTED, TRNAMT, NAME/MEMO, FITID, CHECKNUM.
  public static func parse(_ text: String) -> [ImportedRow] {
    // OFX headers live above the first "<"; body is SGML without close tags
    // for leaf elements, so regex per STMTTRN block is the pragmatic read.
    let upper = text.uppercased()
    guard upper.contains("<OFX") || upper.contains("<STMTTRN") else { return [] }
    var out: [ImportedRow] = []
    let blockPattern = "<STMTTRN>(.*?)</STMTTRN>"
    guard let re = try? NSRegularExpression(pattern: blockPattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
    let ns = text as NSString
    let matches = re.matches(in: text, range: NSRange(location: 0, length: ns.length))
    // Fallback: split on <STMTTRN> when no closing tag exists.
    let blocks: [String] = matches.isEmpty
      ? text.components(separatedBy: "<STMTTRN>").dropFirst().map { String($0) }
      : matches.map { ns.substring(with: $0.range(at: 1)) }
    for b in blocks {
      let rawAmt = tagValue("TRNAMT", in: b).flatMap(CSVParser.moneyCell) ?? 0
      if rawAmt == 0 { continue }
      // Undated rows are skipped, never stamped as today (same leniency as
      // CSV `badDate`): a missing DTPOSTED carries no statement day, and
      // stamping `Date()` would scatter dedupe windows and balances.
      guard let dateRaw = tagValue("DTPOSTED", in: b), let date = ofxDate(dateRaw) else { continue }
      var payee = tagValue("NAME", in: b) ?? ""
      let memo = tagValue("MEMO", in: b) ?? ""
      if payee.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { payee = memo }
      let fid = tagValue("FITID", in: b)
      let check = tagValue("CHECKNUM", in: b)
      // ImportedRow is outflow-positive. Sign keys off TRNTYPE when the
      // bank sends one (DEBIT-family = money out, CREDIT-family = money
      // in); otherwise fall back to the classic credit-positive read
      // (negate TRNAMT).
      let type = (tagValue("TRNTYPE", in: b) ?? "").uppercased()
      let amt: Int
      if Self.inflowTypes.contains(type) {
        amt = -abs(rawAmt)
      } else if Self.outflowTypes.contains(type) {
        amt = abs(rawAmt)
      } else {
        amt = -rawAmt // unknown/missing type: legacy credit-positive read
      }
      out.append(ImportedRow(
        date: date, payee: payee, amountCents: amt, memo: memo,
        financialID: fid, checkNumber: check))
    }
    return out
  }

  /// OFX TRNTYPE direction sets (uppercased). Anything unrecognized falls
  /// back to amount-sign convention, so unknown types never flip a read.
  static let inflowTypes: Set<String> = ["CREDIT", "DEP", "DIRECTDEP", "INT", "DIV"]
  static let outflowTypes: Set<String> = [
    "DEBIT", "CHECK", "PAYMENT", "ATM", "POS", "FEE", "SRVCHG", "DIRECTDEBIT", "CASH",
  ]

  static func tagValue(_ tag: String, in block: String) -> String? {
    let pattern = "<\(tag)>([^<]*)"
    guard let re = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
    let ns = block as NSString
    guard let m = re.firstMatch(in: block, range: NSRange(location: 0, length: ns.length)) else { return nil }
    let v = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
    return v.isEmpty ? nil : v
  }

  static func ofxDate(_ s: String) -> Date? {
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    guard t.count >= 8 else { return nil }
    let ymd = String(t.prefix(8))
    return CSVParser.parseDate(ymd, format: "yyyyMMdd")
  }
}

// MARK: - CAMT.053 (XML, ISO 20022)

public enum CAMTParser {
  /// Pulls every <Ntry>: <Amt Ccy>, <CdtDbtInd> (DBIT = out), <BookgDt>,
  /// <AddtlNtryInf>/<Ustrd> for payee, <AcctSvcrRef>/<TxId> for fid.
  public static func parse(_ text: String) -> [ImportedRow] {
    // Case-insensitive gate: some banks emit lowercase `<ntry>`.
    let upper = text.uppercased()
    guard upper.contains("<NTRY") || upper.contains("<NTR") else { return [] }
    var out: [ImportedRow] = []
    guard let re = try? NSRegularExpression(
      pattern: "<Ntry[\\s>](.*?)</Ntry>",
      options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
    let ns = text as NSString
    let matches = re.matches(in: text, range: NSRange(location: 0, length: ns.length))
    for m in matches {
      let b = ns.substring(with: m.range(at: 1))
      let amtStr = firstGroup("<Amt[^>]*>([^<]+)</Amt>", in: b) ?? ""
      guard var cents = CSVParser.moneyCell(amtStr), cents != 0 else { continue }
      let ind = (firstGroup("<CdtDbtInd>([^<]+)</CdtDbtInd>", in: b) ?? "").uppercased()
      if ind == "CRDT" { cents = -abs(cents) } else { cents = abs(cents) }
      // Undated entries are skipped, never stamped as today (same leniency
      // as CSV `badDate` — see the OFX `DTPOSTED` guard above).
      guard let dateRaw = firstGroup("<BookgDt>.*?<Dt>([^<]+)</Dt>", in: b)
        ?? firstGroup("<ValDt>.*?<Dt>([^<]+)</Dt>", in: b),
        let date = CSVParser.parseDate(dateRaw, format: "auto")
      else { continue }
      let info = firstGroup("<AddtlNtryInf>([^<]+)</AddtlNtryInf>", in: b)
        ?? firstGroup("<Ustrd>([^<]+)</Ustrd>", in: b) ?? ""
      let fid = firstGroup("<AcctSvcrRef>([^<]+)</AcctSvcrRef>", in: b)
        ?? firstGroup("<TxId>([^<]+)</TxId>", in: b)
        ?? firstGroup("<EndToEndId>([^<]+)</EndToEndId>", in: b)
      out.append(ImportedRow(
        date: date,
        payee: info.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Bank entry" : info.trimmingCharacters(in: .whitespacesAndNewlines),
        amountCents: cents, memo: info, financialID: fid))
    }
    return out
  }

  static func firstGroup(_ pattern: String, in text: String) -> String? {
    guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return nil }
    let ns = text as NSString
    guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
      m.numberOfRanges > 1, m.range(at: 1).location != NSNotFound
    else { return nil }
    let v = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
    return v.isEmpty ? nil : v
  }
}

// MARK: - Dispatcher

public enum ImportFileKind: String, CaseIterable {
  case csv, qif, ofx, qfx, xml

  public static func kind(forExtension ext: String) -> ImportFileKind? {
    switch ext.lowercased() {
    case "csv", "tsv", "txt": return .csv
    case "qif": return .qif
    case "ofx": return .ofx
    case "qfx": return .qfx
    case "xml", "camt": return .xml
    default: return nil
    }
  }
}

public enum ImportDispatcher {
  public static func parse(filename: String, data: Data, csvProfile: CSVProfile? = nil) throws -> [ImportedRow] {
    guard !data.isEmpty else { throw ImportParseError.emptyFile }
    let ext = (filename as NSString).pathExtension
    guard let kind = ImportFileKind.kind(forExtension: ext.isEmpty ? "csv" : ext) else {
      throw ImportParseError.unsupportedExtension(ext)
    }
    // Bank files are ASCII/Latin-1/UTF-8; try UTF-8 then Latin-1.
    let text = String(data: data, encoding: .utf8)
      ?? String(data: data, encoding: .isoLatin1) ?? ""
    switch kind {
    case .csv:
      // TSV default when the name says so.
      var profile = csvProfile ?? CSVParser.sniff(text).profile
      if csvProfile == nil, ext.lowercased() == "tsv" { profile.delimiter = "\t" }
      return CSVParser.parse(text, profile: profile)
    case .qif: return QIFParser.parse(text)
    case .ofx, .qfx: return OFXParser.parse(text)
    case .xml: return CAMTParser.parse(text)
    }
  }
}

// MARK: - Dedupe

/// One row's import fate, computed in memory before any write.
public enum ImportDecision: Equatable {
  case fresh(ImportedRow)
  case duplicate(ImportedRow, reason: String)
  case reimportable(ImportedRow) // fid was deleted, opt-in re-import
}

public enum ImportDedupe {
  /// Exact first (`financialID` tag vs the note-embedded `⟦fid:…⟧` tag the
  /// committer writes), then fuzzy (same signed amount, date ±7d, payee
  /// similarity). Deleted-fid rows need the opt-in to come back.
  public static func classify(
    _ rows: [ImportedRow],
    existing: [BudgetTransaction],
    deletedFIDs: Set<String> = [],
    allowReimportDeleted: Bool = false,
    windowDays: Int = 7
  ) -> [ImportDecision] {
    let liveFIDs = Set(existing.filter { $0.deletedAt == nil }.compactMap { fidTag(in: $0) })
    // Soft-trash reservation: a trashed fid-tagged row still owns its fid,
    // so re-importing the same statement classifies duplicate (restore from
    // Trash) instead of resurrecting it as a fresh row. Expunged rows are
    // gone from `existing` — the deleted-FID ledger below covers those.
    let trashedFIDs = Set(existing.filter { $0.deletedAt != nil }.compactMap { fidTag(in: $0) })
    var seenInBatch = Set<String>()
    // Day numbers once per import: the fuzzy loop below is O(rows ×
    // history), so per-pair Calendar math would blow the <2s budget —
    // integer diffs after one pass instead.
    var txDays: [UUID: Int] = [:]
    txDays.reserveCapacity(existing.count)
    for tx in existing { txDays[tx.id] = CSVParser.dayNumber(for: tx.date) }
    return rows.map { row in
      if let fid = row.financialID {
        if liveFIDs.contains(fid) || !seenInBatch.insert(fid).inserted {
          return .duplicate(row, reason: "Already imported")
        }
        if trashedFIDs.contains(fid) {
          return .duplicate(row, reason: "In trash — restore it instead of re-importing")
        }
        if deletedFIDs.contains(fid) {
          return allowReimportDeleted ? .reimportable(row) : .duplicate(row, reason: "Deleted earlier — enable Re-import deleted to restore")
        }
      }
      if fuzzyMatch(row, dayNumber: CSVParser.dayNumber(for: row.date), in: existing, dayNumbers: txDays, windowDays: windowDays) != nil {
        return .duplicate(row, reason: "Looks like an existing entry")
      }
      return .fresh(row)
    }
  }

  public static func fuzzyMatch(_ row: ImportedRow, in existing: [BudgetTransaction], windowDays: Int = 7) -> BudgetTransaction? {
    var txDays: [UUID: Int] = [:]
    for tx in existing { txDays[tx.id] = CSVParser.dayNumber(for: tx.date) }
    return fuzzyMatch(row, dayNumber: CSVParser.dayNumber(for: row.date), in: existing, dayNumbers: txDays, windowDays: windowDays)
  }

  static func fuzzyMatch(_ row: ImportedRow, dayNumber rowDay: Int, in existing: [BudgetTransaction], dayNumbers: [UUID: Int], windowDays: Int) -> BudgetTransaction? {
    let target = normalizePayee(row.payee)
    return existing.first { tx in
      guard tx.deletedAt == nil, !tx.isOpeningBalance, tx.transferID == nil else { return false }
      // Signed match (plan 02 §5): inflows only match inflows, outflows
      // only outflows. Transfer legs are movement, never spend or income,
      // so they never fuzzy-match.
      guard tx.amountCents == row.amountCents else { return false }
      guard let txDay = dayNumbers[tx.id], abs(txDay - rowDay) <= windowDays else { return false }
      let cand = normalizePayee(tx.payee)
      if cand.isEmpty || target.isEmpty { return abs(txDay - rowDay) <= 1 }
      return cand.contains(target) || target.contains(cand) || similarity(cand, target) >= 0.6
    }
  }

  public static func normalizePayee(_ s: String) -> String {
    s.lowercased()
      .components(separatedBy: CharacterSet.alphanumerics.inverted).joined(separator: " ")
      .split(separator: " ").joined(separator: " ")
  }

  /// Jaccard over word sets — cheap, good enough for merchant strings.
  static func similarity(_ a: String, _ b: String) -> Double {
    let aw = Set(a.split(separator: " ")), bw = Set(b.split(separator: " "))
    guard !aw.isEmpty, !bw.isEmpty else { return 0 }
    return Double(aw.intersection(bw).count) / Double(aw.union(bw).count)
  }

  /// FIDs across EVERY account (live or trashed rows), plus the
  /// deleted-FID ledger with account scoping stripped. Per-account
  /// `classify` cannot see a hinted paystub leg that was Fixed into
  /// another account on first import, whose account was renamed or
  /// closed, or that now resolves ambiguously — its fid does not
  /// encode the account, so re-import would land it fresh and
  /// double-count the deposit. Hinted legs therefore also check this
  /// set globally; ordinary rows keep per-account semantics
  /// (synthetic statement fids legitimately collide across accounts).
  public static func allAccountFIDs(
    in transactions: [BudgetTransaction], deletedRaw: Set<String>
  ) -> (live: Set<String>, deleted: Set<String>) {
    let live = Set(transactions.compactMap { fidTag(in: $0) })
    var deleted: Set<String> = []
    for entry in deletedRaw {
      if let bar = entry.firstIndex(of: "|"),
        UUID(uuidString: String(entry[..<bar])) != nil
      {
        deleted.insert(String(entry[entry.index(after: bar)...]))
      } else {
        deleted.insert(entry)
      }
    }
    return (live, deleted)
  }

  /// FID the committer embeds in `note` as `⟦fid:XYZ⟧`.
  public static func fidTag(in tx: BudgetTransaction) -> String? {
    guard let r = tx.note.range(of: "⟦fid:") else { return nil }
    let rest = tx.note[r.upperBound...]
    guard let end = rest.firstIndex(of: "⟧") else { return nil }
    let fid = String(rest[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
    return fid.isEmpty ? nil : fid
  }

  public static func noteWithFID(memo: String, fid: String?) -> String {
    guard let fid, !fid.isEmpty else { return memo }
    if memo.contains("⟦fid:") { return memo }
    return memo.isEmpty ? "⟦fid:\(fid)⟧" : "\(memo) ⟦fid:\(fid)⟧"
  }

  /// Strip the embedded `⟦fid:…⟧` tag back out (export, display). Parses
  /// the tag boundaries — never a literal `replacingOccurrences`, which
  /// breaks when the note was edited around the tag. Drops one preceding
  /// space and trims, so `coffee ⟦fid:X⟧` → `coffee`, never `coffee `.
  public static func memoWithoutFID(_ note: String) -> String {
    guard let open = note.range(of: "⟦fid:") else { return note }
    let rest = note[open.upperBound...]
    guard let close = rest.firstIndex(of: "⟧") else { return note }
    var head = note[..<open.lowerBound]
    if head.hasSuffix(" ") { head = head.dropLast() }
    let stripped = String(head + rest[rest.index(after: close)...])
    return stripped.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

/// Deleted-FID ledger (UserDefaults): when a fid-tagged transaction is
/// trashed+emptied, its fid lands here so future imports stay excluded
/// unless the user opts into Re-import deleted.
///
/// Entries recorded with an account are stored `"<accountID>|<fid>"` and
/// only apply to that account. That matters for synthetic document fids
/// (`stmt:<date>:<cents>:r<ref>`), which are unique only per statement —
/// ref numbers restart monthly and collide across cards, so a global
/// ledger let one account's expunged charge block the same-shaped row in
/// every other account. Legacy bare entries (recorded before scoping, and
/// rows with no account) apply globally, as they always have; real FITIDs
/// are globally unique, so the legacy behavior remains correct for them.
public enum DeletedFIDStore {
  static func key(_ household: String) -> String { "dd.deletedFIDs.\(household)" }

  public static func load(household: String = "default") -> Set<String> {
    Set(UserDefaults.standard.stringArray(forKey: key(household)) ?? [])
  }

  /// FIDs applicable to one account: its scoped entries plus legacy bare
  /// entries, with the account prefix stripped.
  public static func load(forAccount accountID: UUID, household: String = "default") -> Set<String> {
    let prefix = "\(accountID.uuidString)|"
    var out: Set<String> = []
    for entry in load(household: household) {
      if entry.hasPrefix(prefix) {
        out.insert(String(entry.dropFirst(prefix.count)))
      } else if scopedAccount(of: entry) == nil {
        out.insert(entry)
      }
    }
    return out
  }

  /// The account a scoped entry belongs to, or nil for a bare entry.
  /// A bare fid that merely contains "|" but has no UUID head stays bare.
  static func scopedAccount(of entry: String) -> UUID? {
    guard let bar = entry.firstIndex(of: "|") else { return nil }
    return UUID(uuidString: String(entry[..<bar]))
  }

  public static func record(
    _ fids: [String], accountID: UUID? = nil, household: String = "default"
  ) {
    guard !fids.isEmpty else { return }
    var cur = load(household: household)
    for f in fids {
      if let accountID {
        cur.insert("\(accountID.uuidString)|\(f)")
      } else {
        cur.insert(f)
      }
    }
    UserDefaults.standard.set(Array(cur), forKey: key(household))
  }

  public static func clear(household: String = "default") {
    UserDefaults.standard.removeObject(forKey: key(household))
  }
}

// MARK: - Export (safety valve)

/// CSV safety-valve export (Dime iCloud-loss fear): the whole account ledger
/// as portable CSV via ShareSheet. No server involved.
public enum ImportExport {
  public static func csv(transactions: [BudgetTransaction], accountNickname: String) -> String {
    var lines = ["Date,Payee,Amount,Note,Check,FID"]
    let df = DateFormatter()
    df.locale = Locale(identifier: "en_US_POSIX")
    df.dateFormat = "yyyy-MM-dd"
    for tx in transactions.sorted(by: { $0.date < $1.date }) {
      let amount = String(format: "%.2f", Double(tx.amountCents) / 100.0)
      let fid = ImportDedupe.fidTag(in: tx) ?? ""
      lines.append([
        df.string(from: tx.date), esc(tx.payee), esc(amount),
        esc(ImportDedupe.memoWithoutFID(tx.note)),
        esc(tx.checkNumber ?? ""), esc(fid),
      ].joined(separator: ","))
    }
    _ = accountNickname
    return lines.joined(separator: "\n") + "\n"
  }

  static func esc(_ s: String) -> String {
    // Embedded commas, quotes, AND newlines quote the cell (RFC 4180) —
    // matches the quote-aware record splitter on the way back in.
    if s.contains(",") || s.contains("\"") || s.contains("\n") || s.contains("\r") {
      return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
    return s
  }
}
