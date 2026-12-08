import Foundation

// MARK: - Actual-style goal-template DSL (plan 02 §1)
//
// Category note `#template` lines (stored in `FundState.noteTemplate` or
// `BudgetCategory.goalDef`). Pure, no I/O — the store compiles these into a
// `budget_plan` cache (in-memory + persisted in the month file) with one
// `batch()` apply and a preview diff sheet before commit.
//
// Priority: `#template-N` (lower N runs first); `>0` never overdraws
// `To Assign` (the waterfall clamps every grant to the remaining pool).
// Multi-line notes are additive; `Overwrite` vs `Apply (only 0s)` is the
// store's choice at apply time.

public enum TemplateKind: Equatable {
  case fixed(amount: Int)
  case upTo(amount: Int, cap: Int)
  case repeatEvery(amount: Int, weeks: Int, start: String?)
  case byDate(amount: Int, monthKey: String)
  case schedule(name: String)
  case average(months: Int)
  case copyFrom(monthsAgo: Int)
  case percentOfIncome(percent: Double)
  case remainder(rank: Int, cap: Int?)
  case goal(amount: Int)
  case unknown(raw: String)
}

public struct TemplateDirective: Equatable {
  public var priority: Int
  public var kind: TemplateKind
  public var raw: String

  public init(priority: Int, kind: TemplateKind, raw: String) {
    self.priority = priority
    self.kind = kind
    self.raw = raw
  }
}

public enum TemplateParser {
  /// Parse a note/category goal block into ordered directives (sorted by
  /// priority asc, stable by source order). Unknown lines are skipped
  /// (syntax-check pass surfaces them via `errors(for:)`).
  public static func parse(_ text: String?) -> [TemplateDirective] {
    guard let text, !text.isEmpty else { return [] }
    var out: [(order: Int, directive: TemplateDirective)] = []
    for line in text.components(separatedBy: .newlines) {
      let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      if let d = parseLine(trimmed) {
        out.append((out.count, d))
      }
    }
    return out.sorted {
      if $0.directive.priority != $1.directive.priority {
        return $0.directive.priority < $1.directive.priority
      }
      return $0.order < $1.order
    }.map(\.directive)
  }

  /// Lines that look like directives but fail to parse (for the
  /// check-syntax pass). Pure.
  public static func errors(for text: String?) -> [String] {
    guard let text, !text.isEmpty else { return [] }
    var errs: [String] = []
    for line in text.components(separatedBy: .newlines) {
      let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.lowercased().hasPrefix("#template") || trimmed.lowercased().hasPrefix("#goal") {
        if parseLine(trimmed) == nil { errs.append(trimmed) }
      }
    }
    return errs
  }

  private static func parseLine(_ line: String) -> TemplateDirective? {
    let lower = line.lowercased()
    // #goal 500 → priority 0 goal.
    if lower.hasPrefix("#goal") {
      let rest = line.drop(prefixLength: 5).trimmedValue
      if let amount = parseAmount(rest) {
        return TemplateDirective(priority: 0, kind: .goal(amount: amount), raw: line)
      }
      return nil
    }
    guard lower.hasPrefix("#template") else { return nil }
    var cursor = line.dropFirst("#template".count)
    var priority = 0
    // Optional -N suffix: "#template-1 150 up to 200".
    if cursor.hasPrefix("-") {
      let after = cursor.dropFirst()
      let digits = after.prefix(while: \.isNumber)
      guard !digits.isEmpty, let n = Int(digits) else { return nil }
      priority = n
      cursor = after.dropFirst(digits.count)
    }
    let rest = String(cursor).trimmedValue
    guard !rest.isEmpty else { return nil }
    guard let kind = parseBody(rest) else { return nil }
    return TemplateDirective(priority: priority, kind: kind, raw: line)
  }

  private static func parseBody(_ rest: String) -> TemplateKind? {
    let lower = rest.lowercased()
    if lower.hasPrefix("schedule ") {
      let name = String(rest.dropFirst("schedule ".count)).trimmedValue
      guard !name.isEmpty else { return nil }
      return .schedule(name: name)
    }
    if lower.hasPrefix("average") {
      let months = firstInt(in: rest) ?? 3
      return .average(months: max(1, months))
    }
    if lower.hasPrefix("copy from") {
      let monthsAgo = firstInt(in: rest) ?? 12
      return .copyFrom(monthsAgo: max(1, monthsAgo))
    }
    if lower.hasPrefix("remainder") {
      let rank = firstInt(in: rest) ?? 1
      if lower.contains("up to"), let cap = lastAmount(in: rest) {
        return .remainder(rank: max(1, rank), cap: cap)
      }
      return .remainder(rank: max(1, rank), cap: nil)
    }
    if rest.contains("%") {
      // "10% of all income"
      let num = rest.prefix(while: { $0.isNumber || $0 == "." })
      if let pct = Double(num) {
        return .percentOfIncome(percent: pct)
      }
      return nil
    }
    if lower.contains("repeat every") {
      guard let amount = parseAmount(rest) else { return nil }
      // Weeks come AFTER "every" ("repeat every 2 weeks" — not the amount).
      let weeks: Int
      if let everyRange = lower.range(of: "every") {
        let tail = String(lower[everyRange.upperBound...])
        weeks = firstInt(in: tail) ?? 2
      } else {
        weeks = 2
      }
      let start = rest.range(of: "starting ", options: .caseInsensitive)
        .map { String(rest[$0.upperBound...]).trimmedValue }
      return .repeatEvery(amount: amount, weeks: max(1, weeks), start: start)
    }
    if lower.contains(" by ") {
      // "10000 by 2025-12"
      let parts = rest.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
      guard parts.count >= 3, let amount = parseAmount(parts[0]) else { return nil }
      return .byDate(amount: amount, monthKey: parts.last ?? "")
    }
    if lower.contains(" up to ") {
      // "50 up to 300"
      let amounts = allAmounts(in: rest)
      guard amounts.count >= 2 else { return nil }
      return .upTo(amount: amounts[0], cap: amounts[1])
    }
    if let amount = parseAmount(rest) {
      return .fixed(amount: amount)
    }
    return nil
  }

  // MARK: - Amount helpers (whole dollars or cents with $/commas)

  static func parseAmount(_ s: String) -> Int? {
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    // Leading amount token only ("50 ...", "$1,234.56").
    var token = t.prefix(while: { $0.isNumber || $0 == "." || $0 == "," || $0 == "$" })
    if token.isEmpty {
      // "10% ..." → leading digits before %.
      token = Substring(t.prefix(while: { $0.isNumber }))
    }
    let clean = token.replacingOccurrences(of: "$", with: "")
      .replacingOccurrences(of: ",", with: "")
    guard !clean.isEmpty else { return nil }
    if clean.contains(".") {
      guard let d = Double(clean) else { return nil }
      return Int((d * 100).rounded())
    }
    guard let dollars = Int(clean) else { return nil }
    return dollars * 100
  }

  private static func allAmounts(in s: String) -> [Int] {
    // $-prefixed or bare numbers followed by space/end; tolerant scan.
    var out: [Int] = []
    let pattern = #"\$?([\d,]+(?:\.\d{1,2})?)"#
    guard let re = try? NSRegularExpression(pattern: pattern) else { return out }
    for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
      if let r = Range(m.range(at: 1), in: s), let v = parseAmount(String(s[r])) {
        out.append(v)
      }
    }
    return out
  }

  private static func lastAmount(in s: String) -> Int? { allAmounts(in: s).last }

  private static func firstInt(in s: String) -> Int? {
    let pattern = #"(\d+)"#
    guard let re = try? NSRegularExpression(pattern: pattern),
      let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
      let r = Range(m.range(at: 1), in: s)
    else { return nil }
    return Int(s[r])
  }
}

private extension String {
  var trimmedValue: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

private extension Substring {
  var trimmedValue: String { String(self).trimmingCharacters(in: .whitespacesAndNewlines) }
}

private extension String {
  func drop(prefixLength n: Int) -> Substring { dropFirst(min(n, count)) }
}
