import Foundation

/// #template DSL (plan 02 §1): per-category budget templates parsed from the
/// category note (`BudgetCategory.goalDef`). Pure Swift — no persistence, no
/// UI — so the compiler is unit-testable without a store.
///
/// Supported lines (case-insensitive, amounts are dollars):
/// ```
/// #template 50
/// #template 50 up to 300
/// #template 10 repeat every 2 weeks starting 2025-01-04
/// #template 10000 by 2025-12
/// #template schedule Internet
/// #template average 3 months
/// #template copy from 12 months ago
/// #template 10% of all income
/// #template remainder 2 up to 40
/// #goal 500
/// #template-1 150 up to 200
/// #template+1 75
/// ```
/// Priority (`-N`/`+N` suffix, lower runs first): negative lines run before the
/// default 0 lines and MAY overdraw the available pool (use for must-fund
/// items); priority > 0 lines NEVER overdraw (the compiler clamps them to
/// the remaining pool). Multi-line notes are additive per category: every
/// recognized line contributes, and the compiler merges same-category lines
/// into ONE assignment (amounts summed, most restrictive priority wins), so
/// the preview diff and the applied result can never disagree.
/// Unrecognized `#`-lines are ignored (never an error); malformed template
/// lines report through `checkSyntax`.

public enum TemplateKind: Equatable {
  /// Budget a flat amount.
  case fixed(cents: Int)
  /// Budget `cents`, but never above `cap` total for the category.
  case upTo(cents: Int, cap: Int)
  /// Budget `cents` on a repeating cadence (informational start date; the
  /// compiler treats each run as one `cents` assignment).
  case repeatEvery(cents: Int, everyWeeks: Int, start: Date)
  /// Have `cents` available by year-month (goal-style target).
  case byDate(cents: Int, year: Int, month: Int)
  /// Mirror the upcoming scheduled transaction named `name` (see
  /// `RecurSchedule`; unresolved names resolve to 0).
  case schedule(name: String)
  /// Average spend over the last `months` months (resolved via lookup).
  case average(months: Int)
  /// Copy the planned amount from `monthsAgo` months back.
  case copyFrom(monthsAgo: Int)
  /// Percent of this month's total income (`percent` is 10 for "10%").
  case percentOfIncome(percent: Double)
  /// Take leftover funds: `priority` orders remainder lines (lower first),
  /// `cap` bounds the take. Remainder lines always run last.
  case remainder(priority: Int, cap: Int?)
  /// Legacy `#goal` spelling: target balance (treated like `fixed` by the
  /// compiler, but kept distinct for UI wording).
  case goal(cents: Int)
}

public struct ParsedTemplate: Equatable {
  /// Lower runs first. Default 0. Lines with priority > 0 never overdraw
  /// the available funds (the compiler clamps them); priority ≤ 0 may.
  public var priority: Int
  public var kind: TemplateKind
  /// The source line (for preview/error display).
  public var sourceLine: String

  public init(priority: Int = 0, kind: TemplateKind, sourceLine: String = "") {
    self.priority = priority
    self.kind = kind
    self.sourceLine = sourceLine
  }

  public var isRemainder: Bool {
    if case .remainder = kind { return true }
    return false
  }
}

public struct TemplateSyntaxIssue: Equatable {
  /// 1-based line number in the note.
  public var line: Int
  public var message: String

  public init(line: Int, message: String) {
    self.line = line
    self.message = message
  }
}

public enum TemplateParser {
  // MARK: - Parsing

  /// Parse every template line in a category note. Returns the templates in
  /// note order (the compiler re-orders by priority).
  public static func parse(note: String?) -> [ParsedTemplate] {
    guard let note, !note.isEmpty else { return [] }
    var out: [ParsedTemplate] = []
    for rawLine in note.components(separatedBy: .newlines) {
      let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !line.isEmpty else { continue }
      if let parsed = parseLine(line) { out.append(parsed) }
    }
    return out
  }

  /// Syntax check: one issue per malformed `#template`/`#goal` line.
  /// Unrecognized `#`-lines are ignored (forward-compatible), so only lines
  /// that LOOK like templates but fail the grammar report.
  public static func checkSyntax(note: String?) -> [TemplateSyntaxIssue] {
    guard let note, !note.isEmpty else { return [] }
    var issues: [TemplateSyntaxIssue] = []
    let lines = note.components(separatedBy: .newlines)
    for (i, rawLine) in lines.enumerated() {
      let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !line.isEmpty else { continue }
      let lower = line.lowercased()
      let looksLikeTemplate =
        lower.hasPrefix("#template") || lower.hasPrefix("#goal")
      guard looksLikeTemplate else { continue }
      if parseLine(line) == nil {
        issues.append(TemplateSyntaxIssue(
          line: i + 1,
          message: "Could not parse template: “\(line)”"))
      }
    }
    return issues
  }

  private static func parseLine(_ line: String) -> ParsedTemplate? {
    var rest = line
    var priority = 0
    let lower = line.lowercased()
    if lower.hasPrefix("#goal") {
      rest = String(line.dropFirst("#goal".count))
      guard let cents = parseCents(firstToken(of: rest)) else { return nil }
      let trailing = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        .dropFirst(firstToken(of: rest).count)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard trailing.isEmpty else { return nil }
      return ParsedTemplate(priority: 0, kind: .goal(cents: cents), sourceLine: line)
    }
    guard lower.hasPrefix("#template") else { return nil }
    rest = String(line.dropFirst("#template".count))
    // Optional `∓N` priority suffix: `#template-1 ...` (must-fund, may
    // overdraw) and `#template+1 ...` (never overdraws — the compiler
    // clamps it to the remaining pool).
    if rest.hasPrefix("-") || rest.hasPrefix("+") {
      let sign = rest.hasPrefix("-") ? -1 : 1
      let tail = String(rest.dropFirst())
      let digits = tail.prefix(while: { $0.isNumber })
      guard !digits.isEmpty, let p = Int(digits) else { return nil }
      priority = sign * p
      rest = String(tail.dropFirst(digits.count))
    } else if let first = rest.first, first.isNumber {
      // `#template2 ...` is not a priority — but `#template 2 ...` starts
      // the body with a space. A bare digit run glued to the keyword (no
      // space, no dash) is malformed.
      return nil
    }
    guard rest.isEmpty || rest.first?.isWhitespace == true else { return nil }
    let body = rest.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !body.isEmpty, let kind = parseBody(body) else { return nil }
    return ParsedTemplate(priority: priority, kind: kind, sourceLine: line)
  }

  private static func firstToken(of s: String) -> String {
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    if let idx = t.firstIndex(where: { $0.isWhitespace }) {
      return String(t[..<idx])
    }
    return t
  }

  private static func parseBody(_ body: String) -> TemplateKind? {
    let tokens = body.split(separator: " ").map(String.init)
    guard !tokens.isEmpty else { return nil }
    let head = tokens[0].lowercased()

    // schedule <name...>
    if head == "schedule" {
      let name = body.dropFirst("schedule".count)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard !name.isEmpty else { return nil }
      return .schedule(name: name)
    }
    // average <N> months
    if head == "average" {
      guard tokens.count == 3, let n = Int(tokens[1]), n > 0,
        tokens[2].lowercased().hasPrefix("month")
      else { return nil }
      return .average(months: n)
    }
    // copy from <N> months ago
    if head == "copy" {
      guard tokens.count == 5, tokens[1].lowercased() == "from",
        let n = Int(tokens[2]), n > 0,
        tokens[3].lowercased().hasPrefix("month"),
        tokens[4].lowercased() == "ago"
      else { return nil }
      return .copyFrom(monthsAgo: n)
    }
    // remainder [N] [up to X]
    if head == "remainder" {
      var idx = 1
      var prio = 0
      if idx < tokens.count, let n = Int(tokens[idx]) {
        prio = n
        idx += 1
      }
      if idx < tokens.count {
        guard tokens[idx].lowercased() == "up",
          idx + 2 < tokens.count + 1,
          tokens[idx + 1].lowercased() == "to",
          let cap = parseDollars(tokens[idx + 2]), idx + 3 == tokens.count
        else { return nil }
        return .remainder(priority: prio, cap: cap)
      }
      guard idx == tokens.count else { return nil }
      return .remainder(priority: prio, cap: nil)
    }
    // <pct>% of all income
    if head.hasSuffix("%") {
      let num = String(head.dropLast())
      guard let pct = Double(num), pct >= 0,
        tokens.count == 4,
        tokens[1].lowercased() == "of",
        tokens[2].lowercased() == "all",
        tokens[3].lowercased() == "income"
      else { return nil }
      return .percentOfIncome(percent: pct)
    }
    // <amount> [up to <cap>] | [repeat every N week(s) starting DATE] | [by YYYY-MM]
    guard let cents = parseDollars(tokens[0]) else { return nil }
    if tokens.count == 1 { return .fixed(cents: cents) }
    let second = tokens[1].lowercased()
    if second == "up" {
      guard tokens.count == 4, tokens[2].lowercased() == "to",
        let cap = parseDollars(tokens[3])
      else { return nil }
      return .upTo(cents: cents, cap: cap)
    }
    if second == "repeat" {
      // repeat every <N> week(s) starting <YYYY-MM-DD>
      guard tokens.count == 7, tokens[2].lowercased() == "every",
        let n = Int(tokens[3]), n > 0,
        tokens[4].lowercased().hasPrefix("week"),
        tokens[5].lowercased() == "starting",
        let date = parseISODate(tokens[6])
      else { return nil }
      return .repeatEvery(cents: cents, everyWeeks: n, start: date)
    }
    if second == "by" {
      guard tokens.count == 3 else { return nil }
      let parts = tokens[2].split(separator: "-").compactMap { Int($0) }
      guard parts.count == 2, parts[0] > 0, (1...12).contains(parts[1]) else {
        return nil
      }
      return .byDate(cents: cents, year: parts[0], month: parts[1])
    }
    return nil
  }

  /// Dollars ("50", "50.25") → cents. Non-negative only.
  static func parseDollars(_ token: String) -> Int? {
    let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !t.isEmpty, !t.hasPrefix("-"), !t.hasPrefix("+") else { return nil }
    guard t.allSatisfy({ $0.isNumber || $0 == "." }) else { return nil }
    let parts = t.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
    guard parts.count <= 2 else { return nil }
    guard let dollars = Int(parts[0]), !parts[0].isEmpty else { return nil }
    var cents = dollars * 100
    if parts.count == 2 {
      let frac = parts[1]
      guard !frac.isEmpty, frac.count <= 2, frac.allSatisfy(\.isNumber),
        let f = Int(frac)
      else { return nil }
      cents += frac.count == 1 ? f * 10 : f
    }
    return cents
  }

  private static func parseCents(_ token: String) -> Int? { parseDollars(token) }

  private static func parseISODate(_ token: String) -> Date? {
    let parts = token.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 3 else { return nil }
    var comps = DateComponents()
    comps.year = parts[0]
    comps.month = parts[1]
    comps.day = parts[2]
    comps.hour = 12
    let cal = Calendar(identifier: .gregorian)
    guard let date = cal.date(from: comps) else { return nil }
    // Round-trip guard: 2025-13-40 must fail, not roll over.
    let check = cal.dateComponents([.year, .month, .day], from: date)
    guard check.year == parts[0], check.month == parts[1], check.day == parts[2] else {
      return nil
    }
    return date
  }
}

// MARK: - Compiler

/// One compiled assignment (a preview-diff row).
public struct TemplateAssignment: Equatable {
  public var categoryID: UUID
  public var previousPlanned: Int
  public var proposed: Int
  /// Which template produced the proposal (nil when untouched).
  public var source: ParsedTemplate?
  /// Clamped by the never-overdraw rule (priority > 0 ran out of funds).
  public var wasClamped: Bool

  public init(
    categoryID: UUID, previousPlanned: Int, proposed: Int,
    source: ParsedTemplate? = nil, wasClamped: Bool = false
  ) {
    self.categoryID = categoryID
    self.previousPlanned = previousPlanned
    self.proposed = proposed
    self.wasClamped = wasClamped
  }

  public var delta: Int { proposed - previousPlanned }
}

/// History lookups the compiler resolves through (closures keep the compiler
/// pure and store-free).
public struct TemplateLookups {
  /// Average monthly spend (cents) for a category over `months` months.
  public var averageSpend: (UUID, Int) -> Int?
  /// Planned amount (cents) for a category `monthsAgo` months back.
  public var plannedMonthsAgo: (UUID, Int) -> Int?
  /// Upcoming scheduled total (cents) for the named schedule.
  public var scheduledTotal: (String) -> Int?
  /// This month's total expected income (cents) for `% of all income`.
  public var totalIncome: () -> Int

  public init(
    averageSpend: @escaping (UUID, Int) -> Int? = { _, _ in nil },
    plannedMonthsAgo: @escaping (UUID, Int) -> Int? = { _, _ in nil },
    scheduledTotal: @escaping (String) -> Int? = { _ in nil },
    totalIncome: @escaping () -> Int = { 0 }
  ) {
    self.averageSpend = averageSpend
    self.plannedMonthsAgo = plannedMonthsAgo
    self.scheduledTotal = scheduledTotal
    self.totalIncome = totalIncome
  }
}

public enum TemplateApplyMode {
  /// Only touch categories currently budgeted at 0 (safe fill-in).
  case applyOnlyZeros
  /// Set every templated category (preview diff first).
  case overwrite
}

public enum TemplateCompiler {
  /// Compile templates into planned-amount proposals.
  ///
  /// - `templatesByCategory`: parsed templates keyed by category id.
  /// - `currentPlanned`: this month's current planned cents by category.
  /// - `availableCents`: funds available to distribute (income − already
  ///   planned elsewhere is the caller's call; the compiler only guarantees
  ///   the running total of ITS proposals never exceeds this for priority
  ///   > 0 lines and remainder lines).
  ///
  /// Ordering: same-category lines merge into one assignment (amounts
  /// summed, most restrictive priority wins), non-remainder by priority
  /// ascending, remainder (any priority) last ordered by their own priority.
  /// Priority > 0 lines never overdraw: clamped to the remaining available.
  /// Remainder lines split the leftover in priority order, each bounded by
  /// its (merged) cap.
  public static func compile(
    templatesByCategory: [UUID: [ParsedTemplate]],
    currentPlanned: [UUID: Int],
    mode: TemplateApplyMode,
    availableCents: Int,
    lookups: TemplateLookups = TemplateLookups()
  ) -> [TemplateAssignment] {
    // Merge same-category lines into one job each (P1-2): the compiler
    // emits exactly one assignment per category, so the preview diff and
    // the applied result can never disagree, and clamping counts each
    // category once. Multi-line notes stay additive — amounts sum.
    struct MergedJob {
      var categoryID: UUID
      /// Contributing lines in priority order (first = runs first).
      var templates: [ParsedTemplate]
      /// Merged priority: max (most restrictive) for normal lines so any
      /// never-overdraw line clamps the sum; min (runs-first) for
      /// remainder lines.
      var priority: Int
    }
    var normal: [MergedJob] = []
    var remainders: [MergedJob] = []
    for (id, list) in templatesByCategory {
      let ordered = list.sorted {
        if $0.priority != $1.priority { return $0.priority < $1.priority }
        return $0.sourceLine < $1.sourceLine
      }
      let normalLines = ordered.filter { !$0.isRemainder }
      if !normalLines.isEmpty {
        normal.append(MergedJob(
          categoryID: id, templates: normalLines,
          priority: normalLines.map(\.priority).max() ?? 0))
      }
      let remLines = ordered.filter(\.isRemainder)
      if !remLines.isEmpty {
        // Order by the remainder's own priority (the `#template-N` line
        // priority only matters for normal lines).
        let kindPriorities = remLines.compactMap { line -> Int? in
          if case .remainder(let p, _) = line.kind { return p }
          return nil
        }
        remainders.append(MergedJob(
          categoryID: id, templates: remLines,
          priority: kindPriorities.min() ?? 0))
      }
    }
    // Stable: priority ascending, then category id for determinism.
    normal.sort {
      if $0.priority != $1.priority { return $0.priority < $1.priority }
      return $0.categoryID.uuidString < $1.categoryID.uuidString
    }
    remainders.sort {
      if $0.priority != $1.priority { return $0.priority < $1.priority }
      return $0.categoryID.uuidString < $1.categoryID.uuidString
    }

    // Apply-only-zeros leaves funded categories untouched: exclude them up
    // front so they never consume pool in either phase (same as the old
    // per-pass guard, now consistent across both passes).
    let isActive: (UUID) -> Bool = { id in
      switch mode {
      case .overwrite: return true
      case .applyOnlyZeros: return (currentPlanned[id] ?? 0) == 0
      }
    }
    let activeNormal = normal.filter { isActive($0.categoryID) }
    let activeRemainders = remainders.filter { isActive($0.categoryID) }
    let untouchedIDs = Set(
      (normal + remainders).map(\.categoryID))
      .subtracting(activeNormal.map(\.categoryID))
      .subtracting(activeRemainders.map(\.categoryID))

    var out: [TemplateAssignment] = []
    var assignedTotal = 0

    func resolve(_ t: ParsedTemplate, categoryID: UUID) -> Int {
      switch t.kind {
      case .fixed(let cents), .goal(let cents):
        return cents
      case .upTo(let cents, let cap):
        // Top-up semantics: current planned plus this line's amount,
        // bounded by the cap — never a reduction (P1-1).
        let current = currentPlanned[categoryID] ?? 0
        return min(current + cents, cap)
      case .repeatEvery(let cents, _, _):
        return cents
      case .byDate(let cents, _, _):
        return cents
      case .schedule(let name):
        return lookups.scheduledTotal(name) ?? 0
      case .average(let months):
        return lookups.averageSpend(categoryID, months) ?? 0
      case .copyFrom(let monthsAgo):
        return lookups.plannedMonthsAgo(categoryID, monthsAgo) ?? 0
      case .percentOfIncome(let percent):
        return Int((Double(lookups.totalIncome()) * percent / 100.0).rounded(.down))
      case .remainder:
        return 0 // handled in the remainder pass
      }
    }

    // Two phases, ONE row per category: phase 1 resolves + clamps all
    // normal lines (priority order, sharing the pool); phase 2 splits the
    // leftover across remainder lines and folds each take into its
    // category's single assignment (normalFinal + remainderTake, one
    // assignedTotal bump). Preview and apply agree by construction.
    struct NormalResult {
      var final: Int
      var source: ParsedTemplate?
      var clamped: Bool
    }
    var normalResults: [UUID: NormalResult] = [:]
    for job in activeNormal {
      let total = job.templates.reduce(0) {
        $0 + resolve($1, categoryID: job.categoryID)
      }
      var final = max(0, total)
      var clamped = false
      // Priority > 0 never overdraws the available pool.
      if job.priority > 0 {
        let room = max(0, availableCents - assignedTotal)
        if final > room {
          final = room
          clamped = true
        }
      }
      assignedTotal += final
      normalResults[job.categoryID] = NormalResult(
        final: final, source: job.templates.first, clamped: clamped)
    }

    // Remainder pass: split the leftover in priority order.
    var leftover = max(0, availableCents - assignedTotal)
    struct RemainderResult {
      var take: Int
      var source: ParsedTemplate?
    }
    var remainderResults: [UUID: RemainderResult] = [:]
    for job in activeRemainders {
      // Merged cap: summed when every line caps, else uncapped.
      var cap: Int? = 0
      for t in job.templates {
        guard case .remainder(_, let c) = t.kind else { continue }
        if let c {
          cap = (cap ?? 0) + c
        } else {
          cap = nil
        }
      }
      let take = min(cap ?? leftover, leftover)
      leftover -= take
      assignedTotal += take
      remainderResults[job.categoryID] = RemainderResult(
        take: take, source: job.templates.first)
    }

    // Emit: exactly one assignment per templated category.
    for id in untouchedIDs {
      let previous = currentPlanned[id] ?? 0
      out.append(TemplateAssignment(
        categoryID: id, previousPlanned: previous,
        proposed: previous, source: nil))
    }
    let allIDs = Set(normalResults.keys).union(remainderResults.keys)
    for id in allIDs {
      let previous = currentPlanned[id] ?? 0
      let n = normalResults[id]
      let r = remainderResults[id]
      out.append(TemplateAssignment(
        categoryID: id, previousPlanned: previous,
        proposed: (n?.final ?? 0) + (r?.take ?? 0),
        source: n?.source ?? r?.source,
        wasClamped: n?.clamped ?? false))
    }

    // Deterministic output order (by category id).
    out.sort { $0.categoryID.uuidString < $1.categoryID.uuidString }
    return out
  }
}
