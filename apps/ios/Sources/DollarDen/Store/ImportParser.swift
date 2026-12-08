import Foundation

// MARK: - Offline import worker (Plan 02 §5)
//
// Client-side file import: CSV / QIF / OFX / QFX per account. No Worker, no
// sync until the user commits — the commit rides the existing opaque
// envelope pipeline via `db.batch()`, so import never threatens the D1 free
// tier on its own. All parsing is pure (Service-layer Swift); the mapper
// remembers columns/date-format/delimiter/flip per account fingerprint.

// MARK: - Row + mapping

/// One parsed import row. Amounts are minor-unit cents (positive = money
/// in for two-column debit/credit layouts after sign resolution; the
/// caller decides the transaction direction from its account context).
public struct ImportRow: Equatable {
  public var date: Date
  public var payee: String
  public var amountCents: Int
  /// Stable bank id (OFX FITID, QIF check/reference, CSV column) for exact
  /// dedupe. Nil = fall back to fuzzy matching.
  public var financialId: String?
  public var note: String
  public var checkNumber: String?

  public init(
    date: Date, payee: String, amountCents: Int, financialId: String? = nil,
    note: String = "", checkNumber: String? = nil
  ) {
    self.date = date
    self.payee = payee
    self.amountCents = amountCents
    self.financialId = financialId
    self.note = note
    self.checkNumber = checkNumber
  }
}

/// Column mapping the CSV mapper sheet edits and `ImportMapperMemory`
/// remembers per account. Indexes are 0-based into the parsed row.
public struct ImportColumnMapping: Codable, Equatable {
  public var date: Int?
  public var payee: Int?
  /// Single amount column (signed). Mutually exclusive with debit/credit.
  public var amount: Int?
  /// Two-column layout: debit = money out, credit = money in.
  public var debit: Int?
  public var credit: Int?
  public var financialId: Int?
  public var note: Int?
  public var checkNumber: Int?
  public var dateFormat: String
  public var delimiter: String
  /// Flip the parsed sign (banks that export outflows as positive).
  public var flipSign: Bool
  public var hasHeader: Bool

  public init(
    date: Int? = nil, payee: Int? = nil, amount: Int? = nil,
    debit: Int? = nil, credit: Int? = nil, financialId: Int? = nil,
    note: Int? = nil, checkNumber: Int? = nil,
    dateFormat: String = "auto", delimiter: String = ",",
    flipSign: Bool = false, hasHeader: Bool = true
  ) {
    self.date = date
    self.payee = payee
    self.amount = amount
    self.debit = debit
    self.credit = credit
    self.financialId = financialId
    self.note = note
    self.checkNumber = checkNumber
    self.dateFormat = dateFormat
    self.delimiter = delimiter
    self.flipSign = flipSign
    self.hasHeader = hasHeader
  }
}

public enum ImportParseError: Error, Equatable {
  case emptyFile
  case missingRequiredColumn(String)
  case badDate(String)
  case badAmount(String)
}

// MARK: - CSV

public enum CSVImporter {
  /// Sniff the delimiter from the first line: most frequent of , ; \t |.
  public static func detectDelimiter(_ line: String) -> Character {
    let candidates: [Character] = [",", ";", "\t", "|"]
    var best: Character = ","
    var bestCount = 0
    for c in candidates {
      let n = line.filter { $0 == c }.count
      if n > bestCount { bestCount = n; best = c }
    }
    return best
  }

  /// Quote-aware split (RFC 4180 doubled quotes). Pure.
  public static func splitLine(_ line: String, delimiter: Character) -> [String] {
    var fields: [String] = []
    var current = ""
    var inQuotes = false
    var i = line.startIndex
    while i < line.endIndex {
      let ch = line[i]
      if ch == "\"" {
        let next = line.index(after: i)
        if inQuotes, next < line.endIndex, line[next] == "\"" {
          current.append("\"")
          i = line.index(after: next)
          continue
        }
        inQuotes.toggle()
      } else if ch == delimiter, !inQuotes {
        fields.append(current)
        current = ""
      } else {
        current.append(ch)
      }
      i = line.index(after: i)
    }
    fields.append(current)
    return fields.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
  }

  /// Date formats tried when `mapping.dateFormat == "auto"` (plus any
  /// explicit format first).
  public static let autoDateFormats = [
    "yyyy-MM-dd", "MM/dd/yyyy", "dd/MM/yyyy", "MM-dd-yyyy", "dd.MM.yyyy",
    "yyyy/MM/dd", "M/d/yyyy", "d/M/yyyy", "yyyyMMdd",
  ]

  public static func parseDate(_ raw: String, format: String) throws -> Date {
    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    let formats = format == "auto" ? autoDateFormats : [format] + autoDateFormats
    for f in formats {
      formatter.dateFormat = f
      if let d = formatter.date(from: text) { return d }
    }
    // ISO8601 with time (OFX-flavored CSV exports).
    let iso = ISO8601DateFormatter()
    if let d = iso.date(from: text) { return d }
    throw ImportParseError.badDate(raw)
  }

  /// Parse a human amount ("1,234.56", "($12.34)", "-5.00") into cents.
  /// Empty = 0 (lets debit/credit layouts leave one side blank).
  public static func parseAmountCents(_ raw: String) throws -> Int {
    var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if text.isEmpty { return 0 }
    var negative = false
    if text.hasPrefix("("), text.hasSuffix(")") {
      negative = true
      text = String(text.dropFirst().dropLast())
    }
    // Strip currency symbols and grouping separators; keep digits, one
    // decimal point, and a leading sign.
    let cleaned = text
      .replacingOccurrences(of: "$", with: "")
      .replacingOccurrences(of: "€", with: "")
      .replacingOccurrences(of: "£", with: "")
      .replacingOccurrences(of: ",", with: "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard let decimal = Decimal(string: cleaned), !decimal.isNaN else {
      throw ImportParseError.badAmount(raw)
    }
    var rounded = Decimal()
    var mutable = decimal * 100
    NSDecimalRound(&rounded, &mutable, 0, .plain)
    let cents = (rounded as NSDecimalNumber).intValue
    let signed = (cents < 0) ? cents : (negative ? -cents : cents)
    return negative ? -abs(signed) : signed
  }

  /// Parse full CSV text with an explicit mapping. Header row is skipped
  /// when `mapping.hasHeader`.
  public static func parse(text: String, mapping: ImportColumnMapping) throws -> [ImportRow] {
    let delimiter = mapping.delimiter.first ?? detectDelimiter(text)
    var lines = text.components(separatedBy: .newlines)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    guard !lines.isEmpty else { throw ImportParseError.emptyFile }
    if mapping.hasHeader { lines = Array(lines.dropFirst()) }
    guard mapping.date != nil else { throw ImportParseError.missingRequiredColumn("date") }
    guard mapping.payee != nil else { throw ImportParseError.missingRequiredColumn("payee") }
    guard mapping.amount != nil || mapping.debit != nil || mapping.credit != nil else {
      throw ImportParseError.missingRequiredColumn("amount")
    }
    func field(_ cols: [String], _ idx: Int?) -> String {
      guard let idx, idx < cols.count else { return "" }
      return cols[idx]
    }
    return try lines.map { line in
      let cols = splitLine(line, delimiter: delimiter)
      let date = try parseDate(field(cols, mapping.date), format: mapping.dateFormat)
      let amount: Int
      if let a = mapping.amount {
        amount = try parseAmountCents(field(cols, a))
      } else {
        let debit = try parseAmountCents(field(cols, mapping.debit))
        let credit = try parseAmountCents(field(cols, mapping.credit))
        amount = credit - debit
      }
      let signed = mapping.flipSign ? -amount : amount
      let fid = field(cols, mapping.financialId)
      return ImportRow(
        date: date,
        payee: field(cols, mapping.payee),
        amountCents: signed,
        financialId: fid.isEmpty ? nil : fid,
        note: field(cols, mapping.note),
        checkNumber: {
          let c = field(cols, mapping.checkNumber)
          return c.isEmpty ? nil : c
        }())
    }
  }

  /// Guess a mapping from a header row: matches common bank spellings
  /// (date/payee/amount/debit/credit/id/memo/check). Unmatched stays nil.
  public static func guessMapping(header: [String]) -> ImportColumnMapping {
    func index(of names: [String]) -> Int? {
      for (i, h) in header.enumerated() {
        let n = h.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if names.contains(n) { return i }
      }
      return nil
    }
    return ImportColumnMapping(
      date: index(of: ["date", "posted", "posting date", "transaction date"]),
      payee: index(of: ["payee", "description", "merchant", "name", "memo"]),
      amount: index(of: ["amount", "value", "net"]),
      debit: index(of: ["debit", "withdrawal", "paid out", "out"]),
      credit: index(of: ["credit", "deposit", "paid in", "in"]),
      financialId: index(of: ["id", "fitid", "reference", "ref", "transaction id"]),
      note: index(of: ["notes", "note", "details", "memo line"]),
      checkNumber: index(of: ["check", "check number", "cheque", "check #"]))
  }
}

// MARK: - QIF

public enum QIFImporter {
  /// Minimal QIF bank parser: `!Type:Bank` sections, records of D(date)
  /// T(amount) P(payee) N(check) M(memo) ending with `^`. Dates accept
  /// M/D'YY, M/D/YYYY, and YYYY-MM-DD.
  public static func parse(text: String) throws -> [ImportRow] {
    let lines = text.components(separatedBy: .newlines)
    var rows: [ImportRow] = []
    var date: Date?
    var amount: Int?
    var payee = ""
    var check: String?
    var memo = ""
    func flush() {
      guard let d = date, let a = amount else { return }
      rows.append(ImportRow(
        date: d, payee: payee.isEmpty ? memo : payee, amountCents: a,
        financialId: nil, note: payee.isEmpty ? "" : memo,
        checkNumber: check))
    }
    for raw in lines {
      let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !line.isEmpty else { continue }
      if line.hasPrefix("!") { continue }
      let key = line.prefix(1)
      let value = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
      switch key {
      case "D": date = try? parseQIFDate(value)
      case "T": amount = try? CSVImporter.parseAmountCents(value)
      case "P": payee = value
      case "N": check = value.isEmpty ? nil : value
      case "M": memo = memo.isEmpty ? value : memo + " " + value
      case "^":
        flush()
        date = nil; amount = nil; payee = ""; check = nil; memo = ""
      default: continue
      }
    }
    if rows.isEmpty { throw ImportParseError.emptyFile }
    return rows
  }

  static func parseQIFDate(_ raw: String) throws -> Date {
    // QIF apostrophe years: M/D'YY (apostrophe sometimes followed by space).
    let cleaned = raw.replacingOccurrences(of: "'", with: "/").replacingOccurrences(of: " ", with: "")
    for format in ["M/d/yyyy", "M/d/yy", "MM/dd/yyyy", "yyyy-MM-dd"] {
      let f = DateFormatter()
      f.locale = Locale(identifier: "en_US_POSIX")
      f.timeZone = TimeZone(secondsFromGMT: 0)
      f.dateFormat = format
      if let d = f.date(from: cleaned) { return d }
    }
    throw ImportParseError.badDate(raw)
  }
}

// MARK: - OFX / QFX (SGML)

public enum OFXImporter {
  /// SGML OFX/QFX parser (STMTTRN blocks). Reads FITID → financialId,
  /// DTPOSTED → date, TRNAMT → amount, NAME (+MEMO) → payee/note,
  /// CHECKNUM → checkNumber. OFX 2.x XML headers (`<?xml`, `<OFX>`) are
  /// tolerated by the same tag scanner.
  public static func parse(text: String) throws -> [ImportRow] {
    // Split into <STMTTRN> ... </STMTTRN> blocks (case-insensitive scan).
    let upper = text.uppercased()
    var rows: [ImportRow] = []
    var cursor = upper.startIndex
    while let open = upper.range(of: "<STMTTRN>", range: cursor..<upper.endIndex) {
      guard let close = upper.range(of: "</STMTTRN>", range: open.upperBound..<upper.endIndex)
      else { break }
      let block = String(text[open.upperBound..<close.lowerBound])
      if let row = try? parseBlock(block) { rows.append(row) }
      cursor = close.upperBound
    }
    if rows.isEmpty { throw ImportParseError.emptyFile }
    return rows
  }

  private static func tag(_ block: String, _ name: String) -> String? {
    // SGML values run to the next "<" (no closing tag required).
    guard let range = block.range(of: "<\(name)>", options: .caseInsensitive) else { return nil }
    let rest = block[range.upperBound...]
    let end = rest.firstIndex(of: "<") ?? block.endIndex
    let value = rest[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
    return value.isEmpty ? nil : value
  }

  private static func parseBlock(_ block: String) throws -> ImportRow {
    guard let amountRaw = tag(block, "TRNAMT"),
      let amount = try? CSVImporter.parseAmountCents(amountRaw)
    else { throw ImportParseError.badAmount(block) }
    guard let dateRaw = tag(block, "DTPOSTED") else { throw ImportParseError.badDate(block) }
    let payee = tag(block, "NAME") ?? tag(block, "MEMO") ?? ""
    let memo = tag(block, "MEMO") ?? ""
    return ImportRow(
      date: try parseOFXDate(dateRaw),
      payee: payee,
      amountCents: amount,
      financialId: tag(block, "FITID"),
      note: (tag(block, "NAME") == nil || memo == payee) ? "" : memo,
      checkNumber: tag(block, "CHECKNUM"))
  }

  /// OFX datetime: YYYYMMDD[HHMMSS[.xxx]][timezone]. Timezone suffix is
  /// dropped (device-local display owns zones); the date part decides the
  /// register day.
  static func parseOFXDate(_ raw: String) throws -> Date {
    let digits = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let prefix = String(digits.prefix(8))
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(secondsFromGMT: 0)
    f.dateFormat = "yyyyMMdd"
    if prefix.count == 8, let d = f.date(from: prefix) { return d }
    throw ImportParseError.badDate(raw)
  }
}

// MARK: - Mapper memory

/// Remembers the CSV mapping per account (keyed by an account fingerprint
/// the caller owns — account id, institution + last-4, etc.). In-memory +
/// Codable snapshot the caller persists; import never touches the network.
public struct ImportMapperMemory: Equatable {
  public var mappings: [String: ImportColumnMapping]
  public var lastUsed: [String: Date]

  public init(mappings: [String: ImportColumnMapping] = [:], lastUsed: [String: Date] = [:]) {
    self.mappings = mappings
    self.lastUsed = lastUsed
  }

  public mutating func remember(accountFingerprint: String, mapping: ImportColumnMapping, at: Date = Date()) {
    mappings[accountFingerprint] = mapping
    lastUsed[accountFingerprint] = at
  }

  public func mapping(for accountFingerprint: String) -> ImportColumnMapping? {
    mappings[accountFingerprint]
  }
}

// MARK: - Dedupe

/// Dedupe outcome: `new` rows are safe to commit, `duplicates` matched an
/// existing row or an earlier row in the same file.
public struct DedupeResult: Equatable {
  public var fresh: [ImportRow]
  public var duplicates: [ImportRow]

  public init(fresh: [ImportRow], duplicates: [ImportRow]) {
    self.fresh = fresh
    self.duplicates = duplicates
  }
}

public enum ImportDedupe {
  /// Split a parsed file into fresh vs duplicate rows.
  ///
  /// - Exact: `financialId` matches a known id (existing ledger or an
  ///   earlier row in this same file) — always a duplicate.
  /// - Fuzzy: same `amountCents` within ±`fuzzyWindowDays` days and
  ///   normalized-payee equality (case/whitespace/punctuation-insensitive).
  /// - `deletedFinancialIds`: ids the user deleted via "Reimport deleted"
  ///   opt-out — matching rows stay duplicates unless
  ///   `allowReimportDeleted` is set.
  public static func dedupe(
    rows: [ImportRow],
    existingFinancialIds: Set<String> = [],
    existingFingerprints: [(date: Date, payee: String, amountCents: Int)] = [],
    deletedFinancialIds: Set<String> = [],
    allowReimportDeleted: Bool = false,
    fuzzyWindowDays: Int = 7
  ) -> DedupeResult {
    var seenIds = existingFinancialIds
    // Fuzzy index: amount → sorted dates + normalized payees.
    var fuzzyIndex: [Int: [(date: Date, payee: String)]] = [:]
    for e in existingFingerprints {
      fuzzyIndex[e.amountCents, default: []].append((e.date, normalizePayee(e.payee)))
    }
    var fresh: [ImportRow] = []
    var duplicates: [ImportRow] = []
    for row in rows {
      if let fid = row.financialId, !fid.isEmpty {
        if deletedFinancialIds.contains(fid), !allowReimportDeleted {
          duplicates.append(row)
          continue
        }
        if seenIds.contains(fid) {
          duplicates.append(row)
          continue
        }
        seenIds.insert(fid)
        fuzzyIndex[row.amountCents, default: []].append((row.date, normalizePayee(row.payee)))
        fresh.append(row)
        continue
      }
      let norm = normalizePayee(row.payee)
      let window = Double(fuzzyWindowDays) * 86_400
      let hit = (fuzzyIndex[row.amountCents] ?? []).contains { entry in
        abs(entry.date.timeIntervalSince(row.date)) <= window && entry.payee == norm
      }
      if hit {
        duplicates.append(row)
      } else {
        fuzzyIndex[row.amountCents, default: []].append((row.date, norm))
        fresh.append(row)
      }
    }
    return DedupeResult(fresh: fresh, duplicates: duplicates)
  }

  /// Dedupe recall helper for tests/acceptance: fraction of a planted
  /// duplicate set caught at given fuzz. Pure.
  public static func normalizePayee(_ raw: String) -> String {
    raw.lowercased()
      .components(separatedBy: CharacterSet.alphanumerics.inverted)
      .filter { !$0.isEmpty }
      .joined(separator: " ")
  }
}
