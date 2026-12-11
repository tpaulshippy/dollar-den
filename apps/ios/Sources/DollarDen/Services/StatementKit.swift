import Foundation

// MARK: - Statement / document import kit
//
// Second import family beside `ImportKit` (CSV/QIF/OFX/CAMT text files):
// bank and card statements arrive as PDFs, and card apps as screenshots.
// This file is the platform-independent half of that pipeline — everything
// here is `Foundation` only, so every rule is unit-testable on macOS
// (`swift test`) without a device or a simulator.
//
// The contract is a `DocumentText`: one string per *visual* line, with
// run-together columns separated by spaces (wide gaps keep two or more),
// which is exactly what `pdftotext -layout` emits. `DocumentTextExtractor`
// (PDFKit character bounds, Vision OCR) fills it in; the parsers below
// never touch PDFKit or Vision.
//
// Two structural facts drive the generic readers:
//   1. A transaction row starts with a date and ends with a money token,
//      so the amount is always the right edge of the line.
//   2. A statement prints a `TOTAL THIS PERIOD` per section, which is the
//      reconciliation anchor — OCR/parse drops become math failures, not
//      silent balance drift.

// MARK: - Layout text

/// One page of layout-preserving text.
public struct LayoutPage: Equatable {
  public var lines: [String]

  public init(lines: [String] = []) {
    self.lines = lines
  }
}

/// Extracted document text plus how it was produced.
public struct DocumentText: Equatable {
  public var pages: [LayoutPage]
  /// True when Vision OCR produced at least one page (scanned PDF/image).
  public var usedOCR: Bool

  public init(pages: [LayoutPage] = [], usedOCR: Bool = false) {
    self.pages = pages
    self.usedOCR = usedOCR
  }

  public var lines: [String] { pages.flatMap(\.lines) }
  public var text: String { lines.joined(separator: "\n") }
  public var isEmpty: Bool { lines.allSatisfy { $0.trimmingCharacters(in: .whitespaces).isEmpty } }
}

// MARK: - Results

public enum ImportedDocumentKind: String, Equatable {
  case statement  // card/bank statement: many dated rows
  case paystub  // one net-pay income row
  case activityList  // app screenshot: payee-first list
  case unknown
}

/// Header arithmetic printed on page 1. Signed deltas as printed, so
/// `previous + every delta == newBalance` holds for credit cards (payments/
/// credits print with a minus sign) and for revolving accounts that charge
/// fees or interest (those are positive deltas).
public struct StatementHeader: Equatable {
  public var newBalanceCents: Int?
  public var previousBalanceCents: Int?
  public var purchasesCents: Int?
  public var paymentsCents: Int?
  public var creditsCents: Int?
  public var feesCents: Int?
  public var interestCents: Int?
  public var otherDebitsCents: Int?
  public var advancesCents: Int?
  public var transfersCents: Int?

  public init(
    newBalanceCents: Int? = nil, previousBalanceCents: Int? = nil,
    purchasesCents: Int? = nil, paymentsCents: Int? = nil, creditsCents: Int? = nil,
    feesCents: Int? = nil, interestCents: Int? = nil, otherDebitsCents: Int? = nil,
    advancesCents: Int? = nil, transfersCents: Int? = nil
  ) {
    self.newBalanceCents = newBalanceCents
    self.previousBalanceCents = previousBalanceCents
    self.purchasesCents = purchasesCents
    self.paymentsCents = paymentsCents
    self.creditsCents = creditsCents
    self.feesCents = feesCents
    self.interestCents = interestCents
    self.otherDebitsCents = otherDebitsCents
    self.advancesCents = advancesCents
    self.transfersCents = transfersCents
  }

  /// The summary has the anchors the equation needs. Credits and the
  /// optional charge lines may legitimately be absent.
  public var isComplete: Bool {
    newBalanceCents != nil && previousBalanceCents != nil
      && purchasesCents != nil && paymentsCents != nil
  }

  /// Previous balance plus every printed delta. Omitting fees/interest here
  /// flagged ordinary revolving statements as mismatches.
  public var computedBalanceCents: Int? {
    guard let p = previousBalanceCents, let b = purchasesCents,
      let pay = paymentsCents
    else { return nil }
    return p + b + pay + (creditsCents ?? 0) + (feesCents ?? 0)
      + (interestCents ?? 0) + (otherDebitsCents ?? 0)
      + (advancesCents ?? 0) + (transfersCents ?? 0)
  }
}

/// One reconciliation line shown above the preview.
public struct StatementCheck: Equatable {
  public var label: String
  /// Signed value the document printed (nil when the section printed only
  /// a label, never an amount).
  public var printedCents: Int?
  /// Signed value the parser recovered from the rows.
  public var parsedCents: Int
  /// True when both are present and equal. `false` with `printedCents ==
  /// nil` means "unverified", not "wrong" — read `isVerified`.
  public var matches: Bool

  public init(label: String, printedCents: Int?, parsedCents: Int, matches: Bool) {
    self.label = label
    self.printedCents = printedCents
    self.parsedCents = parsedCents
    self.matches = matches
  }

  public var isVerified: Bool { printedCents != nil }
  public var isMismatch: Bool { printedCents != nil && !matches }
}

/// Everything the import preview needs from one document.
public struct DocumentImportResult: Equatable {
  public var kind: ImportedDocumentKind
  public var rows: [ImportedRow]
  public var checks: [StatementCheck]
  public var header: StatementHeader
  /// Human-facing caveats ("payments are not itemized in this statement").
  public var notes: [String]
  /// The layout text, for the advanced "what did it read?" disclosure.
  public var text: String
  public var usedOCR: Bool

  public init(
    kind: ImportedDocumentKind, rows: [ImportedRow] = [],
    checks: [StatementCheck] = [], header: StatementHeader = StatementHeader(),
    notes: [String] = [], text: String = "", usedOCR: Bool = false
  ) {
    self.kind = kind
    self.rows = rows
    self.checks = checks
    self.header = header
    self.notes = notes
    self.text = text
    self.usedOCR = usedOCR
  }

  public var hasMismatch: Bool { checks.contains(where: \.isMismatch) }
}

// MARK: - Tiny regex helpers

/// `NSRegularExpression` wrapper: `first(_:)` returns capture groups for the
/// first match (`nil` when absent), `all(_:)` for every match. Patterns are
/// case-insensitive and newlines never appear inside a layout line, so no
/// dot-matches-newline option is needed.
struct LineRegex {
  let re: NSRegularExpression

  init(_ pattern: String) {
    // Patterns are literals in this file; a bad one is a programming error.
    re = try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
  }

  func first(_ s: String) -> [String?]? {
    let ns = s as NSString
    guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length))
    else { return nil }
    return (0..<m.numberOfRanges).map { i in
      let r = m.range(at: i)
      guard r.location != NSNotFound else { return nil }
      return ns.substring(with: r)
    }
  }

  func all(_ s: String) -> [[String?]] {
    let ns = s as NSString
    return re.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { m in
      (0..<m.numberOfRanges).map { i in
        let r = m.range(at: i)
        guard r.location != NSNotFound else { return nil }
        return ns.substring(with: r)
      }
    }
  }

  func matches(_ s: String) -> Bool {
    let ns = s as NSString
    return re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) != nil
  }
}

// MARK: - Line primitives

enum LineScan {
  /// Money token at the right edge of a line. Statements right-align
  /// amounts, so "ends with money" is the row discriminator; requiring the
  /// token to be last keeps reference numbers and dates from matching.
  // Money token grammar: `$` amounts may omit cents ("$25"), plain amounts
  // must carry a decimal ("25.00") so a trailing reference number is never
  // read as money. Parentheses, a leading sign before `$`, and a trailing
  // minus all appear in real statements and survive here; magnitude/sign are
  // resolved by `moneyToken`, which delegates the numeric read to the same
  // `moneyCell` the CSV importer uses (grouped thousands are handled there;
  // continental decimal commas are NOT recognized by these grammars yet).
  // `[>›»]` is the card-app chevron ("$62.15 >") — Vision reads it, and an
  // anchored read would drop those rows.
  static let moneyTailRE = LineRegex(
    #"(?:^|\s)(\(?[+\-]?\s*[$]\s*[+\-]?\s*[0-9][0-9,]*(?:[.][0-9]{1,2})?\)?-?|\(?[+\-]?\s*[0-9][0-9,]*[.][0-9]{1,2}\)?-?)\s*(CR|DR)?\s*[>›»]?\s*$"#)
  static let anyMoneyRE = LineRegex(
    #"([+\-])?\s*[$]?\s?([0-9][0-9,]*[.][0-9]{2})(?!\d)"#)
  static let anyDateRE = LineRegex(#"([0-9]{1,2})/([0-9]{1,2})/([0-9]{4})"#)
  static let dateLeadRE = LineRegex(
    #"^[ \t]*([0-9]{1,2})/([0-9]{1,2})(?:/([0-9]{2,4}))?[ \t]+(\S.*)$"#)
  /// Month-name lead ("Nov 13 …", "Nov. 13, 2026 …"): bank statements use
  /// these at least as often as slash dates, and dropping them lost rows.
  static let monthLeadRE = LineRegex(
    #"^[ \t]*(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*[.]?[ \t]+([0-9]{1,2})(?:,?[ \t]*([0-9]{2,4}))?[ \t]+(\S.*)$"#)
  /// ISO lead ("2026-11-13 …").
  static let isoLeadRE = LineRegex(
    #"^[ \t]*([0-9]{4})-([0-9]{1,2})-([0-9]{1,2})[ \t]+(\S.*)$"#)
  static let monthDateRE = LineRegex(
    #"^[ \t]*(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*[.]?[ \t]+([0-9]{1,2})(?:,?[ \t]*([0-9]{4}))?[ \t]*$"#)
  static let slashDateRE = LineRegex(
    #"^[ \t]*([0-9]{1,2})/([0-9]{1,2})(?:/([0-9]{2,4}))?[ \t]*$"#)
  static let monthNameAnywhereRE = LineRegex(
    #"\b(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*[.]?[ \t]+([0-9]{1,2})(?:,?[ \t]*([0-9]{2,4}))?\b"#)
  static let anyDate2RE = LineRegex(#"([0-9]{1,2})/([0-9]{1,2})/([0-9]{2})\b"#)
  static let pureMoneyRE = LineRegex(#"^[+\-]?[$]?[0-9][0-9,]*[.][0-9]{2}\s*(CR|DR)?$"#)
  static let digitsLeadRE = LineRegex(#"^([0-9]{2,6})[ \t]+(\S.*)$"#)
  static let pageFooterRE = LineRegex(#"page[ \t]+[0-9]+[ \t]+of[ \t]+[0-9]+"#)
  static let phoneRE = LineRegex(#"\b\d{3}-\d{3}-\d{4}\b"#)
  static let pointsRE = LineRegex(#"^[+\-]?[0-9][0-9,]*[ \t]*pts?[.]?$"#)
  static let stripPointsRE = LineRegex(#"\s*[+\-]?[0-9][0-9,]*[ \t]*pts?[.]?\s*$"#)
  static let locationRE = LineRegex(#"^[A-Za-z .'-]+,[ \t]*[A-Z]{2}(?:[ \t]+[0-9]{5})?$"#)

  struct MoneyTail {
    /// Always a magnitude; the sign lives in `negative`/`plus`/`credit`/`debit`.
    var cents: Int
    var negative: Bool
    var plus: Bool
    var credit: Bool
    var debit: Bool
    /// Everything before the amount, trimmed of the separating whitespace.
    var prefix: String
  }

  /// Parentheses, a leading/trailing minus, or `$-` all read as an explicit
  /// negative; `+` is explicit positive. The magnitude goes through
  /// `moneyCell` (grouping consistent with CSV; decimal-comma tokens are
  /// not matched by the grammars above yet).
  static func moneyToken(_ raw: String) -> (cents: Int, negative: Bool, plus: Bool)? {
    var t = raw.trimmingCharacters(in: .whitespaces)
    var negative = false
    let plus = t.contains("+")
    if t.hasPrefix("(") && t.hasSuffix(")") {
      negative = true
      t = String(t.dropFirst().dropLast())
    }
    if t.hasSuffix("-") {
      negative = true
      t = String(t.dropLast())
    }
    if let dash = t.firstIndex(of: "-") {
      // Any negative marker means negative — never toggle. "(-$10.00)"
      // and "-$10.00-" are double-marked negatives, not positives.
      negative = true
      t.remove(at: dash)
    }
    if t.hasPrefix("+") { t = String(t.dropFirst()) }
    t = t.replacingOccurrences(of: "$", with: "")
    // Bound the digit count before the Decimal read: `moneyCell` converts
    // through NSDecimalNumber.intValue, which wraps (not clamps) absurd
    // magnitudes — a 23-digit OCR/token string would otherwise import as
    // a plausible-looking garbage amount and could trap later sums.
    let digitCount = t.unicodeScalars.filter { CharacterSet.decimalDigits.contains($0) }.count
    guard digitCount <= 15 else { return nil }
    guard let cents = CSVParser.moneyCell(t), cents != 0 else { return nil }
    return (abs(cents), negative, plus)
  }

  static func moneyTail(_ line: String) -> MoneyTail? {
    let ns = line as NSString
    guard let m = moneyTailRE.re.firstMatch(
      in: line, range: NSRange(location: 0, length: ns.length))
    else { return nil }
    func group(_ i: Int) -> String? {
      let r = m.range(at: i)
      guard r.location != NSNotFound else { return nil }
      return ns.substring(with: r)
    }
    guard let raw = group(1), let token = moneyToken(raw) else { return nil }
    let prefix = ns.substring(to: m.range.location)
      .trimmingCharacters(in: .whitespaces)
    let suffix = group(2)?.uppercased()
    return MoneyTail(
      cents: token.cents,
      negative: token.negative,
      plus: token.plus,
      credit: suffix == "CR",
      debit: suffix == "DR",
      prefix: prefix)
  }

  /// First money token anywhere in a line. Paystubs print values beside
  /// unrelated left-hand content ("661 W Palo Verde St   11/13/2026"), so
  /// label readers cannot require the value to start the line.
  static func firstMoneyCents(in line: String) -> Int? {
    guard let g = anyMoneyRE.first(line), let raw = g[2] else { return nil }
    return CSVParser.moneyCell(raw)
  }

  /// First full date anywhere in a line (same mid-line reason). Accepts
  /// `M/D/YYYY`, `M/D/YY`, ISO, and month-name forms — paystubs print all.
  static func firstDate(in line: String, period: StatementPeriod) -> Date? {
    if let g = anyDateRE.first(line), let m = g[1].flatMap(Int.init),
      let d = g[2].flatMap(Int.init), let y = g[3].flatMap(Int.init),
      let date = period.resolve(month: m, day: d, year: y)
    {
      return date
    }
    if let g = isoAnywhere(in: line), let y = g.0,
      let date = period.resolve(month: g.1, day: g.2, year: y)
    {
      return date
    }
    if let g = anyDate2RE.first(line), let m = g[1].flatMap(Int.init),
      let d = g[2].flatMap(Int.init), let y = g[3].flatMap(Int.init),
      let date = period.resolve(month: m, day: d, year: y)
    {
      return date
    }
    if let g = monthNameAnywhereRE.first(line), let d = g[2].flatMap(Int.init),
      let name = g[1]?.lowercased(), let m = monthNumber(name),
      let date = period.resolve(month: m, day: d, year: g[3].flatMap(Int.init))
    {
      return date
    }
    return nil
  }

  private static func isoAnywhere(in line: String) -> (Int?, Int, Int)? {
    let re = LineRegex(#"([0-9]{4})-([0-9]{1,2})-([0-9]{1,2})"#)
    guard let g = re.first(line), let y = g[1].flatMap(Int.init),
      let m = g[2].flatMap(Int.init), let d = g[3].flatMap(Int.init)
    else { return nil }
    return (y, m, d)
  }

  /// Leading date plus the remainder of the line. Accepts slash
  /// (`MM/DD[/YY[YY]]`), ISO (`yyyy-MM-dd`), and month-name (`Nov 13…`)
  /// leads — all three appear on real statements.
  static func dateLead(_ text: String) -> (month: Int, day: Int, year: Int?, rest: String)? {
    if let g = dateLeadRE.first(text),
      let m = g[1].flatMap(Int.init), let d = g[2].flatMap(Int.init),
      let rest = g[4]
    {
      return (m, d, g[3].flatMap(Int.init), rest)
    }
    if let g = isoLeadRE.first(text),
      let y = g[1].flatMap(Int.init), let m = g[2].flatMap(Int.init),
      let d = g[3].flatMap(Int.init), let rest = g[4]
    {
      return (m, d, y, rest)
    }
    if let lead = monthNameLead(text) {
      return (lead.month, lead.day, lead.year, lead.rest)
    }
    return nil
  }

  /// Month-name lead with its remainder ("Nov 29 Corner Market …").
  static func monthNameLead(
    _ text: String
  ) -> (month: Int, day: Int, year: Int?, rest: String)? {
    guard let g = monthLeadRE.first(text), let day = g[2].flatMap(Int.init),
      let name = g[1]?.lowercased(), let month = monthNumber(name),
      let rest = g[4]
    else { return nil }
    return (month, day, g[3].flatMap(Int.init), rest)
  }

  /// A whole line that is just a slash date (activity group headers).
  static func standaloneSlashDate(
    _ text: String
  ) -> (month: Int, day: Int, year: Int?)? {
    guard let g = slashDateRE.first(text),
      let m = g[1].flatMap(Int.init), let d = g[2].flatMap(Int.init)
    else { return nil }
    return (m, d, g[3].flatMap(Int.init))
  }

  static func monthNameDate(_ line: String, calendar: Calendar = .current) -> (month: Int, day: Int, year: Int?)? {
    guard let g = monthDateRE.first(line), let dayText = g[2],
      let day = Int(dayText), let name = g[1]?.lowercased(),
      let month = monthNumber(name)
    else { return nil }
    return (month, day, g[3].flatMap(Int.init))
  }

  static func monthNumber(_ name: String) -> Int? {
    let names = [
      "jan": 1, "feb": 2, "mar": 3, "apr": 4, "may": 5, "jun": 6,
      "jul": 7, "aug": 8, "sep": 9, "oct": 10, "nov": 11, "dec": 12,
    ]
    return names[String(name.prefix(3))]
  }

  static func collapse(_ s: String) -> String {
    s.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
  }

  /// Drop a trailing rewards suffix ("+32 pts") so a combined location line
  /// ("Riverton, OR   +32 pts") still reads as a location.
  static func stripPoints(_ s: String) -> String {
    let ns = s as NSString
    guard let m = stripPointsRE.re.firstMatch(
      in: s, range: NSRange(location: 0, length: ns.length))
    else { return s }
    return ns.substring(to: m.range.location)
  }

  static func hasLetters(_ s: String, minimum: Int = 2) -> Bool {
    s.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count >= minimum
  }

  /// Header/footer/table-chrome lines that must never become rows, totals,
  /// sections, or continuation memos. Deliberately narrow: a merchant name
  /// must never be swallowed.
  static func isChrome(_ line: String) -> Bool {
    let t = collapse(line).lowercased()
    if t.isEmpty { return true }
    if pageFooterRE.matches(t) { return true }
    if t.contains("continued on next page") { return true }
    if t.hasPrefix("post date") || t.hasPrefix("trans date") { return true }
    if t == "transactions" || t == "amount" { return true }
    if t.contains("transaction description") { return true }
    if t.contains("account ending in") { return true }
    if t.contains("advice of deposit") { return true }
    // Page-header identity line ("NAME 1-888-551-5144 Bank") would otherwise
    // attach itself as a memo to the previous page's last row. Transaction
    // rows start with a date and often contain a merchant phone, so the rule
    // only applies to non-row lines (four real rows were dropped otherwise).
    if LineScan.dateLead(collapse(t)) == nil, phoneRE.matches(t) {
      return true
    }
    if pureMoneyRE.matches(t) { return true }
    return false
  }

  static func isoDay(_ date: Date) -> String {
    // Local calendar day, NOT GMT: row dates are local-midnight
    // (`CSVParser.dayPrecision`), so a GMT formatter shifts the fid date
    // a day back east of Greenwich — breaking exact dedupe after travel
    // or on another device. In US timezones both readings agree.
    let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
    return String(
      format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
  }

  /// Synthetic bank id for documents with no FITID: stable across
  /// re-imports of the same statement, so the exact-dedupe ledger catches
  /// repeats while fuzzy dedupe still covers overlapping statements.
  static func syntheticFID(prefix: String, date: Date, cents: Int, ref: String?, payee: String) -> String {
    let who = ImportDedupe.normalizePayee(payee)
    let tail = ref.map { "r\($0)" } ?? "n\(who.prefix(24))"
    return "\(prefix):\(isoDay(date)):\(cents):\(tail)"
  }
}

// MARK: - Statement period (year inference)

/// Statement date window. Printed rows usually carry only `MM/DD`, so the
/// year comes from the header; resolving against the window (instead of
/// "current year") keeps December statements that post January transactions
/// correct.
public struct StatementPeriod: Equatable {
  public var open: Date?
  public var close: Date?

  public init(open: Date? = nil, close: Date? = nil) {
    self.open = open
    self.close = close
  }

  static let periodRE = LineRegex(
    #"([0-9]{1,2}/[0-9]{1,2}/[0-9]{2,4})\s*[-–—]\s*([0-9]{1,2}/[0-9]{1,2}/[0-9]{2,4})"#)
  static let openRE = LineRegex(#"open date\s*:?\s*([0-9]{1,2}/[0-9]{1,2}/[0-9]{2,4})"#)
  static let closeRE = LineRegex(#"clos(?:ing|e) date\s*:?\s*([0-9]{1,2}/[0-9]{1,2}/[0-9]{2,4})"#)
  // No bare "through": a promo line ("offer through 12/31/2026") inside the
  // first 80 lines would otherwise be captured as the statement close and
  // the real close ignored.
  static let endingRE = LineRegex(
    #"(?:period ending|statement (?:date|period ending))\s*:?\s*([0-9]{1,2}/[0-9]{1,2}/[0-9]{2,4})"#)

  /// Parse the period from the document header lines.
  public static func detect(in lines: [String]) -> StatementPeriod {
    var open: Date?
    var close: Date?
    for line in lines.prefix(80) {
      if close == nil, let g = closeRE.first(line), let t = g[1] {
        close = CSVParser.parseDate(t, format: "auto")
      }
      if close == nil, let g = endingRE.first(line), let t = g[1] {
        close = CSVParser.parseDate(t, format: "auto")
      }
      if open == nil, let g = openRE.first(line), let t = g[1] {
        open = CSVParser.parseDate(t, format: "auto")
      }
      if open == nil || close == nil, let g = periodRE.first(line),
        let a = g[1], let b = g[2],
        let da = CSVParser.parseDate(a, format: "auto"),
        let db = CSVParser.parseDate(b, format: "auto")
      {
        if open == nil { open = min(da, db) }
        if close == nil { close = max(da, db) }
      }
      if open != nil, close != nil { break }
    }
    // Open/close assembled from unrelated lines can invert; normalize so
    // the ±45d window guard in `resolve` never rejects the whole statement.
    if let o = open, let c = close, o > c {
      open = c
      close = o
    }
    return StatementPeriod(open: open, close: close)
  }

  /// `MM/DD` → a day inside the statement window. Without a window, fall
  /// back to the most recent occurrence of that day (statements are past).
  public func resolve(month: Int, day: Int, year: Int?) -> Date? {
    var month = month
    var day = day
    // Day-first rows ("13/11/2026") cannot be a month of 13; swap when the
    // day-first reading is the only valid one.
    if month > 12, day >= 1, day <= 12 { swap(&month, &day) }
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = TimeZone(secondsFromGMT: 0)!
    func make(_ y: Int) -> Date? {
      var c = DateComponents()
      c.year = y
      c.month = month
      c.day = day
      c.timeZone = TimeZone(secondsFromGMT: 0)
      guard let d = utc.date(from: c) else { return nil }
      let got = utc.dateComponents([.month, .day], from: d)
      guard got.month == month, got.day == day else { return nil }
      return CSVParser.dayPrecision(d)
    }
    if let y = year {
      return make(y < 100 ? (y < 70 ? 2000 + y : 1900 + y) : y)
    }
    guard let anchor = close ?? open else {
      // No printed window: take the most recent past occurrence, not "this
      // calendar year" — a December statement imported in January must not
      // land eleven months in the future. The range reaches back far
      // enough for a Feb 29 row imported in a non-leap year.
      let now = Date()
      let thisYear = utc.dateComponents([.year], from: now).year ?? 2026
      let candidates = ((thisYear - 4)...thisYear).compactMap(make)
        .filter { $0 <= now.addingTimeInterval(86_400) }
      return candidates.max() ?? make(thisYear)
    }
    let anchorYear = Calendar.current.dateComponents([.year], from: anchor).year ?? 2026
    let candidates = ((anchorYear - 2)...(anchorYear + 2)).compactMap(make)
    func nearest(to target: Date, in pool: [Date]) -> Date? {
      pool.min { abs($0.timeIntervalSince(target)) < abs($1.timeIntervalSince(target)) }
    }
    if let open, let close {
      // Prefer a candidate inside the printed window. "Nearest to the
      // anchor" misyears long windows: for a Jan–Dec statement a June row
      // is nearer next June than this June and was dropped or future-dated.
      let inside = candidates.filter { $0 >= open && $0 <= close.addingTimeInterval(86_400) }
      if let best = nearest(to: anchor, in: inside) { return best }
    } else if let close {
      // Close-only (activity screenshots / paystubs anchor on "today"):
      // the latest occurrence not after the anchor (+2d tolerance), never
      // nearest — a January item seen in December is this January, not
      // next January 27 days in the future.
      let eligible = candidates.filter { $0 <= close.addingTimeInterval(2 * 86_400) }
      if let best = eligible.max() { return best }
    } else if let open {
      let eligible = candidates.filter { $0 >= open.addingTimeInterval(-2 * 86_400) }
      if let best = eligible.min() { return best }
    }
    guard let best = nearest(to: anchor, in: candidates) else { return nil }
    // A row further than ~7 weeks from either edge is not this statement's;
    // refusing beats stamping a wrong year on money.
    if let open, best < open.addingTimeInterval(-45 * 86_400) { return nil }
    if let close, best > close.addingTimeInterval(45 * 86_400) { return nil }
    return best
  }
}

// MARK: - Statement parser

/// Result of reading a statement's layout text.
public struct StatementParse: Equatable {
  public var rows: [ImportedRow] = []
  public var checks: [StatementCheck] = []
  public var header = StatementHeader()
  public var notes: [String] = []
  public var period = StatementPeriod()
}

public enum StatementParser {
  // The amount is anchored to end-of-line: with a greedy prefix, "$1,860.10"
  // would capture only "0.10" (leftmost match that reaches `$`).
  static let totalRE = LineRegex(
    #"\btotal\b.*\b(this period|for this (period|statement)|section)\b.*?(\(?[+\-]?\s*[$]?\s*[+\-]?\s*[0-9][0-9,]*(?:[.][0-9]{1,2})?\)?-?)\s*(CR|DR)?\s*$"#)
  static let moneyOnlyRE = LineScan.pureMoneyRE
  // The amount is captured as a whole token (group 3) so `$-500.00`,
  // `($500.00)`, and `$500` (no cents) parse like row amounts do; a bare
  // "Fees"/"Interest" label (no "Charged") is common summary shorthand.
  static let summaryRE = LineRegex(
    #"\b(purchases and other debits|payments and credits|previous balance|purchases|payments|other credits|fees charged|interest charged|other debits|balance transfers|advances|fees|interest)\s*([+\-])?\s*(\(?[+\-]?\s*[$]?\s*[+\-]?\s*[0-9][0-9,]*(?:[.][0-9]{1,2})?\)?-?)\s*(CR|DR)?"#)
  static let newBalanceRE = LineRegex(
    #"\bnew balance\s*(?:[=])?\s*([+\-]?\s*[$]?\s*[+\-]?\s*\(?[0-9][0-9,]*(?:[.][0-9]{1,2})?\)?-?)\s*(CR|DR)?"#)

  /// Read a card/bank statement. Rows are outflow-positive (spend `+`,
  /// credits/refunds `−`), matching `ImportedRow`.
  public static func parse(lines: [String]) -> StatementParse {
    var result = StatementParse()
    result.period = StatementPeriod.detect(in: lines)
    result.header = parseHeader(lines)
    let perspective = detectPerspective(lines)
    var section = Section(label: "", sign: 1)
    var rowIndex: Int? = nil
    var fidCounts: [String: Int] = [:]

    for raw in lines {
      let trimmed = raw.trimmingCharacters(in: .whitespaces)
      if trimmed.isEmpty { continue }
      if LineScan.isChrome(trimmed) { rowIndex = nil; continue }

      if let total = totalLine(trimmed) {
        flush(&section, &result, printed: total)
        rowIndex = nil
        continue
      }

      // Continuation before section detection: a wrapped memo line that
      // merely contains a section keyword ("…purchases of…") must not
      // split the section. True headers are excluded by isContinuation's
      // own sectionSign check.
      if let idx = rowIndex, isContinuation(trimmed) {
        let extra = LineScan.collapse(trimmed)
        let existing = result.rows[idx].memo
        result.rows[idx].memo = existing.isEmpty ? extra : existing + " · " + extra
        continue
      }

      if let sign = sectionSign(trimmed) {
        let label = sectionLabel(trimmed)
        // A section restated on the next page ("Purchases and Other Debits"
        // again after "Continued on Next Page", or "(continued)") is the SAME
        // section: its printed total arrives once, at the true end. Flushing
        // here split one section into two and made a correct statement look
        // unbalanced.
        if section.label.isEmpty {
          // Flush any pseudo-section rows gathered under no header first.
          flush(&section, &result)
          section = Section(label: label, sign: sign)
        } else if !sameSection(section.label, label, section.sign, sign) {
          flush(&section, &result)
          section = Section(label: label, sign: sign)
        }
        rowIndex = nil
        continue
      }

      if var row = row(
        from: raw, period: result.period, sectionSign: section.sign,
        perspective: perspective)
      {
        // Two same-day, same-amount, ref-less charges are both real. Keep the
        // first id stable and disambiguate repeats by occurrence, so exact
        // re-imports still dedupe and no legitimate row is dropped in-batch.
        if let base = row.financialID {
          let n = (fidCounts[base] ?? 0) + 1
          fidCounts[base] = n
          if n > 1 { row.financialID = "\(base)#\(n)" }
        }
        section.sumCents += row.amountCents
        section.count += 1
        result.rows.append(row)
        rowIndex = result.rows.count - 1
        continue
      }

      // Continuation memo (card statements wrap long descriptions).
      if let idx = rowIndex, isContinuation(trimmed) {
        let extra = LineScan.collapse(trimmed)
        let existing = result.rows[idx].memo
        result.rows[idx].memo = existing.isEmpty ? extra : existing + " · " + extra
        continue
      }
      // A date+money line that produced no row is lost money: record the
      // evidence on the section so flush can refuse a green check.
      if isDroppedRowLike(trimmed) { section.dropped += 1 }
      rowIndex = nil
    }
    flush(&section, &result)
    addHeaderCheck(&result)
    if perspective == .bank {
      result.notes.append(
        "Bank layout: withdrawals count as spending and deposits as income. A running-balance column, if present, is ignored.")
    }
    return result
  }

  /// Card statements sign in card terms (`-`/CR = money in); checking
  /// statements sign in account terms (`-` withdrawal = money out) and often
  /// end each row with a running balance. Detect which one this is from the
  /// language the document uses, so signs are not silently inverted.
  enum Perspective {
    case card
    case bank
  }

  static func detectPerspective(_ lines: [String]) -> Perspective {
    // Only short, amount-free lines can be labels. Prose on page 2 of a card
    // agreement can contain the word "deposit"; flipping on that would invert
    // every sign in the document.
    for line in lines.prefix(120) {
      let t = LineScan.collapse(line).lowercased()
      // Balance phrases must read as summary labels: at the line start, or
      // near it with a money tail ("Ending Balance $1,200.00"). A prose
      // mention mid-sentence ("…your ending balance may…") in a card
      // agreement must not flip the whole document to bank perspective.
      for phrase in ["ending balance", "beginning balance"] {
        if let range = t.range(of: phrase) {
          let offset = t.distance(from: t.startIndex, to: range.lowerBound)
          if offset == 0 || (offset <= 24 && LineScan.moneyTail(line) != nil) {
            return .bank
          }
        }
      }
      guard LineScan.moneyTail(line) == nil, t.count < 60 else { continue }
      if t.contains("withdrawals") || t.contains("deposits") { return .bank }
    }
    return .card
  }

  // MARK: header

  static func parseHeader(_ lines: [String]) -> StatementHeader {
    var header = StatementHeader()
    for line in lines {
      // A two-column page-1 summary can put two labeled values on one visual
      // line; read every match, not just the first.
      for groups in summaryRE.all(line) {
        guard let label = groups[1]?.lowercased(), let amountText = groups[3]
        else { continue }
        // moneyToken rejects $0.00 (a row guard); a printed zero in the
        // summary is still a printed line (fees $0 is common), so accept
        // an exact-zero read here — digit-capped like moneyToken.
        let token: (cents: Int, negative: Bool, plus: Bool)
        if let parsed = LineScan.moneyToken(amountText) {
          token = parsed
        } else {
          let stripped = amountText.filter { $0.isNumber || $0 == "." || $0 == "," }
          let digits = stripped.unicodeScalars.filter { CharacterSet.decimalDigits.contains($0) }.count
          guard digits <= 15, CSVParser.moneyCell(stripped) == 0 else { continue }
          token = (0, false, false)
        }
        let signed = signedDelta(
          label: label, op: groups[2], suffix: groups[4],
          tokenNegative: token.negative, magnitude: token.cents)
        apply(label: label, cents: signed, to: &header)
      }
      if header.newBalanceCents == nil, let groups = newBalanceRE.first(line),
        let amount = groups[1]
      {
        let suffix = groups[2]?.uppercased()
        if let token = LineScan.moneyToken(amount) {
          header.newBalanceCents =
            (token.negative || suffix == "CR") && suffix != "DR"
            ? -token.cents : token.cents
        } else {
          let stripped = amount.filter { $0.isNumber || $0 == "." || $0 == "," }
          if CSVParser.moneyCell(stripped) == 0 { header.newBalanceCents = 0 }
        }
      }
    }
    return header
  }

  /// Sign rule for a summary line: an explicit printed negative (operator,
  /// parentheses/token minus, or a CR suffix — e.g. a credit balance
  /// "Previous Balance $100.00 CR") reduces; an explicit plus/DR adds;
  /// otherwise the label decides (credits/payments reduce, charges add).
  static func signedDelta(
    label: String, op: String?, suffix: String?, tokenNegative: Bool, magnitude: Int
  ) -> Int {
    let sfx = suffix?.uppercased()
    if op == "-" || sfx == "CR" { return -abs(magnitude) }
    if op == "+" || sfx == "DR" { return abs(magnitude) }
    if tokenNegative { return -abs(magnitude) }
    let reducing = ["payments", "payments and credits", "other credits"]
    return reducing.contains(label) ? -abs(magnitude) : abs(magnitude)
  }

  static func apply(label: String, cents: Int, to header: inout StatementHeader) {
    switch label {
    case "previous balance":
      if header.previousBalanceCents == nil { header.previousBalanceCents = cents }
    case "purchases", "purchases and other debits":
      if header.purchasesCents == nil { header.purchasesCents = cents }
    case "payments", "payments and credits":
      if header.paymentsCents == nil { header.paymentsCents = cents }
    case "other credits":
      if header.creditsCents == nil { header.creditsCents = cents }
    case "fees charged", "fees":
      if header.feesCents == nil { header.feesCents = cents }
    case "interest charged", "interest":
      if header.interestCents == nil { header.interestCents = cents }
    case "other debits":
      if header.otherDebitsCents == nil { header.otherDebitsCents = cents }
    case "advances":
      if header.advancesCents == nil { header.advancesCents = cents }
    case "balance transfers":
      if header.transfersCents == nil { header.transfersCents = cents }
    default:
      break
    }
  }

  static func addHeaderCheck(_ result: inout StatementParse) {
    guard result.header.isComplete, let new = result.header.newBalanceCents,
      let computed = result.header.computedBalanceCents
    else { return }
    result.checks.insert(
      StatementCheck(
        label: "Statement math (previous + purchases − payments − credits)",
        printedCents: new, parsedCents: computed, matches: computed == new),
      at: 0)
  }

  // MARK: sections

  struct Section {
    var label: String
    var sign: Int
    var sumCents = 0
    var count = 0
    /// Row-like lines (date + money) that failed to parse into a row.
    /// Evidence that rows were lost, so a printed total can never look
    /// reconciled by accident.
    var dropped = 0
  }

  /// Header vocabulary: every word of the (post-colon) header core must be
  /// one of these. Substring matching alone fired on disclosure prose
  /// ("Interest charges accrue on your balance") and split sections
  /// mid-table, and on info lines ("Automatic Payments") whose sign then
  /// inverted the unsigned rows that followed.
  static let sectionWords: Set<String> = [
    "account", "purchases", "purchase", "payments", "payment", "credits", "credit",
    "fees", "fee", "advances", "advance", "charges", "charge", "finance", "interest",
    "debits", "debit", "withdrawals", "withdrawal", "deposits", "deposit",
    "refunds", "refund", "other", "and", "balance", "transfers", "transfer",
    "additions", "addition", "cash", "continued",
  ]

  static func sectionSign(_ line: String) -> Int? {
    if LineScan.moneyTail(line) != nil { return nil }
    let t = LineScan.collapse(line).lowercased()
    guard t.count <= 80 else { return nil }
    if t.contains("total") { return nil }
    // The header core is what follows the last colon (issuer prefixes like
    // "ACME CARD:" are not part of the section name). Shape-guard the core:
    // short, and every word in the header vocabulary.
    var core = t
    if let colon = t.range(of: ":", options: .backwards) {
      core = String(t[colon.upperBound...]).trimmingCharacters(in: .whitespaces)
    }
    core = core.replacingOccurrences(of: "(continued)", with: "continued")
    let words = core.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "-" })
      .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".:()")) }
    guard !words.isEmpty, words.count <= 7,
      words.allSatisfy({ sectionWords.contains($0) })
    else { return nil }
    let hasWithdrawal = core.contains("withdrawal")
    let hasDeposit = core.contains("deposit")
    // Combined deposits/withdrawals table: no single direction. Sign 0
    // means explicit row signs only (see `row`); flush stays unverified.
    if hasWithdrawal && hasDeposit { return 0 }
    if hasWithdrawal { return 1 }
    if hasDeposit { return -1 }
    if core.contains("payment") || core.contains("credit") || core.contains("refund") {
      return -1
    }
    if core.contains("purchase") || core.contains("debit") || core.contains("fee")
      || core.contains("advance") || core.contains("transfer") || core.contains("charge")
    {
      return 1
    }
    return nil
  }

  static func sectionLabel(_ line: String) -> String {
    let t = LineScan.collapse(line)
    if let colon = t.range(of: ":") {
      let tail = t[colon.upperBound...].trimmingCharacters(in: .whitespaces)
      if !tail.isEmpty { return tail }
    }
    return t
  }

  static func sameSection(_ a: String, _ b: String, _ aSign: Int, _ bSign: Int) -> Bool {
    aSign == bSign && normalizedSection(a) == normalizedSection(b)
  }

  /// "Purchases (continued)" and "Purchases continued:" are the same section.
  static func normalizedSection(_ s: String) -> String {
    var t = s.lowercased()
    t = t.replacingOccurrences(of: "(continued)", with: "")
    t = t.replacingOccurrences(of: "continued", with: "")
    t = t.replacingOccurrences(of: "…", with: "")
    return t.trimmingCharacters(in: CharacterSet(charactersIn: " :-\t"))
  }

  /// A printed `TOTAL THIS PERIOD` line: magnitude plus an explicit sign
  /// when the line itself carries one (parentheses/minus/CR = −1, DR = +1).
  /// Without an explicit sign the section's sign applies at flush time.
  /// Accepts the full money-token grammar (`($10.00)`, `$10.00-`, `$500`).
  static func totalLine(_ line: String) -> (magnitude: Int, explicitSign: Int?)? {
    guard let g = totalRE.first(line), let amount = g[3] else { return nil }
    let suffix = g[4]?.uppercased()
    if let token = LineScan.moneyToken(amount) {
      let explicit: Int? =
        (token.negative || suffix == "CR") ? -1 : (suffix == "DR" ? 1 : nil)
      return (token.cents, explicit)
    }
    // $0.00 total (fees sections print this): magnitude zero, no sign read.
    let stripped = amount.filter { $0.isNumber || $0 == "." || $0 == "," }
    guard CSVParser.moneyCell(stripped) == 0 else { return nil }
    return (0, suffix == "CR" ? -1 : (suffix == "DR" ? 1 : nil))
  }

  static func flush(
    _ section: inout Section, _ result: inout StatementParse,
    printed: (magnitude: Int, explicitSign: Int?)? = nil
  ) {
    // Rows under an unrecognized header ("Transactions" is chrome, not a
    // section) accumulate with an empty label. They are a pseudo-section:
    // their printed total must still produce a check, and at EOF an
    // unverified one — discarding both made such statements look fully
    // reconciled while nothing had been checked (and lost 1-row docs).
    guard !section.label.isEmpty || section.count > 0 || section.dropped > 0
    else { return }
    let label = section.label.isEmpty ? "Transactions" : section.label
    let dropped = section.dropped
    defer { section = Section(label: "", sign: section.sign) }
    guard let printed else {
      // Rows with no printed total stay visible as unverified, so a parse
      // with zero checks can never look like a passing parse.
      if section.count > 0 {
        result.checks.append(
          StatementCheck(
            label: "\(label) rows",
            printedCents: nil,
            parsedCents: section.sumCents,
            matches: false))
      }
      return
    }
    // An explicit sign on the total line itself wins; otherwise the
    // section's sign. A combined sign-0 section (Withdrawals and
    // Deposits) has no single printed direction: stay unverified.
    let sign = printed.explicitSign ?? (section.sign == 0 ? nil : section.sign)
    if section.count == 0 {
      if printed.magnitude != 0 {
        if dropped > 0 {
          // Row-like lines were lost — this is not the legitimate
          // "total only, not itemized" case. Surface it as a mismatch.
          result.checks.append(
            StatementCheck(
              label: "\(label) total",
              printedCents: sign.map { printed.magnitude * $0 },
              parsedCents: 0,
              matches: false))
        } else {
          result.notes.append(
            "\(label): \(Money.string(cents: printed.magnitude)) is not itemized in this document — add it by hand if you track it.")
        }
      }
      return
    }
    guard let sign else {
      result.checks.append(
        StatementCheck(
          label: "\(label) total",
          printedCents: nil,
          parsedCents: section.sumCents,
          matches: false))
      return
    }
    let signedPrinted = printed.magnitude * sign
    result.checks.append(
      StatementCheck(
        label: "\(label) total",
        printedCents: signedPrinted,
        parsedCents: section.sumCents,
        // Dropped row-like lines mean the parsed sum is incomplete even
        // when it happens to equal the printed total.
        matches: section.sumCents == signedPrinted && dropped == 0))
  }

  // MARK: rows

  /// One `date …money` line → row. Returns nil for anything that is not a
  /// transaction (headers, totals, prose).
  static func row(
    from line: String, period: StatementPeriod, sectionSign: Int,
    perspective: Perspective = .card
  ) -> ImportedRow? {
    guard var tail = LineScan.moneyTail(line) else { return nil }
    // Bank layouts put the amount and then a running balance at the line's
    // right edge. The last token is the balance; the amount is the one before
    // it. Reading the balance as the amount would import every row wrong.
    // Bank perspective only: on a card row the second-to-last money token
    // is usually a quantity/unit price ("STORE 2 @ 5.00  $10.00"), and
    // stripping it would import $5 instead of $10.
    if perspective == .bank {
      if let amount = LineScan.moneyTail(tail.prefix) {
        tail = amount
      } else if let bare = bareSignedIntegerTail(tail.prefix) {
        // Bank amounts are sometimes plain signed integers ("-25")
        // followed by the balance — no $ and no decimal, so moneyTail
        // cannot see them. The explicit sign keeps refs/quantities out.
        tail = bare
      }
    }
    guard let lead = LineScan.dateLead(tail.prefix) else { return nil }
    guard let date = period.resolve(month: lead.month, day: lead.day, year: lead.year)
    else { return nil }

    var rest = lead.rest.trimmingCharacters(in: .whitespaces)
    var reference: String? = nil
    // Optional transaction date, then optional reference number, mirroring
    // the common `Post / Trans / Ref# / Description / Amount` table.
    if let trans = LineScan.dateLead(rest) {
      rest = trans.rest.trimmingCharacters(in: .whitespaces)
    }
    if let g = LineScan.digitsLeadRE.first(rest), let ref = g[1], ref.count >= 3,
      let after = g[2]
    {
      reference = ref
      rest = after
    }

    let payee = cleanPayee(rest)
    guard !payee.isEmpty, LineScan.hasLetters(payee) else { return nil }

    // Sign resolution. DR is always money out and CR always money in. A bare
    // minus flips meaning with the document's perspective (card: a credit;
    // bank: a withdrawal), and a signless row takes its section's direction —
    // a payment row printed without CR must not import as spending.
    let sign: Int
    if tail.debit {
      sign = 1
    } else if tail.credit {
      sign = -1
    } else if tail.negative {
      sign = perspective == .bank ? 1 : -1
    } else if tail.plus {
      // A bare "+" inside an explicit money-in section (Payments/Credits)
      // is that section's payment, not spending — on cards the section
      // wins over the plus. Bank refunds in a withdrawals section still
      // win via perspective below (sectionSign is +1 there).
      sign = (perspective == .card && sectionSign == -1) ? -1
        : (perspective == .bank ? -1 : 1)
    } else {
      sign = sectionSign == 0 ? 1 : sectionSign
    }
    let cents = tail.cents * sign
    guard cents != 0 else { return nil }

    let fid = LineScan.syntheticFID(
      prefix: "stmt", date: date, cents: cents, ref: reference, payee: payee)
    let memo = reference.map { "Ref \($0)" } ?? ""
    return ImportedRow(
      date: date, payee: payee, amountCents: cents, memo: memo, financialID: fid)
  }

  static let bareSignedIntRE = LineRegex(#"^(.*)[ \t]([+\-][0-9][0-9,]*)$"#)

  /// Trailing signed plain-integer token ("GROCERY -25" → 2500¢ out) as a
  /// MoneyTail, for bank rows whose amount has no $/decimal. Digit-capped.
  static func bareSignedIntegerTail(_ prefix: String) -> LineScan.MoneyTail? {
    guard let g = bareSignedIntRE.first(prefix), let head = g[1],
      let token = g[2], token.count >= 2
    else { return nil }
    let negative = token.hasPrefix("-")
    let digits = token.dropFirst().replacingOccurrences(of: ",", with: "")
    guard digits.count <= 12, let value = Int(digits) else { return nil }
    return LineScan.MoneyTail(
      cents: value * 100, negative: negative, plus: !negative,
      credit: false, debit: false,
      prefix: head.trimmingCharacters(in: .whitespaces))
  }

  static func cleanPayee(_ s: String) -> String {
    var t = LineScan.collapse(s)
    t = t.trimmingCharacters(in: CharacterSet(charactersIn: " *-:\t"))
    return t
  }

  /// Date-led + money-tailed but unparseable as a row (bad date, no payee
  /// letters, …): a transaction the reader dropped, counted at flush.
  static func isDroppedRowLike(_ line: String) -> Bool {
    LineScan.dateLead(line) != nil && LineScan.moneyTail(line) != nil
  }

  static func isContinuation(_ line: String) -> Bool {
    guard !LineScan.isChrome(line) else { return false }
    guard line.count <= 160, LineScan.hasLetters(line, minimum: 3) else { return false }
    if LineScan.moneyTail(line) != nil { return false }
    if LineScan.dateLead(line) != nil { return false }
    if sectionSign(line) != nil { return false }
    return true
  }
}

// MARK: - Paystub parser

/// Paystubs are one income row, not a ledger: net pay on the pay date.
public enum PaystubParser {
  public static func looksLikePaystub(_ lines: [String]) -> Bool {
    let text = lines.joined(separator: "\n").uppercased()
    let hasNet = text.contains("NET PAY")
    let hasDate = text.contains("PAY DATE")
    return hasNet && (hasDate || text.contains("EARNINGS STATEMENT"))
  }

  /// `labelValue`-style layout (label on its own line, value beneath) plus
  /// the same-line form. Values are searched within the next few non-empty
  /// lines, which survives both pdftotext and PDFKit reconstructions.
  public static func parse(lines: [String], today: Date = Date()) -> DocumentImportResult? {
    guard looksLikePaystub(lines) else { return nil }
    let nonEmpty = lines.map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
    let period = StatementPeriod(close: today)

    let payDate = searchValue(after: ["PAY DATE"], in: nonEmpty) { line in
      LineScan.firstDate(in: line, period: period)
    }
    let netCents = searchValue(after: ["NET PAY"], in: nonEmpty) { line in
      LineScan.firstMoneyCents(in: line)
    }.map { abs($0) }
    let grossCents = searchValue(after: ["GROSS PAY"], in: nonEmpty) { line in
      LineScan.firstMoneyCents(in: line)
    }.map { abs($0) }
    let employer = searchEmployer(in: nonEmpty)
    let periodText = searchValue(after: ["PAY PERIOD"], in: nonEmpty) { line in
      StatementPeriod.periodRE.first(line).flatMap { $0[0] }
    }

    guard let payDate, let netCents, netCents > 0 else { return nil }
    let name = employer ?? "Paycheck"
    var memoParts = ["Net pay"]
    if let periodText { memoParts.append("pay period \(periodText)") }
    if let grossCents { memoParts.append("gross \(Money.string(cents: grossCents))") }
    let memo = memoParts.joined(separator: " · ")
    let employerSlug = ImportDedupe.normalizePayee(name).prefix(24)
    let singleFID =
      "paystub:\(LineScan.isoDay(payDate)):\(netCents):\(employerSlug)"
    var checks: [StatementCheck] = []
    if let grossCents {
      checks.append(
        StatementCheck(
          label: "Net pay is not more than gross pay",
          printedCents: grossCents, parsedCents: netCents,
          matches: netCents <= grossCents))
    }
    var notes = [
      "If you import this stub again, we'll spot it by its pay date and net amount, so nothing lands twice."
    ]
    let legs = distributionLegs(in: nonEmpty)
    let legSum = legs.reduce(0) { $0 + $1.cents }
    if legs.count >= 2, legSum == netCents {
      var rows: [ImportedRow] = []
      var fidCounts: [String: Int] = [:]
      for leg in legs {
        var fid =
          "paystub:\(LineScan.isoDay(payDate)):\(leg.cents):\(employerSlug):\(hintSlug(for: leg.hint))"
        let n = (fidCounts[fid] ?? 0) + 1
        fidCounts[fid] = n
        if n > 1 { fid += "#\(n)" }
        rows.append(
          ImportedRow(
            date: payDate, payee: name, amountCents: -leg.cents,
            memo: "\(memo) · direct deposit to \(leg.hint)",
            financialID: fid, accountHint: leg.hint))
      }
      checks.append(
        StatementCheck(
          label: "Deposits add up to net pay",
          printedCents: netCents, parsedCents: legSum, matches: true))
      notes[0] =
        "If you import this stub again, we'll spot it by its pay date and each deposit amount, so nothing lands twice."
      notes.append(
        "This stub splits net pay across \(legs.count) deposits — each row below is one deposit. Tap the pencil on a row to change its account if needed.")
      return DocumentImportResult(
        kind: .paystub, rows: rows, checks: checks, notes: notes,
        text: lines.joined(separator: "\n"))
    }
    if !legs.isEmpty {
      notes.append(
        "Found deposit lines totaling \(Money.string(cents: legSum)), which doesn't match net pay \(Money.string(cents: netCents)) — imported as one paycheck. Import each account's statement, or fix the row amount, to split it.")
    }
    let row = ImportedRow(
      date: payDate, payee: name, amountCents: -netCents, memo: memo,
      financialID: singleFID)
    return DocumentImportResult(
      kind: .paystub,
      rows: [row],
      checks: checks,
      notes: notes,
      text: lines.joined(separator: "\n"))
  }

  /// Hint slug for a split-leg fid: normalized payee with spaces removed,
  /// capped at 24 chars (the hint is already sanitized, so no digits of a
  /// full account number can appear here).
  static func hintSlug(for hint: String) -> String {
    String(
      ImportDedupe.normalizePayee(hint)
        .replacingOccurrences(of: " ", with: "").prefix(24))
  }

  /// Mask any digit sequence of 5+ (contiguous, or grouped by
  /// space/tab/hyphen/comma like "1234 5678 9012") to `****` + last 4
  /// digits, collapse whitespace, cap at ~48 chars. Full account
  /// numbers must never reach a hint, memo, or fid.
  static func sanitizeAccountHint(_ raw: String) -> String {
    var t = raw
    if let re = try? NSRegularExpression(pattern: #"\d(?:[ \t\-,\u00A0]*\d){4,}"#) {
      let ns = t as NSString
      let matches = re.matches(in: t, range: NSRange(location: 0, length: ns.length))
      if !matches.isEmpty {
        let mutable = NSMutableString(string: t)
        for m in matches.reversed() {
          let run = ns.substring(with: m.range)
          let digits = run.filter { $0.isNumber }
          mutable.replaceCharacters(
            in: m.range, with: "****\(digits.suffix(4))")
        }
        t = mutable as String
      }
    }
    if let re = try? NSRegularExpression(pattern: #"\d{5,}"#) {
      let ns = t as NSString
      let matches = re.matches(in: t, range: NSRange(location: 0, length: ns.length))
      if !matches.isEmpty {
        let mutable = NSMutableString(string: t)
        for m in matches.reversed() {
          let run = ns.substring(with: m.range)
          mutable.replaceCharacters(
            in: m.range, with: "****\(String(run.suffix(4)))")
        }
        t = mutable as String
      }
    }
    t = t.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    if t.count > 48 {
      t = String(t.prefix(48)).trimmingCharacters(in: .whitespaces)
    }
    t = t.trimmingCharacters(in: CharacterSet(charactersIn: " -:·•/|"))
    return LineScan.collapse(t)
  }

  /// Label text of a distribution line: money token(s) removed (when
  /// `stripMoney`), "DIRECT DEPOSIT"/"DISTRIBUTION" words removed, leading
  /// punctuation trimmed, whitespace collapsed.
  static func distributionLabel(from line: String, stripMoney: Bool) -> String {
    var t = line
    if stripMoney {
      if let re = try? NSRegularExpression(
        pattern: #"[+\-]?\s*[$]?\s*[0-9][0-9,]*[.][0-9]{2}"#)
      {
        let ns = t as NSString
        t = re.stringByReplacingMatches(
          in: t, range: NSRange(location: 0, length: ns.length), withTemplate: " ")
      }
      t = t.replacingOccurrences(of: "$", with: " ")
    }
    for phrase in ["DIRECT DEPOSIT", "DISTRIBUTION"] {
      t = t.replacingOccurrences(of: phrase, with: " ", options: [.caseInsensitive])
    }
    t = LineScan.collapse(t)
    t = t.trimmingCharacters(in: CharacterSet(charactersIn: " -:·•/|"))
    return LineScan.collapse(t)
  }

  static let distributionStopLabels = [
    "NET PAY", "GROSS PAY", "PAY DATE", "PAY PERIOD", "DEDUCTIONS",
    "FEDERAL TAX", "STATE TAX", "TAX", "EMPLOYER", "PAID TO",
    "EARNINGS STATEMENT",
  ]

  /// Direct-deposit distribution legs, scanned from the first
  /// "DIRECT DEPOSIT"/"DISTRIBUTION" header (or a repeated-prefix leg
  /// line) for at most ~24 lines. Supports same-line legs, a label line
  /// followed by a bare amount line (pending-label pairing), and
  /// repeated `DIRECT DEPOSIT - …` lines. Conservative: NET PAY/TOTAL/
  /// SSN/SOCIAL lines and digit-led labels are rejected, and scanning
  /// stops at a stop-label once a leg exists.
  static func distributionLegs(
    in lines: [String]
  ) -> [(hint: String, cents: Int)] {
    guard
      let firstHeader = lines.firstIndex(where: { line in
        let upper = line.uppercased()
        return upper.contains("DIRECT DEPOSIT") || upper.contains("DISTRIBUTION")
      })
    else { return [] }
    let end = min(lines.count, firstHeader + 24)
    var legs: [(hint: String, cents: Int)] = []
    var pendingLabel: String? = nil
    for idx in firstHeader..<end {
      let line = lines[idx].trimmingCharacters(in: .whitespaces)
      if line.isEmpty { continue }
      let upper = line.uppercased()
      let isStop = distributionStopLabels.contains {
        labelRange(in: upper, label: $0) != nil
      }
      if isStop {
        if !legs.isEmpty { break }
        pendingLabel = nil
        continue
      }
      if upper.contains("NET PAY") {
        if !legs.isEmpty { break }
        pendingLabel = nil
        continue
      }
      if upper.contains("TOTAL") {
        pendingLabel = nil
        continue
      }
      if upper.contains("SSN") || upper.contains("SOCIAL") {
        pendingLabel = nil
        continue
      }
      if let rawCents = LineScan.firstMoneyCents(in: line), rawCents != 0 {
        let cents = abs(rawCents)
        let label = distributionLabel(from: line, stripMoney: true)
        let hintSourceRaw: String?
        if label.isEmpty {
          hintSourceRaw = pendingLabel
        } else if let first = label.first, first.isNumber {
          // Digit-led/address (or left-column) text beside the amount:
          // discard it, fall back to a pending label if there is one.
          hintSourceRaw = pendingLabel
        } else {
          hintSourceRaw = label
        }
        guard let source = hintSourceRaw else {
          pendingLabel = nil
          continue
        }
        if let first = source.first, first.isNumber {
          pendingLabel = nil
          continue
        }
        let sourceUpper = source.uppercased()
        if sourceUpper.contains("SSN") || sourceUpper.contains("SOCIAL") {
          pendingLabel = nil
          continue
        }
        let hint = sanitizeAccountHint(source)
        guard !hint.isEmpty,
          LineScan.hasLetters(hint, minimum: 1)
            || hint.contains(where: { $0.isNumber })
        else {
          pendingLabel = nil
          continue
        }
        legs.append((hint: hint, cents: cents))
        pendingLabel = nil
        continue
      }
      // No money on this line: a label for the next bare amount, or a
      // bare header ("DIRECT DEPOSIT") which clears any pending label.
      let label = distributionLabel(from: line, stripMoney: false)
      if label.isEmpty {
        pendingLabel = nil
        continue
      }
      if let first = label.first, first.isNumber {
        pendingLabel = nil
        continue
      }
      guard LineScan.hasLetters(label, minimum: 2) || label.contains("****") else {
        pendingLabel = nil
        continue
      }
      pendingLabel = label
    }
    return legs
  }

  /// Every label a stub value search must stop at: crossing into the next
  /// labeled field during lookahead reads that field's value as this one's
  /// (e.g. a deduction amount as net pay).
  static let stubLabels = [
    "PAY DATE", "NET PAY", "GROSS PAY", "PAY PERIOD", "EMPLOYER", "PAID TO",
    "EARNINGS STATEMENT", "DEDUCTIONS", "FEDERAL TAX", "STATE TAX",
  ]

  /// Word-boundary label occurrence ("NET PAY" in "NET PAYMENT" is not one).
  static func labelRange(in upper: String, label: String) -> Range<String.Index>? {
    var searchFrom = upper.startIndex
    while let range = upper.range(of: label, range: searchFrom..<upper.endIndex) {
      let after = range.upperBound < upper.endIndex ? upper[range.upperBound] : nil
      if after == nil || !after!.isLetter { return range }
      searchFrom = range.upperBound
    }
    return nil
  }

  static func searchValue<T>(
    after labels: [String], in lines: [String], maxLookahead: Int = 6,
    parse: (String) -> T?
  ) -> T? {
    for (i, line) in lines.enumerated() {
      let upper = line.uppercased()
      guard let label = labels.first(where: { labelRange(in: upper, label: $0) != nil }),
        let range = labelRange(in: upper, label: label)
      else { continue }
      // Same-line value first (`PAY DATE: 11/13/2026`), then a short
      // lookahead — statement-style stubs put the value on the next line.
      let tail = String(line[range.upperBound...])
        .trimmingCharacters(in: CharacterSet(charactersIn: ": \t"))
      if !tail.isEmpty, let v = parse(tail) { return v }
      for j in (i + 1)..<min(lines.count, i + 1 + maxLookahead) {
        let ahead = lines[j].uppercased()
        if stubLabels.contains(where: { labelRange(in: ahead, label: $0) != nil }) { break }
        if let v = parse(lines[j]) { return v }
      }
    }
    return nil
  }

  /// Employer name: same-line tail after `EMPLOYER:` first (`EMPLOYER:
  /// Acme Robotics Inc`), else the first text line after the label that is
  /// not the `ADVICE OF DEPOSIT` banner and not an address fragment.
  /// Digit-led lines are addresses ("1 Main St"), never employers.
  static func searchEmployer(in lines: [String]) -> String? {
    func usable(_ t: String) -> Bool {
      let upper = t.uppercased()
      if upper.isEmpty || upper.contains("ADVICE OF DEPOSIT") { return false }
      if upper.hasPrefix("(LEGAL ADDRESS)") || upper.hasPrefix("(WORK ADDRESS)") { return false }
      if upper.hasPrefix("SUITE ") || upper.hasPrefix("STE ") || upper.hasPrefix("FLOOR ") { return false }
      if let first = t.first, first.isNumber { return false }
      return LineScan.hasLetters(t, minimum: 2)
    }
    for (i, line) in lines.enumerated() {
      let upper = line.uppercased()
      guard let range = labelRange(in: upper, label: "EMPLOYER") else { continue }
      let tail = LineScan.collapse(
        String(line[range.upperBound...])
          .trimmingCharacters(in: CharacterSet(charactersIn: ": \t")))
      if usable(tail) { return tail }
      for j in (i + 1)..<min(lines.count, i + 5) {
        let t = LineScan.collapse(lines[j])
        if usable(t) { return t }
      }
    }
    return nil
  }
}

// MARK: - Activity list parser (card-app screenshots)

/// Card apps list activity as payee-first cards, not a table:
///
///     Corner Market                  $8.12
///     Riverton, OR                 +32 pts
///     November 29
///
/// so rows are assembled from a money line plus the 1–3 visual lines that
/// follow it.
public enum ActivityListParser {
  public static func looksLikeActivityList(_ lines: [String]) -> Bool {
    let moneyLines = lines.filter { line in
      guard let tail = LineScan.moneyTail(line) else { return false }
      return LineScan.hasLetters(tail.prefix, minimum: 2)
    }.count
    let dates = lines.filter {
      LineScan.monthNameDate($0) != nil || LineScan.standaloneSlashDate($0) != nil
    }.count
    // One row is enough: people screenshot a single transaction too. The
    // statement reader already ran first and needs three dated rows, so a
    // partial statement page still cannot masquerade as a list here.
    return moneyLines >= 1 && dates >= 1
  }

  public static func parse(lines: [String], today: Date = Date()) -> DocumentImportResult {
    struct Draft {
      var payee: String
      var cents: Int
      var date: Date?
      var memo = ""
    }
    var drafts: [Draft] = []
    var current: Draft?
    var skippedNoDate = 0
    var skippedAmount = 0

    // Returns true when the draft was dropped for having no date, so the
    // caller can count it. (Counting inside here tripped the compiler's
    // dead-code analysis into treating the counter as a constant 0.)
    func finish(_ draft: Draft?) -> Bool {
      guard let d = draft, !d.payee.isEmpty else { return false }
      // Same rule as CSV/OFX: an undated row is skipped, never stamped with
      // "today" (that would also make its id change tomorrow and break
      // dedupe outside the fuzzy window).
      guard d.date != nil else { return true }
      drafts.append(d)
      return false
    }

    // Date-group headers precede their items in many apps ("November 29"
    // then the day's purchases). A pending group date applies to every
    // following item until the next header; a date line directly under an
    // as-yet-undated item is that item's trailing date (the other layout).
    var pendingDate: Date? = nil
    func resolveDate(month: Int, day: Int, year: Int?) -> Date? {
      StatementPeriod(close: today).resolve(month: month, day: day, year: year)
    }
    func standaloneDate(_ line: String) -> Date? {
      if let md = LineScan.monthNameDate(line) {
        return resolveDate(month: md.month, day: md.day, year: md.year)
      }
      if let sd = LineScan.standaloneSlashDate(line) {
        return resolveDate(month: sd.month, day: sd.day, year: sd.year)
      }
      let lowered = line.lowercased()
      if lowered == "today" { return CSVParser.dayPrecision(today) }
      if lowered == "yesterday" {
        if let y = Calendar.current.date(byAdding: .day, value: -1, to: today) {
          return CSVParser.dayPrecision(y)
        }
      }
      return nil
    }

    for raw in lines {
      let line = raw.trimmingCharacters(in: .whitespaces)
      if line.isEmpty { continue }
      // Date lines first: they may arrive before any draft exists, and a
      // trailing date must never overwrite a date the draft already has.
      if let dateLine = standaloneDate(line) {
        if var draft = current, draft.date == nil, pendingDate == nil {
          draft.date = dateLine
          current = draft
        } else {
          pendingDate = dateLine
        }
        continue
      }
      if let tail = LineScan.moneyTail(line), LineScan.hasLetters(tail.prefix, minimum: 2) {
        if finish(current) { skippedNoDate += 1 }
        // Card-app perspective: a refund prints negative, a payment in with
        // "+"; DR is the only unambiguous "money out" marker.
        let cents: Int
        if tail.debit {
          cents = abs(tail.cents)
        } else if tail.credit || tail.negative || tail.plus {
          cents = -abs(tail.cents)
        } else {
          cents = abs(tail.cents)
        }
        var payee = StatementParser.cleanPayee(tail.prefix)
        var date = pendingDate
        // Inline lead date ("Nov 29 Corner Market $8.12").
        if date == nil, let lead = LineScan.monthNameLead(tail.prefix) {
          date = resolveDate(month: lead.month, day: lead.day, year: lead.year)
          payee = StatementParser.cleanPayee(lead.rest)
        }
        current = Draft(payee: payee, cents: cents, date: date)
        continue
      }
      guard var draft = current else { continue }
      if LineScan.pointsRE.matches(line) { continue }
      if draft.memo.isEmpty {
        let stripped = LineScan.stripPoints(line)
        if LineScan.locationRE.matches(stripped) {
          draft.memo = LineScan.collapse(stripped)
          current = draft
        }
        continue
      }
    }
    if finish(current) { skippedNoDate += 1 }

    var rows: [ImportedRow] = []
    var fidCounts: [String: Int] = [:]
    for d in drafts {
      guard let date = d.date, d.cents != 0 else {
        skippedAmount += 1
        continue
      }
      var fid = LineScan.syntheticFID(
        prefix: "app", date: date, cents: d.cents, ref: nil, payee: d.payee)
      let n = (fidCounts[fid] ?? 0) + 1
      fidCounts[fid] = n
      if n > 1 { fid += "#\(n)" }
      rows.append(
        ImportedRow(date: date, payee: d.payee, amountCents: d.cents, memo: d.memo,
          financialID: fid))
    }
    var notes: [String] = []
    if skippedNoDate > 0 {
      notes.append("\(skippedNoDate) listed item\(skippedNoDate == 1 ? "" : "s") had no date and \(skippedNoDate == 1 ? "was" : "were") skipped.")
    }
    if skippedAmount > 0 {
      notes.append("\(skippedAmount) listed item\(skippedAmount == 1 ? "" : "s") had no readable amount and \(skippedAmount == 1 ? "was" : "were") skipped.")
    }
    notes.append("Screenshots only show what is on screen — scrolled-off activity is not imported.")
    return DocumentImportResult(
      kind: .activityList, rows: rows, checks: [], notes: notes,
      text: lines.joined(separator: "\n"))
  }
}

// MARK: - Dispatcher

public enum DocumentImporter {
  /// Rebuild a document row's synthetic id after the person fixes a field.
  /// Keeping the original id would exact-dedupe the corrected row against a
  /// transaction it no longer matches (and poison the deleted-fid ledger if
  /// it were later expunged).
  public static func regeneratedFID(
    for row: ImportedRow, kind: ImportedDocumentKind, existing: String?
  ) -> String? {
    guard existing != nil else { return nil }
    // Preserve the parser's occurrence suffix ("#2" for the second of two
    // identical refless charges) in every branch. Dropping it made an
    // edited second row regenerate onto the first row's fid and get
    // stranded as an in-batch duplicate.
    let occurrence = fidOccurrence(existing!)
    switch kind {
    case .statement:
      let parts = existing!.split(separator: ":", omittingEmptySubsequences: false)
      let suffix: String
      if parts.count >= 4, parts[3].hasPrefix("r") {
        suffix = String(parts[3])  // ref tail already carries any "#n"
      } else {
        suffix = "n\(ImportDedupe.normalizePayee(row.payee).prefix(24))\(occurrence)"
      }
      return "stmt:\(LineScan.isoDay(row.date)):\(row.amountCents):\(suffix)"
    case .paystub:
      let slug = ImportDedupe.normalizePayee(row.payee).prefix(24)
      if let hint = row.accountHint {
        return
          "paystub:\(LineScan.isoDay(row.date)):\(abs(row.amountCents)):\(slug):\(PaystubParser.hintSlug(for: hint))\(occurrence)"
      }
      return "paystub:\(LineScan.isoDay(row.date)):\(abs(row.amountCents)):\(slug)\(occurrence)"
    case .activityList:
      let slug = ImportDedupe.normalizePayee(row.payee).prefix(24)
      return "app:\(LineScan.isoDay(row.date)):\(row.amountCents):n\(slug)\(occurrence)"
    case .unknown:
      return existing
    }
  }
  /// Trailing `#<digits>` occurrence suffix of a synthetic fid, or "".
  static func fidOccurrence(_ fid: String) -> String {
    guard let hash = fid.lastIndex(of: "#") else { return "" }
    let tail = fid[fid.index(after: hash)...]
    guard !tail.isEmpty, tail.allSatisfy({ $0.isNumber }) else { return "" }
    return "#\(tail)"
  }

  /// Classify and parse already-extracted layout text.
  public static func parse(_ document: DocumentText) -> DocumentImportResult {
    let lines = document.lines
    if PaystubParser.looksLikePaystub(lines),
      let stub = PaystubParser.parse(lines: lines)
    {
      var result = stub
      result.usedOCR = document.usedOCR
      if document.usedOCR {
        result.notes.append("Text came from on-device OCR — check the amounts before importing.")
      }
      return result
    }

    let statement = StatementParser.parse(lines: lines)
    let looksLikeList = ActivityListParser.looksLikeActivityList(lines)
    // Three dated rows is the confident statement signal. One or two are
    // still real (a quiet month), so keep them when the document printed
    // checks/header corroboration and does not match the list layout.
    let keepStatement =
      statement.rows.count >= 3
      || (statement.rows.count >= 1 && !looksLikeList
        && (!statement.checks.isEmpty || statement.header.isComplete))
      // A section whose rows all dropped still produced a printed-total
      // mismatch check: surface it instead of collapsing to .unknown.
      || statement.checks.contains(where: \.isMismatch)
    if keepStatement {
      var result = DocumentImportResult(
        kind: .statement,
        rows: statement.rows,
        checks: statement.checks,
        header: statement.header,
        notes: statement.notes,
        text: document.text,
        usedOCR: document.usedOCR)
      if document.usedOCR {
        result.notes.append("Text came from on-device OCR — check the amounts before importing.")
      }
      return result
    }

    if ActivityListParser.looksLikeActivityList(lines) {
      var result = ActivityListParser.parse(lines: lines)
      result.usedOCR = document.usedOCR
      if document.usedOCR {
        result.notes.append("Text came from on-device OCR — check the amounts before importing.")
      }
      return result
    }

    var result = DocumentImportResult(
      kind: .unknown, text: document.text, usedOCR: document.usedOCR)
    result.notes.append(
      "Couldn't find transactions in this document. It may be a scan with no text layer, or a layout this version doesn't read yet.")
    return result
  }
}
