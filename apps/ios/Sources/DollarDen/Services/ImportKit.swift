import Foundation

// MARK: - Offline import kit (plan 02 §5)
//
// Per-account, on-device parsers for CSV / QIF / OFX / QFX / CAMT.053.
// Pure Foundation — no server, no network, never requires sync. The queue
// lives in memory (`ImportQueue`); commit goes through `BudgetStore`
// envelopes in one batch (`commitImportedTransactions`).

/// One normalized bank row, before it becomes a `BudgetTransaction`.
public struct ImportedRow: Equatable, Identifiable {
  public let id: UUID
  /// Statement date (day precision is enough for dedupe windows).
  public var date: Date
  /// Raw payee/memo text from the file.
  public var payee: String
  /// Signed cents: positive = money OUT (spend), negative = money IN.
  /// `BudgetTransaction.amountCents` is outflow-positive for ordinary rows
  /// and sign-flipped for transfer legs; import commits map through
  /// `ImportCommit.signedToOutflow` so CSV debit/credit conventions land
  /// correctly. Inflows commit as negative-amount ordinary rows (the same
  /// shape `createTransfer` uses for the inbound leg), which keeps spend
  /// math untouched (income-group handling is the Budget tab's job).
  public var amountCents: Int
  public var memo: String
  /// Stable bank id when the file carries one (OFX FITID, CAMT refs).
  /// Drives exact dedupe; fuzzy covers the rest.
  public var financialID: String?
  public var checkNumber: String?

  public init(
    id: UUID = UUID(), date: Date, payee: String, amountCents: Int,
    memo: String = "", financialID: String? = nil, checkNumber: String? = nil
  ) {
    self.id = id
    self.date = date
    self.payee = payee
    self.amountCents = amountCents
    self.memo = memo
    self.financialID = financialID.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0.trimmingCharacters(in: .whitespacesAndNewlines) }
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

// MARK: - CSV

public enum CSVParser {
  /// Parse with an explicit profile (mapper UI). Amount cells go through a
  /// locale-tolerant money read (strips $, commas, spaces).
  public static func parse(_ text: String, profile: CSVProfile) -> [ImportedRow] {
    let delim = delimiterChar(profile.delimiter)
    var lines = splitLines(text)
    if lines.isEmpty { return [] }
    if profile.hasHeader { lines = Array(lines.dropFirst()) }
    var out: [ImportedRow] = []
    out.reserveCapacity(lines.count)
    for line in lines {
      if line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
      let cells = splitRow(line, delimiter: delim)
      guard let date = dateCell(cells, col: profile.dateColumn, format: profile.dateFormat) else { continue }
      let payee = cell(cells, profile.payeeColumn)
      let amount: Int?
      if profile.usesDebitCreditPair {
        let d = profile.debitColumn >= 0 ? moneyCell(cell(cells, profile.debitColumn)) : nil
        let c = profile.creditColumn >= 0 ? moneyCell(cell(cells, profile.creditColumn)) : nil
        let dv = d ?? 0, cv = c ?? 0
        if d == nil, c == nil { continue }
        amount = dv - cv // debit = out (positive), credit = in (negative)
      } else {
        guard profile.amountColumn >= 0 else { continue }
        var raw = cell(cells, profile.amountColumn)
        var suffixOut: Bool? = nil
        if profile.splitDebitCreditSuffix {
          let upper = raw.uppercased()
          if upper.hasSuffix(" DR") || upper.hasSuffix(" DR.") { suffixOut = true; raw = String(raw.dropLast(3)) }
          else if upper.hasSuffix(" CR") || upper.hasSuffix(" CR.") { suffixOut = false; raw = String(raw.dropLast(3)) }
        }
        guard var cents = moneyCell(raw) else { continue }
        // Parenthesized negatives: (25.00) = money out.
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("(") && trimmed.hasSuffix(")") { cents = abs(cents) }
        if let s = suffixOut { cents = s ? abs(cents) : -abs(cents) }
        amount = cents
      }
      guard var cents = amount else { continue }
      if profile.flipSigns { cents = -cents }
      if cents == 0 { continue }
      let memo = profile.noteColumn >= 0 ? cell(cells, profile.noteColumn) : ""
      let check = profile.checkColumn >= 0 ? cell(cells, profile.checkColumn) : nil
      let fid = profile.fidColumn >= 0 ? cell(cells, profile.fidColumn) : nil
      let cleanPayee = payee.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !cleanPayee.isEmpty || !memo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
      out.append(ImportedRow(
        date: date, payee: cleanPayee.isEmpty ? memo : cleanPayee,
        amountCents: cents, memo: memo,
        financialID: (fid?.isEmpty == false) ? fid : nil,
        checkNumber: check))
    }
    return out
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
    let profile = CSVProfile(
      delimiter: best, hasHeader: hasHeader,
      dateColumn: dateCol, payeeColumn: payeeCol, amountColumn: amountCol)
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
    text.components(separatedBy: .newlines)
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

  /// Accepts the mapper's explicit formats plus a broad `auto` sweep:
  /// ISO-8601, yyyy-MM-dd, MM/dd/yyyy, dd/MM/yyyy, dd.MM.yyyy, MMM d yyyy.
  public static func parseDate(_ s: String, format: String) -> Date? {
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !t.isEmpty else { return nil }
    if format != "auto" {
      let f = DateFormatter()
      f.locale = Locale(identifier: "en_US_POSIX")
      f.timeZone = TimeZone(secondsFromGMT: 0)
      f.dateFormat = format
      if let d = f.date(from: t) { return d }
      return nil
    }
    // ISO-8601 first (with/without time).
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withFullDate, .withDashSeparatorInDate]
    if let d = iso.date(from: String(t.prefix(10))) { return Calendar.current.startOfDay(for: d) }
    let isoFull = ISO8601DateFormatter()
    if let d = isoFull.date(from: t) { return d }
    let formats = ["yyyy-MM-dd", "yyyy/MM/dd", "MM/dd/yyyy", "dd/MM/yyyy", "dd.MM.yyyy", "MM-dd-yyyy", "dd-MM-yyyy", "MMM d, yyyy", "MMM d yyyy", "d MMM yyyy"]
    for fmt in formats {
      let f = DateFormatter()
      f.locale = Locale(identifier: "en_US_POSIX")
      f.timeZone = TimeZone(secondsFromGMT: 0)
      f.dateFormat = fmt
      if let d = f.date(from: t) { return Calendar.current.startOfDay(for: d) }
    }
    // Bare 8-digit yyyymmdd.
    if t.count == 8, let n = Int(t) {
      let y = n / 10000, m = (n / 100) % 100, d = n % 100
      var comps = DateComponents(); comps.year = y; comps.month = m; comps.day = d
      comps.timeZone = TimeZone(secondsFromGMT: 0)
      if let date = Calendar(identifier: .gregorian).date(from: comps) { return date }
    }
    return nil
  }

  /// Locale-tolerant money → cents. Strips $, £, €, commas, spaces, and
  /// apostrophes (Swiss grouping); trailing/leading DR/CR handled by caller.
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
    let strip = CharacterSet(charactersIn: "$£€¥₹, _'  ")
    t = t.components(separatedBy: strip).joined()
    guard !t.isEmpty, t.rangeOfCharacter(from: CharacterSet(charactersIn: "0123456789.").inverted) == nil else { return nil }
    guard let d = Decimal(string: t), !d.isNaN else { return nil }
    var scaled = d * 100
    var rounded = Decimal()
    var mut = scaled
    NSDecimalRound(&rounded, &mut, 0, .plain)
    let cents = NSDecimalNumber(decimal: rounded).intValue
    return negative ? -cents : cents
  }
}

// MARK: - QIF

public enum QIFParser {
  /// Minimal QIF (!Type:Bank): D date, T amount, P payee, M memo, N check, ^ end.
  public static func parse(_ text: String) -> [ImportedRow] {
    var out: [ImportedRow] = []
    var date: Date?; var amount: Int?; var payee = ""; var memo = ""; var check: String?; var fid: String?
    func flush() {
      if let d = date, let a = amount, a != 0 {
        let p = payee.trimmingCharacters(in: .whitespacesAndNewlines)
        let m = memo.trimmingCharacters(in: .whitespacesAndNewlines)
        if !p.isEmpty || !m.isEmpty {
          out.append(ImportedRow(date: d, payee: p.isEmpty ? m : p, amountCents: a, memo: m, financialID: fid, checkNumber: check))
        }
      }
      date = nil; amount = nil; payee = ""; memo = ""; check = nil; fid = nil
    }
    for raw in text.components(separatedBy: .newlines) {
      let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !line.isEmpty else { continue }
      if line.hasPrefix("!") { continue }
      let code = line.prefix(1)
      let val = String(line.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
      switch code {
      case "D": date = CSVParser.parseDate(val, format: "auto")
      case "T": amount = CSVParser.moneyCell(val)
      case "P": payee = val
      case "M": memo = memo.isEmpty ? val : memo + " " + val
      case "N": check = val
      case "C": fid = val // some exports use C for cleared/fid
      case "^": flush()
      default: break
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
      let amt = tagValue("TRNAMT", in: b).flatMap(CSVParser.moneyCell) ?? 0
      if amt == 0 { continue }
      let dateRaw = tagValue("DTPOSTED", in: b) ?? ""
      let date = ofxDate(dateRaw) ?? Date()
      var payee = tagValue("NAME", in: b) ?? ""
      let memo = tagValue("MEMO", in: b) ?? ""
      if payee.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { payee = memo }
      let fid = tagValue("FITID", in: b)
      let check = tagValue("CHECKNUM", in: b)
      // OFX TRNAMT: positive = credit (money IN). ImportedRow is
      // outflow-positive, so negate.
      out.append(ImportedRow(
        date: date, payee: payee, amountCents: -amt, memo: memo,
        financialID: fid, checkNumber: check))
    }
    return out
  }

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
    guard text.contains("<Ntry") || text.contains("<NTR") else { return [] }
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
      let dateRaw = firstGroup("<BookgDt>.*?<Dt>([^<]+)</Dt>", in: b)
        ?? firstGroup("<ValDt>.*?<Dt>([^<]+)</Dt>", in: b) ?? ""
      let date = CSVParser.parseDate(dateRaw, format: "auto") ?? Date()
      let info = firstGroup("<AddtlNtryInf>([^<]+)</AddtlNtryInf>", in: b)
        ?? firstGroup("<Ustrd>([^<]+)</Ustrd>", in: b) ?? ""
      let fid = firstGroup("<AcctSvcrRef>([^<]+)</AcctSvcrRef>", in: b)
        ?? firstGroup("<TxId>([^<]+)</TxId>", in: b)
        ?? firstGroup("<EndToEndId>([^<]+)</EndToEndId>", in: b)
      if info.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, cents == 0 { continue }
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
    var seenInBatch = Set<String>()
    return rows.map { row in
      if let fid = row.financialID {
        if liveFIDs.contains(fid) || !seenInBatch.insert(fid).inserted {
          return .duplicate(row, reason: "Already imported")
        }
        if deletedFIDs.contains(fid) {
          return allowReimportDeleted ? .reimportable(row) : .duplicate(row, reason: "Deleted earlier — enable Re-import deleted to restore")
        }
      }
      if let dup = fuzzyMatch(row, in: existing, windowDays: windowDays) {
        _ = dup
        return .duplicate(row, reason: "Looks like an existing entry")
      }
      return .fresh(row)
    }
  }

  public static func fuzzyMatch(_ row: ImportedRow, in existing: [BudgetTransaction], windowDays: Int = 7) -> BudgetTransaction? {
    let target = normalizePayee(row.payee)
    // Day-precision window (plan 02 §5 "±7d"): statement dates are
    // day-precision; time-of-day must not flip the boundary.
    let cal = Calendar.current
    let rowDay = cal.startOfDay(for: row.date)
    return existing.first { tx in
      guard tx.deletedAt == nil, !tx.isOpeningBalance else { return false }
      // ImportedRow is outflow-positive; BudgetTransaction ordinary rows are
      // too (transfer inbound legs are negative — never fuzzy-matched).
      guard tx.amountCents == row.amountCents else { return false }
      let days = abs(cal.dateComponents([.day], from: rowDay, to: cal.startOfDay(for: tx.date)).day ?? Int.max)
      guard days <= windowDays else { return false }
      let cand = normalizePayee(tx.payee)
      if cand.isEmpty || target.isEmpty { return days <= 1 }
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
}

/// Deleted-FID ledger (UserDefaults): when a fid-tagged transaction is
/// trashed+emptied, its fid lands here so future imports stay excluded
/// unless the user opts into Re-import deleted.
public enum DeletedFIDStore {
  static func key(_ household: String) -> String { "dd.deletedFIDs.\(household)" }

  public static func load(household: String = "default") -> Set<String> {
    Set(UserDefaults.standard.stringArray(forKey: key(household)) ?? [])
  }

  public static func record(_ fids: [String], household: String = "default") {
    guard !fids.isEmpty else { return }
    var cur = load(household: household)
    for f in fids { cur.insert(f) }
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
        esc(tx.note.replacingOccurrences(of: " ⟦fid:\(fid)⟧", with: "").replacingOccurrences(of: "⟦fid:\(fid)⟧", with: "")),
        esc(tx.checkNumber ?? ""), esc(fid),
      ].joined(separator: ","))
    }
    _ = accountNickname
    return lines.joined(separator: "\n") + "\n"
  }

  static func esc(_ s: String) -> String {
    if s.contains(",") || s.contains("\"") || s.contains("\n") {
      return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
    return s
  }
}

// MARK: - In-memory queue

/// The import queue never touches disk or sync until commit: pick → map →
/// preview → commit (`BudgetStore.commitImportedTransactions`).
public struct ImportQueue: Equatable {
  public var accountID: UUID
  public var filename: String
  public var rows: [ImportedRow]
  public var decisions: [ImportDecision]
  /// Row ids the user unchecked in preview.
  public var excludedIDs: Set<UUID> = []

  public init(accountID: UUID, filename: String, rows: [ImportedRow], decisions: [ImportDecision]) {
    self.accountID = accountID
    self.filename = filename
    self.rows = rows
    self.decisions = decisions
  }

  public var freshRows: [ImportedRow] {
    decisions.compactMap {
      switch $0 {
      case .fresh(let r), .reimportable(let r): return excludedIDs.contains(r.id) ? nil : r
      case .duplicate: return nil
      }
    }
  }

  public var duplicateCount: Int {
    decisions.filter {
      if case .duplicate = $0 { return true }
      return false
    }.count
  }
}
