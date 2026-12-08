import Foundation

// MARK: - Actual-style rule engine (plan 02 §2), client-side 3-stage
//
// When: every import/manual add. `pre → default → post`, auto-ranked
// least→most specific (`is` beats `contains`). Conditions read
// `imported_payee` raw in `pre` vs canonical `payee` later; actions `set`
// category/payee/account/notes/cleared/date, `set-split-amount`, and
// `link-schedule`. Payee flow: exact → rule → create + `learn_categories`.
// Pure: no I/O, unit-testable. The store applies outputs in one batch
// (stays <50 queries by batching).

/// Lightweight rule input (mirrors the fields rules can read). The store
/// maps `BudgetTransaction` → `RuleInput` before firing.
public struct RuleInput: Equatable {
  public var importedPayee: String
  public var payee: String
  public var accountID: UUID?
  public var categoryID: UUID?
  public var date: Date
  public var notes: String
  public var tags: [String]
  public var amountCents: Int
  public var cleared: Bool

  public init(
    importedPayee: String, payee: String, accountID: UUID? = nil,
    categoryID: UUID? = nil, date: Date = Date(), notes: String = "",
    tags: [String] = [], amountCents: Int = 0, cleared: Bool = false
  ) {
    self.importedPayee = importedPayee
    self.payee = payee
    self.accountID = accountID
    self.categoryID = categoryID
    self.date = date
    self.notes = notes
    self.tags = tags
    self.amountCents = amountCents
    self.cleared = cleared
  }

  public var isInflow: Bool { amountCents < 0 }
}

/// Rule output: `set` actions only (nil = untouched). `set-split-amount`
/// carries fixed/percent/formula/remainder as an opaque string the store
/// interprets; `link-schedule` carries the schedule id string.
public struct RuleOutput: Equatable {
  public var categoryID: UUID?
  public var categoryTouched: Bool = false
  public var payee: String?
  public var accountID: UUID?
  public var accountTouched: Bool = false
  public var notes: String?
  public var notesAppend: String?
  public var notesPrepend: String?
  public var cleared: Bool?
  public var date: Date?
  public var splitAmount: String?
  public var linkedScheduleID: UUID?

  public init() {}
}

public enum RuleEngine {
  /// Fire all live rules for one stage, least→most specific (later wins).
  public static func fire(
    rules: [Rule], stage: RuleStage, input: RuleInput,
    categoryGroup: (UUID?) -> String? = { _ in nil }
  ) -> RuleOutput {
    var out = RuleOutput()
    let staged = rules.filter { $0.stage == stage && $0.isAlive }
      .sorted { $0.specificity < $1.specificity }
    for rule in staged {
      guard matches(rule: rule, input: input, categoryGroup: categoryGroup) else { continue }
      apply(actions: rule.actions, output: &out)
    }
    return out
  }

  /// Fire pre → default → post in order (later stages see earlier outputs
  /// for payee/category when the caller threads them back into `input`).
  public static func fireAll(
    rules: [Rule], input: RuleInput,
    categoryGroup: (UUID?) -> String? = { _ in nil }
  ) -> RuleOutput {
    var merged = RuleOutput()
    var cursor = input
    for stage in [RuleStage.pre, .default, .post] as [RuleStage] {
      let out = fire(rules: rules, stage: stage, input: cursor, categoryGroup: categoryGroup)
      if out.categoryTouched, let id = out.categoryID {
        cursor.categoryID = id
        merged.categoryID = id
        merged.categoryTouched = true
      }
      if let p = out.payee { cursor.payee = p; merged.payee = p }
      if out.accountTouched { cursor.accountID = out.accountID; merged.accountID = out.accountID; merged.accountTouched = true }
      if let n = out.notes { cursor.notes = n; merged.notes = n }
      if let c = out.cleared { merged.cleared = c }
      if let d = out.date { merged.date = d }
      if let s = out.splitAmount { merged.splitAmount = s }
      if let l = out.linkedScheduleID { merged.linkedScheduleID = l }
    }
    return merged
  }

  // MARK: - Matching

  static func matches(
    rule: Rule, input: RuleInput,
    categoryGroup: (UUID?) -> String? = { _ in nil }
  ) -> Bool {
    guard !rule.conditions.isEmpty else { return true }
    let results = rule.conditions.map {
      matchesCondition($0, stage: rule.stage, input: input, categoryGroup: categoryGroup)
    }
    return rule.conditionsOp == "any" ? results.contains(true) : !results.contains(false)
  }

  static func matchesCondition(
    _ cond: RuleCondition, stage: RuleStage, input: RuleInput,
    categoryGroup: (UUID?) -> String? = { _ in nil }
  ) -> Bool {
    let fieldValue: String = {
      switch cond.field.lowercased() {
      case "imported_payee": return input.importedPayee
      case "payee": return stage == .pre ? input.importedPayee : input.payee
      case "notes", "note": return input.notes
      case "account": return input.accountID?.uuidString ?? ""
      case "category": return input.categoryID?.uuidString ?? ""
      case "category_group": return categoryGroup(input.categoryID) ?? ""
      case "amount", "inflow", "outflow": return String(input.amountCents)
      case "cleared": return input.cleared ? "true" : "false"
      case "date": return String(Int(input.date.timeIntervalSince1970))
      case "tags": return input.tags.joined(separator: " ")
      default: return ""
      }
    }()
    switch cond.op {
    case .is_:
      if cond.field.lowercased() == "amount" { return (Int(cond.value) ?? .max) == input.amountCents }
      if cond.field.lowercased() == "cleared" {
        return (cond.value.lowercased() == "true") == input.cleared
      }
      return fieldValue.localizedCaseInsensitiveCompare(cond.value) == .orderedSame
    case .isNot:
      return fieldValue.localizedCaseInsensitiveCompare(cond.value) != .orderedSame
    case .contains:
      return fieldValue.localizedCaseInsensitiveContains(cond.value)
    case .notOneOf:
      let opts = cond.value.components(separatedBy: ",").map {
        $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      }
      return !opts.contains(fieldValue.lowercased())
    case .matches:
      guard let re = try? NSRegularExpression(pattern: cond.value, options: .caseInsensitive) else {
        return false
      }
      return re.firstMatch(in: fieldValue, range: NSRange(fieldValue.startIndex..., in: fieldValue)) != nil
    case .between:
      let parts = cond.value.components(separatedBy: ",").compactMap { Int($0.trimmed) }
      guard parts.count == 2 else { return false }
      return input.amountCents >= min(parts[0], parts[1]) && input.amountCents <= max(parts[0], parts[1])
    case .gt: return (Int(fieldValue) ?? 0) > (Int(cond.value) ?? .max)
    case .gte: return (Int(fieldValue) ?? 0) >= (Int(cond.value) ?? .max)
    case .lt: return (Int(fieldValue) ?? 0) < (Int(cond.value) ?? .min)
    case .lte: return (Int(fieldValue) ?? 0) <= (Int(cond.value) ?? .min)
    case .hasTags:
      let want = cond.value.components(separatedBy: ",").map { $0.trimmed.lowercased() }.filter { !$0.isEmpty }
      let have = Set(input.tags.map { $0.lowercased() })
      return want.allSatisfy(have.contains)
    }
  }

  // MARK: - Actions

  static func apply(actions: [RuleAction], output: inout RuleOutput) {
    for action in actions {
      switch action.kind.lowercased() {
      case "set-category":
        if action.value.lowercased() == "null" || action.value.isEmpty {
          output.categoryID = nil
        } else if let id = UUID(uuidString: action.value) {
          output.categoryID = id
        }
        output.categoryTouched = true
      case "set-payee":
        output.payee = action.value
      case "set-account":
        if action.value.lowercased() == "null" || action.value.isEmpty {
          output.accountID = nil
        } else if let id = UUID(uuidString: action.value) {
          output.accountID = id
        }
        output.accountTouched = true
      case "set-notes":
        output.notes = action.value
      case "append-notes":
        output.notesAppend = (output.notesAppend ?? "") + action.value
      case "prepend-notes":
        output.notesPrepend = action.value + (output.notesPrepend ?? "")
      case "set-cleared":
        output.cleared = action.value.lowercased() == "true" || action.value == "1"
      case "set-date":
        if let t = TimeInterval(action.value) {
          output.date = Date(timeIntervalSince1970: t)
        } else {
          let f = ISO8601DateFormatter()
          output.date = f.date(from: action.value)
        }
      case "set-split-amount":
        output.splitAmount = action.value
      case "link-schedule":
        output.linkedScheduleID = UUID(uuidString: action.value)
      default:
        break
      }
    }
  }
}

private extension String {
  var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
