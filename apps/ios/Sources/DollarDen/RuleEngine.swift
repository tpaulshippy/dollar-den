import Foundation

/// WASM-edge-style rule engine, client-side (plan 02 §2).
///
/// When: every manual add (and every materialized scheduled post). Stages run
/// `pre → main ("default") → post`, each stage auto-ranked least→most
/// specific (`is` beats `contains`) so narrow rules win without manual
/// ordering.
///
/// Conditions read `importedPayee` (raw entered/imported text — use in `pre`)
/// vs the canonical `payee`, plus account, category (+group), date, notes
/// (+tags), amount/inflow/outflow, cleared. Actions `set` category, payee,
/// account, notes (+prepend/append), cleared, date, `set-split-amount`
/// (fixed|percent|formula|remainder), and `link-schedule`.
///
/// Month-scoped envelopes (`rule`), LWW on `updatedAt`, tombstone in-row,
/// deterministic ids — same contract as the other month rows.

public enum RuleStage: String, Codable, CaseIterable {
  case pre
  /// Serialized as "default" (the plan's stage name); the case avoids the
  /// Swift keyword.
  case standard = "default"
  case post
}

public enum RuleConditionsOp: String, Codable {
  case all
  case any
}

public enum RuleField: String, Codable, CaseIterable {
  case importedPayee
  case payee
  case account
  case category
  case categoryGroup
  case date
  case notes
  case tags
  case amount
  case inflow
  case outflow
  case cleared
}

public enum RuleConditionOp: String, Codable {
  case `is`
  case isNot
  case contains
  case notOneOf
  case matches
  case between
  case gt
  case gte
  case lt
  case lte
  case hasTags
}

public struct RuleCondition: Codable, Equatable {
  public var field: RuleField
  public var op: RuleConditionOp
  /// Primary operand: text, amount dollars/cents, ISO date, or UUID string
  /// depending on `field`. `notOneOf` uses comma-separated values.
  public var value: String
  /// Upper bound for `between` (same encoding as `value`).
  public var value2: String?

  public init(field: RuleField, op: RuleConditionOp, value: String, value2: String? = nil) {
    self.field = field
    self.op = op
    self.value = value
    self.value2 = value2
  }
}

public enum RuleActionKind: String, Codable {
  case setCategory
  case setPayee
  case setAccount
  case setNotes
  case prependNotes
  case appendNotes
  case setCleared
  case setDate
  case setSplitAmount
  case linkSchedule
}

public enum SplitAmountMode: String, Codable {
  case fixed
  case percent
  case formula
  case remainder
}

public struct RuleAction: Codable, Equatable {
  public var kind: RuleActionKind
  /// Operand: category/account/schedule UUID string, payee name, note text,
  /// "true"/"false", ISO date, or the split target category id.
  public var value: String?
  /// Only for `setSplitAmount`: how `value`'s amount interprets.
  /// fixed = cents, percent = % of parent, formula = arithmetic on `total`,
  /// remainder = parent − siblings.
  public var splitMode: SplitAmountMode?
  /// Numeric parameter for `setSplitAmount` (cents or percent).
  public var amount: Int?
  /// Formula text for `.formula` split mode (the `value` holds the target
  /// category id, so the expression needs its own field).
  public var formula: String?

  public init(
    kind: RuleActionKind, value: String? = nil,
    splitMode: SplitAmountMode? = nil, amount: Int? = nil,
    formula: String? = nil
  ) {
    self.kind = kind
    self.value = value
    self.splitMode = splitMode
    self.amount = amount
    self.formula = formula
  }
}

public struct BudgetRule: Codable, Equatable, Identifiable {
  public var id: UUID
  public var name: String
  public var stage: RuleStage
  public var conditionsOp: RuleConditionsOp
  public var conditions: [RuleCondition]
  public var actions: [RuleAction]
  public var tombstone: Bool
  public var updatedAt: Date

  public init(
    id: UUID = UUID(), name: String, stage: RuleStage = .standard,
    conditionsOp: RuleConditionsOp = .all,
    conditions: [RuleCondition] = [], actions: [RuleAction] = [],
    tombstone: Bool = false, updatedAt: Date = Date()
  ) {
    self.id = id
    self.name = name
    self.stage = stage
    self.conditionsOp = conditionsOp
    self.conditions = conditions
    self.actions = actions
    self.tombstone = tombstone
    self.updatedAt = updatedAt
  }

  public var isAlive: Bool { !tombstone }

  /// Deterministic id for a rule derived from its content (offline devices
  /// creating the same rule converge without traffic). Covers name + stage
  /// only: two rules with the same name and stage converge even if their
  /// conditions/actions differ — genuinely distinct rules MUST have
  /// distinct names (rename to fork; the id never hashes conditions).
  public static func deterministicID(name: String, stage: RuleStage) -> UUID {
    DeterministicID.uuid(
      domain: "rule",
      key: "\(stage.rawValue):\(name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())")
  }

  /// Specificity score (higher = more specific). `is` beats `contains`;
  /// regex beats comparisons; negations rank lowest. Rules apply least→most
  /// specific within a stage so narrow rules win.
  public var specificity: Int {
    conditions.reduce(0) { $0 + RuleEngine.specificityWeight($1.op) }
  }
}

/// Read-only context a rule evaluates against. Dictionaries keep evaluation
/// O(conditions) with no per-condition scans (the <50-query batching
/// contract: one pass over ranked rules, no I/O inside).
public struct RuleContext {
  public var payeeNames: [UUID: String]
  public var accountNames: [UUID: String]
  public var categoryNames: [UUID: String]
  /// Category id → group name.
  public var categoryGroups: [UUID: String]
  public var calendar: Calendar

  public init(
    payeeNames: [UUID: String] = [:],
    accountNames: [UUID: String] = [:],
    categoryNames: [UUID: String] = [:],
    categoryGroups: [UUID: String] = [:],
    calendar: Calendar = .current
  ) {
    self.payeeNames = payeeNames
    self.accountNames = accountNames
    self.categoryNames = categoryNames
    self.categoryGroups = categoryGroups
    self.calendar = calendar
  }
}

public enum RuleEngine {
  // MARK: - Ranking

  static func specificityWeight(_ op: RuleConditionOp) -> Int {
    switch op {
    case .is: return 10
    case .matches: return 8
    case .between, .gt, .gte, .lt, .lte: return 6
    case .contains: return 4
    case .isNot, .notOneOf: return 2
    case .hasTags: return 1
    }
  }

  /// Rules of one stage, least→most specific (stable by id for ties).
  public static func ranked(_ rules: [BudgetRule]) -> [BudgetRule] {
    rules.sorted {
      if $0.specificity != $1.specificity { return $0.specificity < $1.specificity }
      return $0.id.uuidString < $1.id.uuidString
    }
  }

  // MARK: - Matching

  public static func matches(
    _ tx: BudgetTransaction, rule: BudgetRule, context: RuleContext
  ) -> Bool {
    guard !rule.conditions.isEmpty else { return true }
    let results = rule.conditions.map { matchesCondition($0, tx: tx, context: context) }
    switch rule.conditionsOp {
    case .all: return results.allSatisfy { $0 }
    case .any: return results.contains(true)
    }
  }

  private static func matchesCondition(
    _ cond: RuleCondition, tx: BudgetTransaction, context: RuleContext
  ) -> Bool {
    switch cond.field {
    case .importedPayee:
      let raw = (tx.importedName ?? tx.payee)
      return matchText(raw, op: cond.op, value: cond.value)
    case .payee:
      let display: String
      if let pid = tx.payeeID, let name = context.payeeNames[pid] {
        display = name
      } else {
        display = tx.payee
      }
      return matchText(display, op: cond.op, value: cond.value)
    case .notes:
      return matchText(tx.note, op: cond.op, value: cond.value)
    case .tags:
      let tags = noteTags(tx.note)
      switch cond.op {
      case .hasTags, .contains:
        return tags.contains(cond.value.lowercased())
      case .is:
        return tags == Set([cond.value.lowercased()])
      case .isNot:
        return tags != Set([cond.value.lowercased()])
      case .notOneOf:
        let banned = cond.value.split(separator: ",").map {
          $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        return tags.isDisjoint(with: banned)
      default:
        return false
      }
    case .account:
      let got = tx.accountID?.uuidString ?? ""
      return matchID(got, op: cond.op, value: cond.value)
    case .category:
      let got: String
      if let splits = tx.splits, !splits.isEmpty {
        // Split parents match when ANY child carries the category.
        let ids = splits.compactMap(\.categoryID).map(\.uuidString)
        switch cond.op {
        case .is: return ids.contains(cond.value)
        case .isNot: return !ids.contains(cond.value)
        case .notOneOf:
          let banned = cond.value.split(separator: ",").map(String.init)
          return ids.allSatisfy { !banned.contains($0) }
        default: return false
        }
      } else {
        got = tx.categoryID?.uuidString ?? ""
      }
      return matchID(got, op: cond.op, value: cond.value)
    case .categoryGroup:
      let group: String
      if let cid = tx.categoryID {
        group = context.categoryGroups[cid] ?? ""
      } else {
        group = tx.splits?.compactMap { $0.categoryID }
          .compactMap { context.categoryGroups[$0] }.first ?? ""
      }
      return matchText(group, op: cond.op, value: cond.value)
    case .date:
      return matchDate(tx.date, op: cond.op, value: cond.value, value2: cond.value2)
    case .cleared:
      let want = cond.value.lowercased() == "true"
      switch cond.op {
      case .is: return tx.cleared == want
      case .isNot: return tx.cleared != want
      default: return false
      }
    case .amount:
      return matchAmount(tx.amountCents, op: cond.op, value: cond.value, value2: cond.value2)
    case .inflow:
      // Money IN (P1-5): positive amounts in income-group categories
      // (paychecks — ordinary income rows are positive, never negative)
      // plus negative-amount legs (transfer in-legs). Split parents
      // evaluate on the parent row (category nil → 0).
      let magnitude: Int = {
        if tx.amountCents < 0 { return -tx.amountCents }
        if let cid = tx.categoryID, let g = context.categoryGroups[cid],
          CategoryGroup.isIncomeGroupName(g)
        {
          return tx.amountCents
        }
        return 0
      }()
      return matchAmount(magnitude, op: cond.op, value: cond.value, value2: cond.value2)
    case .outflow:
      // Money OUT: positive spend outside income groups (uncategorized
      // positives count — money left). Income-group positives are inflows,
      // never outflows.
      let outMagnitude: Int = {
        guard tx.amountCents > 0 else { return 0 }
        if let cid = tx.categoryID, let g = context.categoryGroups[cid],
          CategoryGroup.isIncomeGroupName(g)
        {
          return 0
        }
        return tx.amountCents
      }()
      return matchAmount(outMagnitude, op: cond.op, value: cond.value, value2: cond.value2)
    }
  }

  static func matchText(_ got: String, op: RuleConditionOp, value: String) -> Bool {
    switch op {
    case .is:
      return got.compare(value, options: .caseInsensitive) == .orderedSame
    case .isNot:
      return got.compare(value, options: .caseInsensitive) != .orderedSame
    case .contains:
      return got.localizedCaseInsensitiveContains(value)
    case .notOneOf:
      let banned = value.split(separator: ",").map {
        $0.trimmingCharacters(in: .whitespacesAndNewlines)
      }
      return !banned.contains(where: {
        got.compare($0, options: .caseInsensitive) == .orderedSame
      })
    case .matches:
      guard let re = try? NSRegularExpression(
        pattern: value, options: [.caseInsensitive])
      else { return false }
      let range = NSRange(got.startIndex..., in: got)
      return re.firstMatch(in: got, range: range) != nil
    default:
      return false
    }
  }

  private static func matchID(_ got: String, op: RuleConditionOp, value: String) -> Bool {
    switch op {
    case .is:
      return got.lowercased() == value.lowercased()
    case .isNot:
      return got.lowercased() != value.lowercased()
    case .notOneOf:
      let banned = value.split(separator: ",").map {
        $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      }
      return !banned.contains(got.lowercased())
    case .contains:
      return got.localizedCaseInsensitiveContains(value)
    default:
      return false
    }
  }

  static func matchAmount(
    _ cents: Int, op: RuleConditionOp, value: String, value2: String?
  ) -> Bool {
    // Operands accept dollars ("12.50") or raw cents ("1250c").
    func num(_ s: String) -> Int? {
      let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
      if t.lowercased().hasSuffix("c") {
        return Int(t.dropLast())
      }
      return TemplateParser.parseDollars(t)
    }
    guard let target = num(value) else { return false }
    switch op {
    case .is: return cents == target
    case .isNot: return cents != target
    case .gt: return cents > target
    case .gte: return cents >= target
    case .lt: return cents < target
    case .lte: return cents <= target
    case .between:
      guard let upper = value2.flatMap(num) else { return false }
      let lo = min(target, upper), hi = max(target, upper)
      return cents >= lo && cents <= hi
    default: return false
    }
  }

  static func matchDate(
    _ date: Date, op: RuleConditionOp, value: String, value2: String?
  ) -> Bool {
    func day(_ s: String) -> Date? {
      let parts = s.trimmingCharacters(in: .whitespacesAndNewlines)
        .split(separator: "-").compactMap { Int($0) }
      guard parts.count == 3 else { return nil }
      var comps = DateComponents()
      comps.year = parts[0]
      comps.month = parts[1]
      comps.day = parts[2]
      comps.hour = 12
      let gregorian = Calendar(identifier: .gregorian)
      guard let date = gregorian.date(from: comps) else { return nil }
      // Round-trip guard: "2026-13-40" must not match — never roll over.
      let check = gregorian.dateComponents([.year, .month, .day], from: date)
      guard check.year == parts[0], check.month == parts[1],
        check.day == parts[2]
      else { return nil }
      return date
    }
    guard let target = day(value) else { return false }
    let cal = Calendar(identifier: .gregorian)
    // Day precision throughout (P2): gt/lt compare calendar days, matching
    // `is` — instants would make "after 2026-12-01" false for a 9am
    // transaction on the 2nd against a noon target.
    let got = cal.startOfDay(for: date)
    let want = cal.startOfDay(for: target)
    switch op {
    case .is: return got == want
    case .isNot: return got != want
    case .gt: return got > want
    case .gte: return got >= want
    case .lt: return got < want
    case .lte: return got <= want
    case .between:
      guard let upper = value2.flatMap(day) else { return false }
      let hi = cal.startOfDay(for: upper)
      let lo = min(want, hi), top = max(want, hi)
      return got >= lo && got <= top
    default: return false
    }
  }

  /// Same-month check for `setDate` results against "2026-12" style keys.
  /// The engine parses any well-formed date; the STORE lane enforces
  /// containment with this helper (refuse or re-key cross-month results),
  /// so a rule can never silently move a transaction out of the month file
  /// the caller is holding. Malformed keys never match.
  public static func isSameMonth(
    _ date: Date, monthKey: String, calendar: Calendar = .current
  ) -> Bool {
    let parts = monthKey.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 2 else { return false }
    let comps = calendar.dateComponents([.year, .month], from: date)
    return comps.year == parts[0] && comps.month == parts[1]
  }

  /// `#tag` tokens in a note (lowercased, without the hash).
  public static func noteTags(_ note: String) -> Set<String> {
    var tags = Set<String>()
    for token in note.split(whereSeparator: \.isWhitespace) {
      guard token.hasPrefix("#"), token.count > 1 else { continue }
      let tag = token.dropFirst()
        .trimmingCharacters(in: .punctuationCharacters)
        .lowercased()
      if !tag.isEmpty { tags.insert(tag) }
    }
    return tags
  }

  // MARK: - Actions

  public struct ActionOutcome: Equatable {
    /// Rule ids that changed the transaction, in application order.
    public var appliedRuleIDs: [UUID] = []
    /// Category changed by a rule (the store learns it onto the payee).
    public var learnedCategoryID: UUID?
    /// Schedule linked by a `link-schedule` action (rule → schedule
    /// direction). Advisory only: the materialize loop resolves schedules
    /// by `RecurSchedule.ruleID` (schedule → rule) and never reads this
    /// field — the CALLER owns the contract (e.g. the entry UI associating
    /// a transaction with a schedule, or the store lane linking a posted
    /// row back to its schedule). Last writer wins when several rules link.
    public var linkedScheduleID: UUID?
  }

  /// Run all three stages over `tx` (pre → standard → post, least→most
  /// specific inside each stage). System rows (opening/transfer) skip rule
  /// actions that would corrupt them: category/payee/split actions are
  /// refused on those rows. Returns what fired.
  @discardableResult
  public static func run(
    tx: inout BudgetTransaction, rules: [BudgetRule], context: RuleContext
  ) -> ActionOutcome {
    var outcome = ActionOutcome()
    let live = rules.filter(\.isAlive)
    for stage in [RuleStage.pre, .standard, .post] {
      for rule in ranked(live.filter { $0.stage == stage }) {
        guard matches(tx, rule: rule, context: context) else { continue }
        var changed = false
        for action in rule.actions {
          if applyAction(action, tx: &tx, context: context, outcome: &outcome) {
            changed = true
          }
        }
        if changed { outcome.appliedRuleIDs.append(rule.id) }
      }
    }
    return outcome
  }

  /// Run a single stage (the store runs `pre` on raw text before payee
  /// resolution, then standard+post after).
  @discardableResult
  public static func run(
    stage: RuleStage, tx: inout BudgetTransaction,
    rules: [BudgetRule], context: RuleContext
  ) -> ActionOutcome {
    var outcome = ActionOutcome()
    let live = ranked(rules.filter { $0.isAlive && $0.stage == stage })
    for rule in live {
      guard matches(tx, rule: rule, context: context) else { continue }
      var changed = false
      for action in rule.actions {
        if applyAction(action, tx: &tx, context: context, outcome: &outcome) {
          changed = true
        }
      }
      if changed { outcome.appliedRuleIDs.append(rule.id) }
    }
    return outcome
  }

  private static func applyAction(
    _ action: RuleAction, tx: inout BudgetTransaction,
    context: RuleContext, outcome: inout ActionOutcome
  ) -> Bool {
    let isSystem = tx.isOpeningBalance || tx.transferID != nil
    switch action.kind {
    case .setCategory:
      guard !isSystem, !tx.isSplit else { return false }
      guard let raw = action.value, let id = UUID(uuidString: raw) else { return false }
      guard context.categoryNames[id] != nil, tx.categoryID != id else { return false }
      tx.categoryID = id
      outcome.learnedCategoryID = id
      return true
    case .setPayee:
      guard !isSystem else { return false }
      guard let name = action.value?.trimmingCharacters(in: .whitespacesAndNewlines),
        !name.isEmpty, tx.payee != name
      else { return false }
      tx.payee = name
      tx.payeeID = nil // re-resolve on save
      return true
    case .setAccount:
      guard !isSystem else { return false }
      guard let raw = action.value else { return false }
      let id = raw.isEmpty ? nil : UUID(uuidString: raw)
      guard raw.isEmpty || (id != nil && context.accountNames[id!] != nil) else {
        return false
      }
      guard tx.accountID != id else { return false }
      tx.accountID = id
      return true
    case .setNotes:
      guard let text = action.value, tx.note != text else { return false }
      tx.note = text
      return true
    case .prependNotes:
      guard let text = action.value, !text.isEmpty else { return false }
      let next = tx.note.isEmpty ? text : "\(text) \(tx.note)"
      guard next != tx.note else { return false }
      tx.note = next
      return true
    case .appendNotes:
      guard let text = action.value, !text.isEmpty else { return false }
      let next = tx.note.isEmpty ? text : "\(tx.note) \(text)"
      guard next != tx.note else { return false }
      tx.note = next
      return true
    case .setCleared:
      // Opening markers are always cleared (Models normalization would
      // instantly undo `false`); reporting that as applied would lie.
      guard !tx.isOpeningBalance else { return false }
      guard let raw = action.value?.lowercased() else { return false }
      let want = raw == "true"
      guard raw == "true" || raw == "false", tx.cleared != want else { return false }
      tx.cleared = want
      return true
    case .setDate:
      // Parses any well-formed calendar date (round-trip validated) but
      // does NOT enforce month containment: the store lane owns that via
      // `isSameMonth` (refusing or re-keying cross-month results), so the
      // engine never silently moves a row out of the caller's month file.
      guard let raw = action.value else { return false }
      let parts = raw.split(separator: "-").compactMap { Int($0) }
      guard parts.count == 3 else { return false }
      var comps = DateComponents()
      comps.year = parts[0]
      comps.month = parts[1]
      comps.day = parts[2]
      comps.hour = 12
      let gregorian = Calendar(identifier: .gregorian)
      guard let date = gregorian.date(from: comps) else {
        return false
      }
      // Round-trip guard: "2026-13-40" must refuse, not roll over.
      let check = gregorian.dateComponents([.year, .month, .day], from: date)
      guard check.year == parts[0], check.month == parts[1],
        check.day == parts[2]
      else { return false }
      guard tx.date != date else { return false }
      tx.date = date
      return true
    case .linkSchedule:
      guard let raw = action.value, let id = UUID(uuidString: raw) else { return false }
      outcome.linkedScheduleID = id
      return true
    case .setSplitAmount:
      return applySplitAmount(action, tx: &tx)
    }
  }

  /// `set-split-amount` on a split transaction: set the child in
  /// `action.value`-category per `splitMode`, absorbing the delta into the
  /// single sibling when exactly two children exist (`remainder` needs no
  /// sibling). Refuses anything that would break Σ children == parent.
  static func applySplitAmount(_ action: RuleAction, tx: inout BudgetTransaction) -> Bool {
    guard var splits = tx.splits, !splits.isEmpty,
      let raw = action.value, let target = UUID(uuidString: raw),
      let idx = splits.firstIndex(where: { $0.categoryID == target })
    else { return false }
    let parent = tx.amountCents
    let others = splits.indices.filter { $0 != idx }.map { splits[$0].amountCents }.reduce(0, +)
    let current = splits[idx].amountCents
    let desired: Int
    switch action.splitMode ?? .fixed {
    case .fixed:
      guard let cents = action.amount, cents >= 0 else { return false }
      desired = cents
    case .percent:
      guard let pct = action.amount, pct >= 0 else { return false }
      desired = Int((Double(parent) * Double(pct) / 100.0).rounded(.down))
    case .remainder:
      desired = max(0, parent - others)
    case .formula:
      // Tiny evaluator over `total` (the parent amount in cents): numbers,
      // +, -, *, /, parentheses. Anything else refuses.
      guard let expr = action.formula, !expr.isEmpty,
        let v = evaluateFormula(expr, total: Double(parent)), v >= 0
      else { return false }
      desired = Int(v.rounded(.down))
    }
    guard desired != current else { return false }
    if case .remainder = action.splitMode {
      // Remainder always balances by construction (others + desired == parent
      // when others ≤ parent; otherwise refuses).
      guard others <= parent else { return false }
      splits[idx].amountCents = desired
      tx.splits = splits
      return true
    }
    // Absorb the delta into the single sibling (exactly-2-children case);
    // otherwise the sum would break — refuse.
    guard splits.count == 2 else { return false }
    let sib = splits.indices.first(where: { $0 != idx })!
    // `others` IS the sibling's amount here (exactly one non-target child),
    // so the sibling's new amount is just the parent minus the target.
    let siblingNew = parent - desired
    guard siblingNew >= 0 else { return false }
    splits[idx].amountCents = desired
    splits[sib].amountCents = siblingNew
    guard splits.reduce(0, { $0 + $1.amountCents }) == parent else { return false }
    tx.splits = splits
    return true
  }
}

/// Minimal arithmetic evaluator for split formulas: numbers, `total`, `+`,
/// `-`, `*`, `/`, parentheses. Returns nil on any malformed input.
func evaluateFormula(_ expr: String, total: Double) -> Double? {
  var tokens: [FormulaToken] = []
  var i = expr.startIndex
  while i < expr.endIndex {
    let ch = expr[i]
    if ch.isWhitespace {
      i = expr.index(after: i)
      continue
    }
    if ch.isNumber || ch == "." {
      var j = i
      while j < expr.endIndex && (expr[j].isNumber || expr[j] == ".") {
        j = expr.index(after: j)
      }
      guard let n = Double(expr[i..<j]) else { return nil }
      tokens.append(.num(n))
      i = j
      continue
    }
    if ch.isLetter {
      var j = i
      while j < expr.endIndex && expr[j].isLetter { j = expr.index(after: j) }
      guard expr[i..<j].lowercased() == "total" else { return nil }
      tokens.append(.num(total))
      i = j
      continue
    }
    switch ch {
    case "+": tokens.append(.plus)
    case "-": tokens.append(.minus)
    case "*": tokens.append(.times)
    case "/": tokens.append(.div)
    case "(": tokens.append(.lparen)
    case ")": tokens.append(.rparen)
    default: return nil
    }
    i = expr.index(after: i)
  }
  var pos = 0
  func parseExpr() -> Double? {
    guard var v = parseTerm() else { return nil }
    while pos < tokens.count {
      if tokens[pos] == .plus { pos += 1; guard let r = parseTerm() else { return nil }; v += r }
      else if tokens[pos] == .minus { pos += 1; guard let r = parseTerm() else { return nil }; v -= r }
      else { break }
    }
    return v
  }
  func parseTerm() -> Double? {
    guard var v = parseFactor() else { return nil }
    while pos < tokens.count {
      if tokens[pos] == .times { pos += 1; guard let r = parseFactor() else { return nil }; v *= r }
      else if tokens[pos] == .div {
        pos += 1
        guard let r = parseFactor(), r != 0 else { return nil }
        v /= r
      } else { break }
    }
    return v
  }
  func parseFactor() -> Double? {
    guard pos < tokens.count else { return nil }
    let t = tokens[pos]
    pos += 1
    switch t {
    case .num(let n): return n
    case .lparen:
      guard let v = parseExpr(), pos < tokens.count, tokens[pos] == .rparen else {
        return nil
      }
      pos += 1
      return v
    case .minus:
      // Unary minus (P2): the minus is already consumed (`pos` points
      // past it) — negate the following factor ("-total * 2" parses as
      // (-total) * 2). Previously this silently refused.
      guard let v = parseFactor() else { return nil }
      return -v
    default: return nil
    }
  }
  guard let v = parseExpr(), pos == tokens.count, v.isFinite else { return nil }
  return v
}

private enum FormulaToken: Equatable {
  case num(Double)
  case plus
  case minus
  case times
  case div
  case lparen
  case rparen
}

/// Split distribution helpers (plan 02 §4 polish): even/proportional fills
/// for the split editor. Amounts are integer cents; both guarantee
/// Σ out == total (largest-remainder on the penny split).
public enum SplitDistribute {
  /// Split `total` evenly across `count` rows (first rows take the extra
  /// pennies). Empty for non-positive counts.
  public static func even(total: Int, count: Int) -> [Int] {
    guard count > 0, total >= 0 else { return [] }
    let base = total / count
    let extra = total % count
    return (0..<count).map { $0 < extra ? base + 1 : base }
  }

  /// Split `total` proportionally to `weights` (largest-remainder: floors
  /// first, then leftover pennies to the largest fractions, ties by index).
  /// Empty weights or a non-positive weight sum fills zeros (never divides
  /// by zero). Negative weights clamp to zero.
  public static func proportional(total: Int, weights: [Int]) -> [Int] {
    guard !weights.isEmpty, total >= 0 else { return [] }
    let clean = weights.map { max(0, $0) }
    let sum = clean.reduce(0, +)
    guard sum > 0 else { return Array(repeating: 0, count: weights.count) }
    let exact = clean.map { Double(total) * Double($0) / Double(sum) }
    var floors = exact.map { Int($0.rounded(.down)) }
    var leftover = total - floors.reduce(0, +)
    let order = exact.indices.sorted {
      let fa = exact[$0] - Double(floors[$0])
      let fb = exact[$1] - Double(floors[$1])
      if fa != fb { return fa > fb }
      return $0 < $1
    }
    var k = 0
    while leftover > 0, k < order.count {
      floors[order[k]] += 1
      leftover -= 1
      k += 1
    }
    return floors
  }
}
