import Foundation
import SwiftUI

/// Zero-based monthly plan models (EveryDollar-style UX).
///
/// The plan is a pure value model so envelope math is unit-testable without
/// any persistence or UI. Amounts are integer minor units (cents).

public struct BudgetMonth: Codable, Equatable, Identifiable {
  public var id: String { monthKey }
  public let monthKey: String  // "2026-12"
  public var plannedIncome: Int
  public var groups: [CategoryGroup]

  public init(monthKey: String, plannedIncome: Int = 0, groups: [CategoryGroup] = []) {
    self.monthKey = monthKey
    self.plannedIncome = plannedIncome
    self.groups = groups
  }
}

public struct CategoryGroup: Codable, Equatable, Identifiable {
  public let id: UUID
  public var name: String
  public var categories: [BudgetCategory]

  public init(id: UUID = UUID(), name: String, categories: [BudgetCategory] = []) {
    self.id = id
    self.name = name
    self.categories = categories
  }

  /// Upstream has exactly one income group by convention ("Only one income
  /// group can ever exist"); iOS has no group management (groups are
  /// web-owned), so the convention here is name-based (case-insensitive).
  /// Income activity is money IN (received), never spending: envelope math
  /// excludes these groups from `totalSpent`/`overspentCategories`, and the
  /// Budget tab renders received wording for them.
  public var isIncomeGroup: Bool { Self.isIncomeGroupName(name) }

  /// Shared income-group predicate (cubic PR #12): every path — math,
  /// migration, selection, validation — trims and folds case identically,
  /// so a legacy `"  Income "` group never leaks into expense handling.
  public static func isIncomeGroupName(_ name: String) -> Bool {
    name.trimmingCharacters(in: .whitespacesAndNewlines)
      .localizedCaseInsensitiveCompare("Income") == .orderedSame
  }
}

// MARK: Category identity (emoji + color, both optional)
//
// Lives in Models (not Views): the store and sync paths reference it.
// Emoji is optional, never required.

public extension BudgetCategory {
  /// Leading emoji, if the user set one. Normalized on read so legacy
  /// snapshots with blank or multi-grapheme values still satisfy the
  /// single-grapheme invariant (nil = no emoji).
  var displayEmoji: String? {
    guard let emoji, let n = CategoryIdentity.normalizeEmoji(emoji) else { return nil }
    return n
  }

  /// Resolved accent color from `colorHex`, falling back to the curated
  /// default green ("34C759", palette[0]).
  var accentColor: Color {
    CategoryIdentity.color(hex: colorHex)
  }
}

/// Identity helpers: emoji validation + a fixed palette so colors stay
/// harmonious in both themes (never neon-on-black).
public enum CategoryIdentity {
  /// Small curated palette (hex). Warm default first, calm throughout.
  public static let palette: [String] = [
    "34C759", "0A84FF", "FF9F0A", "FF375F", "BF5AF2",
    "64D2F7", "FFD60A", "FF6482", "30B0C7", "AC8E68",
  ]

  /// Normalize an emoji entry: trims, keeps the first grapheme cluster,
  /// blank → nil. Never required — nil just means "no emoji".
  public static func normalizeEmoji(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let first = trimmed.first else { return nil }
    return String(first)
  }

  /// Validate a hex string (`RRGGBB`, optional single leading `#`).
  /// Nil/blank → nil (falls back to default green, not an error). Only one
  /// leading `#` is stripped — interior `#` (e.g. `12#34A`) is invalid.
  public static func normalizeHex(_ raw: String?) -> String? {
    guard let raw else { return nil }
    var hex = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    guard !hex.isEmpty else { return nil }
    if hex.hasPrefix("#") { hex.removeFirst() }
    guard hex.count == 6, hex.allSatisfy(\.isHexDigit) else { return nil }
    return hex
  }

  /// Resolve a hex string to a SwiftUI color. Invalid/nil → curated
  /// default green ("34C759", palette[0]).
  public static func color(hex: String?) -> Color {
    guard let (r, g, b) = rgb(hex: hex) else {
      return Color(red: 0x34 / 255, green: 0xC7 / 255, blue: 0x59 / 255)
    }
    return Color(red: r, green: g, blue: b)
  }

  /// Relative-luminance check for overlay ink: light dots (yellow, sky)
  /// take a black check, saturated dots keep white.
  public static func isLight(hex: String) -> Bool {
    guard let (r, g, b) = rgb(hex: hex) else { return false }
    return 0.2126 * r + 0.7152 * g + 0.0722 * b > 0.6
  }

  private static func rgb(hex: String?) -> (Double, Double, Double)? {
    guard let hex = normalizeHex(hex),
      let value = UInt32(hex, radix: 16)
    else { return nil }
    return (
      Double((value >> 16) & 0xFF) / 255,
      Double((value >> 8) & 0xFF) / 255,
      Double(value & 0xFF) / 255
    )
  }
}

public struct BudgetCategory: Codable, Equatable, Identifiable {
  public let id: UUID
  public var name: String
  public var planned: Int
  public var spent: Int
  /// Rollover marker (plan 06): forced on while the category is a fund
  /// (leftover carries month-to-month); kept as history when unmade.
  /// Projects to upstream `carryover` for the web client.
  public var carryover: Bool
  /// Hidden from the default Budget list (plan 11): the row collapses into a
  /// "Hidden" section instead of the main flow. Hiding warns but allows a
  /// nonzero balance; hidden rows still count in totals and stay editable.
  public var isHidden: Bool
  /// Template/goal note (plan 02 §1): `#template` DSL lines compiled by
  /// `TemplateCompiler` (see `TemplateParser.swift`). Rides the whole-month
  /// structure envelope (it lives on the category row); `nil`/empty = none.
  public var goalDef: String?
  /// Optional identity (salvaged from #10): user emoji + palette hex
  /// (`RRGGBB`). Both optional — emoji is never required. Tolerant decode
  /// keeps pre-identity snapshots visible.
  public var emoji: String?
  public var colorHex: String?
  public init(
    id: UUID = UUID(), name: String, planned: Int = 0, spent: Int = 0,
    carryover: Bool = false, isHidden: Bool = false, goalDef: String? = nil,
    emoji: String? = nil, colorHex: String? = nil
  ) {
    self.id = id
    self.name = name
    self.planned = planned
    self.spent = spent
    self.carryover = carryover
    self.isHidden = isHidden
    self.goalDef = goalDef
    self.emoji = emoji.flatMap(CategoryIdentity.normalizeEmoji)
    self.colorHex = CategoryIdentity.normalizeHex(colorHex)
  }

  public var remaining: Int { planned - spent }
  public var isOverspent: Bool { spent > planned }

  private enum CodingKeys: String, CodingKey {
    case id, name, planned, spent, carryover, isHidden, goalDef, emoji, colorHex
  }

  /// Tolerant decoder (plan 06): pre-carryover snapshots (missing key)
  /// decode as ordinary non-rollover categories — legacy default
  /// `isFund = false` needs no migration.
  /// (plan 11): pre-hidden snapshots (missing key) decode as visible.
  /// (plan 02): pre-template snapshots (missing key) carry no template.
  /// (salvage #10): pre-identity snapshots (missing keys) decode as
  /// no-emoji/default-color.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(UUID.self, forKey: .id)
    name = try c.decode(String.self, forKey: .name)
    planned = try c.decodeIfPresent(Int.self, forKey: .planned) ?? 0
    spent = try c.decodeIfPresent(Int.self, forKey: .spent) ?? 0
    carryover = try c.decodeIfPresent(Bool.self, forKey: .carryover) ?? false
    isHidden = try c.decodeIfPresent(Bool.self, forKey: .isHidden) ?? false
    goalDef = try c.decodeIfPresent(String.self, forKey: .goalDef)
    emoji = (try c.decodeIfPresent(String.self, forKey: .emoji)).flatMap(
      CategoryIdentity.normalizeEmoji)
    colorHex = CategoryIdentity.normalizeHex(
      try c.decodeIfPresent(String.self, forKey: .colorHex))
  }
}

public struct BudgetTransaction: Codable, Equatable, Identifiable {
  public let id: UUID
  public var date: Date
  public var payee: String
  public var categoryID: UUID?
  /// Outflow in minor units (cents). Positive = money spent.
  ///
  /// Uncategorized transactions (`categoryID == nil`) never land on a
  /// category's `spent`; include them via
  /// `EnvelopeMath.totalSpentIncludingUnassigned`. `BudgetStore.addTransaction`
  /// ignores negative amounts (UI validates separately).
  public var amountCents: Int
  public var note: String
  /// Optional check number (plan 01). Free text, trimmed, max 32 chars —
  /// never coerced to a number so leading zeros survive. `nil` = not a check.
  /// Normalization runs in `didSet`, so every mutation path (store edits,
  /// sync merges, tests) funnels through `normalizeCheckNumber`; `init` and
  /// `init(from:)` normalize explicitly (observers don't fire in inits).
  public var checkNumber: String? {
    didSet { checkNumber = Self.normalizeCheckNumber(checkNumber) }
  }
  /// Cleared lifecycle (plan 02): `false` = pending confirmation against the
  /// statement, `true` = cleared. Display + reconcile state only — never
  /// moves any budget total. New transactions default `false`; pre-02
  /// snapshots decode missing keys as `true` (never rewrite history).
  /// Opening-balance markers are the exception: the starting balance is the
  /// baseline, never awaiting statement confirmation, so they are always
  /// cleared — normalization in `didSet` plus both inits (observers don't
  /// fire in inits), mirroring `checkNumber`. Legacy snapshots that
  /// persisted a pending opening marker heal on decode.
  public var cleared: Bool {
    didSet {
      if isOpeningBalance && !cleared { cleared = true }
    }
  }
  /// Trash bin state (plan 02): `nil` = alive, set = in trash (restorable).
  /// Emptying the trash removes the row and records a tombstone; a tombstone
  /// is NOT display state — it only suppresses older-or-equal live versions.
  public var deletedAt: Date?
  /// Canonical payee link (plan 03): `nil` = unresolved legacy row (the
  /// `payee` display string still renders). New/edited rows always resolve
  /// to a `Payee.id`; the id rides the transaction envelope nil-safe so old
  /// clients keep showing `payee`.
  public var payeeID: UUID?
  /// Raw entered/imported text before canonicalization (plan 03). Tracks the
  /// latest entered/imported text for audit. Resolution reads the CURRENT
  /// display text (`payee`, falling back to this when blank); re-resolution
  /// refreshes this to the new raw text, so it names the latest entry text,
  /// not necessarily the very first one.
  public var importedName: String?
  /// Optional account link (plan 04): `nil` = unassigned (legacy, or the
  /// sheet's explicit "No account"). The entry UI defaults new rows via
  /// `defaultAccountID()` (last-used open account); the store never
  /// backfills, so explicit nils survive.
  public var accountID: UUID?
  /// Transfer link (plan 04 close flow; generalized in plan 08): mutual
  /// pointers — each leg's `transferID` is its partner's transaction id.
  /// `nil` = ordinary transaction.
  public var transferID: UUID?
  /// Counterparty account of a transfer leg (plan 04/08). The two legs live
  /// in distinct accounts with equal-magnitude opposite-sign amounts.
  public var transferAccountID: UUID?
  /// Starting-balance marker (plan 04): the creation opening entry. Excluded
  /// from spend totals and balance deltas (the starting balance itself is the
  /// baseline); ordinary history/search still see it. Always cleared (see
  /// `cleared`): flipping this on heals a pending row via `didSet`.
  public var isOpeningBalance: Bool {
    didSet {
      if isOpeningBalance && !cleared { cleared = true }
    }
  }
  /// Split children (plan 08): `nil`/empty = unsplit. Children carry their
  /// own category + amount (+ optional note); the parent amount always
  /// equals Σ children (store-enforced), the parent category is forced nil
  /// when split, and at most 20 children ride one parent. Children are
  /// embedded (not separate transactions), so one transaction envelope
  /// carries the whole split atomically — a partial page apply can never
  /// leave a half-split visible. Spent fans out per child category.
  public var splits: [TransactionSplit]?
  /// Last local mutation time. Set at construction for adds, bumped by
  /// `BudgetStore` on every local edit; remote apply resolves same-id races
  /// last-writer-wins on this clock (ties keep the stored row, so
  /// re-delivery is a no-op).
  public var updatedAt: Date

  public init(
    id: UUID = UUID(), date: Date = Date(), payee: String, categoryID: UUID? = nil,
    amountCents: Int, note: String = "", checkNumber: String? = nil,
    cleared: Bool = false, deletedAt: Date? = nil,
    payeeID: UUID? = nil, importedName: String? = nil,
    accountID: UUID? = nil, transferID: UUID? = nil, transferAccountID: UUID? = nil,
    isOpeningBalance: Bool = false, splits: [TransactionSplit]? = nil,
    updatedAt: Date = Date()
  ) {
    self.id = id
    self.date = date
    self.payee = payee
    self.categoryID = categoryID
    self.amountCents = amountCents
    self.note = note
    self.checkNumber = Self.normalizeCheckNumber(checkNumber)
    // Opening markers are born cleared (see `cleared`): the baseline is
    // never pending confirmation, whatever the caller passed.
    self.cleared = cleared || isOpeningBalance
    self.deletedAt = deletedAt
    self.payeeID = payeeID
    self.importedName = importedName?.trimmingCharacters(in: .whitespacesAndNewlines)
    self.accountID = accountID
    self.transferID = transferID
    self.transferAccountID = transferAccountID
    self.isOpeningBalance = isOpeningBalance
    self.splits = splits
    self.updatedAt = updatedAt
  }

  private enum CodingKeys: String, CodingKey {
    case id, date, payee, categoryID, amountCents, note, checkNumber, cleared,
      deletedAt, payeeID, importedName, accountID, transferID, transferAccountID,
      isOpeningBalance, splits, updatedAt
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(UUID.self, forKey: .id)
    date = try c.decode(Date.self, forKey: .date)
    payee = try c.decode(String.self, forKey: .payee)
    categoryID = try c.decodeIfPresent(UUID.self, forKey: .categoryID)
    amountCents = try c.decode(Int.self, forKey: .amountCents)
    note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
    // Missing key (pre-01 snapshots) decodes as nil — no migration, no
    // envelope version bump. Unknown keys are ignored by construction.
    checkNumber = Self.normalizeCheckNumber(
      try c.decodeIfPresent(String.self, forKey: .checkNumber))
    // Missing key (pre-02 snapshots) decodes as cleared — those transactions
    // were never pending-tracked, so history is not rewritten.
    cleared = try c.decodeIfPresent(Bool.self, forKey: .cleared) ?? true
    deletedAt = try c.decodeIfPresent(Date.self, forKey: .deletedAt)
    // Pre-03 snapshots carry no canonical link — nil keeps the `payee`
    // display string rendering; the store synthesizes rows on load.
    payeeID = try c.decodeIfPresent(UUID.self, forKey: .payeeID)
    importedName = try c.decodeIfPresent(String.self, forKey: .importedName)
    // Pre-04 snapshots carry no account link (nil = unassigned), no transfer
    // legs, and no opening markers — all decode to the ordinary-transaction
    // defaults.
    accountID = try c.decodeIfPresent(UUID.self, forKey: .accountID)
    transferID = try c.decodeIfPresent(UUID.self, forKey: .transferID)
    transferAccountID = try c.decodeIfPresent(UUID.self, forKey: .transferAccountID)
    isOpeningBalance = try c.decodeIfPresent(Bool.self, forKey: .isOpeningBalance) ?? false
    // Pre-08 snapshots carry no splits — nil/empty decodes as unsplit.
    splits = try c.decodeIfPresent([TransactionSplit].self, forKey: .splits)
    // Pre-updatedAt snapshots sort as oldest, so any real edit wins LWW.
    updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .distantPast
    // Opening-balance markers are always cleared (see `cleared`): legacy
    // snapshots persisted them pending behind the default-false add path.
    // `updatedAt` is untouched, so LWW ties still keep the stored row.
    if isOpeningBalance { cleared = true }
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(date, forKey: .date)
    try c.encode(payee, forKey: .payee)
    try c.encodeIfPresent(categoryID, forKey: .categoryID)
    try c.encode(amountCents, forKey: .amountCents)
    try c.encode(note, forKey: .note)
    try c.encodeIfPresent(checkNumber, forKey: .checkNumber)
    try c.encode(cleared, forKey: .cleared)
    try c.encodeIfPresent(deletedAt, forKey: .deletedAt)
    try c.encodeIfPresent(payeeID, forKey: .payeeID)
    try c.encodeIfPresent(importedName, forKey: .importedName)
    try c.encodeIfPresent(accountID, forKey: .accountID)
    try c.encodeIfPresent(transferID, forKey: .transferID)
    try c.encodeIfPresent(transferAccountID, forKey: .transferAccountID)
    try c.encode(isOpeningBalance, forKey: .isOpeningBalance)
    try c.encodeIfPresent(splits, forKey: .splits)
    try c.encode(updatedAt, forKey: .updatedAt)
  }

  /// Normalize a raw check-number string: trim, empty → nil, cap 32 chars,
  /// then trim again (a cap landing mid-whitespace must not keep trailing
  /// spaces). Leading zeros are preserved (never numeric).
  public static func normalizeCheckNumber(_ raw: String?) -> String? {
    guard
      let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
      !trimmed.isEmpty
    else { return nil }
    let capped = String(trimmed.prefix(32)).trimmingCharacters(in: .whitespacesAndNewlines)
    return capped.isEmpty ? nil : capped
  }

  /// Alive = not in trash. Trash is display/retention state only.
  public var isAlive: Bool { deletedAt == nil }
  /// Pending = alive but not yet confirmed against the statement.
  public var isPending: Bool { deletedAt == nil && !cleared }

  /// List search (plan 01 §2): payee and notes match case-insensitive
  /// substring; check numbers match EXACT (after trim), so a query for
  /// "123" never hits check "000123". Empty query matches everything.
  public func matchesSearch(_ query: String) -> Bool {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !q.isEmpty else { return true }
    if payee.localizedCaseInsensitiveContains(q) { return true }
    if !note.isEmpty, note.localizedCaseInsensitiveContains(q) { return true }
    if let check = checkNumber, check == q { return true }
    return false
  }

  /// Split parent: carries children whose amounts sum to this row's amount.
  public var isSplit: Bool { !(splits ?? []).isEmpty }
}

/// Split child (plan 08): one budget line inside a split parent. Children
/// are embedded in the parent row (not separate transactions): they carry
/// their own category + amount + note, and Σ children == parent amount
/// (store-enforced, cap 20). Spent fans out per child category; children
/// with `nil` category count as unassigned spend.
public struct TransactionSplit: Codable, Equatable, Identifiable {
  public let id: UUID
  public var categoryID: UUID?
  /// Cents, non-negative (store-enforced). Signedness lives on the parent.
  public var amountCents: Int
  public var note: String

  public init(
    id: UUID = UUID(), categoryID: UUID? = nil, amountCents: Int, note: String = ""
  ) {
    self.id = id
    self.categoryID = categoryID
    self.amountCents = amountCents
    self.note = note
  }
}

/// Canonical payees (plan 03): merchants/sources promoted from a raw string
/// to an entity. Transactions reference by id with a cached display string
/// for offline-safe, back-compat rendering; the raw entry text is kept for
/// audit. Income sources use the same list.
public enum AliasMatch: String, Codable {
  case exact
  case contains
}

/// Planned income line items (plan 05): expected paychecks. One row names
/// an expected amount (and optional date) against a category in the income
/// group; actuals are ordinary month transactions in that category, so
/// `received`/`remaining` derive without new transaction machinery.
///
/// Sync: month-scoped `income-expectation` envelopes, LWW on `updatedAt`,
/// soft delete rides in-row (`tombstone`). Legacy scalar months synthesize
/// exactly one canonical row (deterministic id per month) so math is
/// unchanged and offline devices converge without traffic.
public struct IncomeExpectation: Codable, Equatable, Identifiable {
  public let id: UUID
  /// Category in the income group whose transactions count as received.
  public var incomeCategoryID: UUID
  /// Owning month ("2026-12"). Rows never move months; off-month payloads
  /// defer through the engine's queue like transactions.
  public var monthKey: String
  /// Display name ("paycheck"). Trimmed, non-blank (store validates).
  public var name: String
  /// Cents expected this month. Positive (store validates).
  public var expectedAmount: Int
  /// Expected pay date; `nil` = any time this month.
  public var expectedDate: Date?
  /// Forward link to the schedule this was created from (plan 05 §6 locks
  /// the link; schedule-driven auto-post is a follow-up — no schedule
  /// machinery exists yet, so nothing reads this today).
  public var scheduleID: UUID?
  /// Set aside for next month (mirrors upstream `buffered`): excluded from this
  /// month's derived income, surfaced via `heldForNextMonthTotal` for the
  /// next month's pickup (cross-month carry is plan 10's lane).
  public var heldForNextMonth: Bool
  /// Paycheck grouping (plan 01 §3): multiple expectation rows that arrive
  /// as one physical paycheck share a grouping id so the timeline renders
  /// one card. `nil` = standalone check. Preserved across edits; never
  /// moves months (rows never move months).
  public var paycheckGroupingID: UUID?
  /// Soft delete. Rows persist (tombstoned) so deletes converge and
  /// migration never re-synthesizes a deleted canonical row.
  public var tombstone: Bool
  /// LWW clock. Synthesized rows stamp `.distantPast` so any real edit wins.
  public var updatedAt: Date
  public init(
    id: UUID = UUID(), incomeCategoryID: UUID, monthKey: String, name: String,
    expectedAmount: Int, expectedDate: Date? = nil, scheduleID: UUID? = nil,
    paycheckGroupingID: UUID? = nil,
    heldForNextMonth: Bool = false, tombstone: Bool = false,
    updatedAt: Date = Date()
  ) {
    self.id = id
    self.incomeCategoryID = incomeCategoryID
    self.monthKey = monthKey
    self.name = name
    self.expectedAmount = expectedAmount
    self.expectedDate = expectedDate
    self.scheduleID = scheduleID
    self.paycheckGroupingID = paycheckGroupingID
    self.heldForNextMonth = heldForNextMonth
    self.tombstone = tombstone
    self.updatedAt = updatedAt
  }

  private enum CodingKeys: String, CodingKey {
    case id, incomeCategoryID, monthKey, name, expectedAmount, expectedDate,
      scheduleID, paycheckGroupingID, heldForNextMonth, tombstone, updatedAt
  }

  /// Tolerant decoder (plan 01 §3): pre-grouping snapshots (missing key)
  /// decode as standalone (`nil`) — no migration, no envelope bump.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(UUID.self, forKey: .id)
    incomeCategoryID = try c.decode(UUID.self, forKey: .incomeCategoryID)
    monthKey = try c.decode(String.self, forKey: .monthKey)
    name = try c.decode(String.self, forKey: .name)
    expectedAmount = try c.decode(Int.self, forKey: .expectedAmount)
    expectedDate = try c.decodeIfPresent(Date.self, forKey: .expectedDate)
    scheduleID = try c.decodeIfPresent(UUID.self, forKey: .scheduleID)
    paycheckGroupingID = try c.decodeIfPresent(UUID.self, forKey: .paycheckGroupingID)
    heldForNextMonth = try c.decodeIfPresent(Bool.self, forKey: .heldForNextMonth) ?? false
    tombstone = try c.decodeIfPresent(Bool.self, forKey: .tombstone) ?? false
    updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .distantPast
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(incomeCategoryID, forKey: .incomeCategoryID)
    try c.encode(monthKey, forKey: .monthKey)
    try c.encode(name, forKey: .name)
    try c.encode(expectedAmount, forKey: .expectedAmount)
    try c.encodeIfPresent(expectedDate, forKey: .expectedDate)
    try c.encodeIfPresent(scheduleID, forKey: .scheduleID)
    try c.encodeIfPresent(paycheckGroupingID, forKey: .paycheckGroupingID)
    try c.encode(heldForNextMonth, forKey: .heldForNextMonth)
    try c.encode(tombstone, forKey: .tombstone)
    try c.encode(updatedAt, forKey: .updatedAt)
  }

  public var isAlive: Bool { !tombstone }
}

public struct Payee: Codable, Equatable, Identifiable {
  public let id: UUID
  /// Canonical display name (first-seen spelling for synthesized rows).
  public var name: String
  public var favorite: Bool
  /// Auto-fill on entry: picked payees preset the transaction category
  /// when the sheet has none selected.
  public var defaultCategoryID: UUID?
  /// Merged/deleted. History stays intact (transactions keep their
  /// reassigned ids); restoring un-tombstones for undo.
  public var tombstone: Bool
  /// Merge forwarding (plan 03 §3, same idea as upstream `payee_mapping` but
  /// as data): when this row was merged away, the winner's id. Lets rows in
  /// OTHER month files — which this store never rewrites — resolve through
  /// the shared ledger to the live winner. `nil` for live and plain-deleted
  /// rows; cleared on restore.
  public var mergedInto: UUID?
  /// LWW clock. Synthesized rows stamp `.distantPast` so any real edit wins.
  public var updatedAt: Date

  public init(
    id: UUID = UUID(), name: String, favorite: Bool = false,
    defaultCategoryID: UUID? = nil, tombstone: Bool = false,
    mergedInto: UUID? = nil, updatedAt: Date = Date()
  ) {
    self.id = id
    self.name = name
    self.favorite = favorite
    self.defaultCategoryID = defaultCategoryID
    self.tombstone = tombstone
    self.mergedInto = mergedInto
    self.updatedAt = updatedAt
  }

  public var isAlive: Bool { !tombstone }

  // Explicit Codable so pre-`mergedInto` ledgers (missing key) still decode
  // instead of failing the whole file load.
  private enum CodingKeys: String, CodingKey {
    case id, name, favorite, defaultCategoryID, tombstone, mergedInto, updatedAt
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(UUID.self, forKey: .id)
    name = try c.decode(String.self, forKey: .name)
    favorite = try c.decodeIfPresent(Bool.self, forKey: .favorite) ?? false
    defaultCategoryID = try c.decodeIfPresent(UUID.self, forKey: .defaultCategoryID)
    tombstone = try c.decodeIfPresent(Bool.self, forKey: .tombstone) ?? false
    mergedInto = try c.decodeIfPresent(UUID.self, forKey: .mergedInto)
    updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .distantPast
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(name, forKey: .name)
    try c.encode(favorite, forKey: .favorite)
    try c.encodeIfPresent(defaultCategoryID, forKey: .defaultCategoryID)
    try c.encode(tombstone, forKey: .tombstone)
    try c.encodeIfPresent(mergedInto, forKey: .mergedInto)
    try c.encode(updatedAt, forKey: .updatedAt)
  }
}

public struct PayeeAlias: Codable, Equatable, Identifiable {
  public let id: UUID
  /// Canonical target (same forwarding idea as upstream `payee_mapping`,
  /// but as data, not a separate table — repoints are idempotent).
  public var payeeID: UUID
  /// Raw text or substring that resolves to the target.
  public var pattern: String
  public var match: AliasMatch
  /// Evaluation order for `contains` rules (exact always wins first).
  public var position: Int
  /// LWW clock. Synthesized rows stamp `.distantPast`.
  public var updatedAt: Date
  public var tombstone: Bool

  public init(
    id: UUID = UUID(), payeeID: UUID, pattern: String,
    match: AliasMatch = .exact, position: Int = 0,
    updatedAt: Date = Date(), tombstone: Bool = false
  ) {
    self.id = id
    self.payeeID = payeeID
    self.pattern = pattern
    self.match = match
    self.position = position
    self.updatedAt = updatedAt
    self.tombstone = tombstone
  }

  public var isAlive: Bool { !tombstone }
}

/// Manual accounts (plan 04): validated kind/subtype taxonomy, institution
/// name distinct from the nickname, starting balance, close/reopen and
/// delete semantics. Synced (bank-connected) accounts reuse this entity
/// later; every manual row carries its manual nature by construction.
public enum AccountKind: String, Codable, CaseIterable {
  case banking, cash
  /// Credit card (plan 04 §2): swipes are debt, not cash outflows — AoM
  /// excludes spend on these accounts while card *payments* (transfer legs
  /// from cash) still count. Never use `offBudget` as a card proxy: savings
  /// can be off-budget without being cards, and cards can be on-budget.
  case creditCard
}

public enum BankingSubtype: String, Codable, CaseIterable {
  case checking, savings, moneyMarket, other
}

public struct Account: Codable, Equatable, Identifiable {
  public let id: UUID
  public var kind: AccountKind
  /// Validated: banking always carries a subtype (`.other` when unspecified);
  /// cash and credit cards are always `nil`.
  public var subtype: BankingSubtype?
  /// The bank; `""` when not applicable (cash hides the field).
  public var institutionName: String
  /// Display name. Renames edit this only; `institutionName` is immutable.
  public var nickname: String
  /// Cents at creation. Materializes as an opening entry (an
  /// `isOpeningBalance` transaction) so history and math see one ledger.
  public var startingBalance: Int
  /// Mirrors upstream off-budget semantics (groups/off-budget filtering is
  /// plan 04 §4.4 follow-up).
  public var offBudget: Bool
  /// `nil` = open; set = closed (reopenable by clearing the date).
  public var closedAt: Date?
  /// Explicit destructive delete (separate from close). History rows keep
  /// their `accountID`; balance queries return `nil` for tombstoned rows.
  public var tombstone: Bool
  /// LWW clock for the blind `account` envelope.
  public var updatedAt: Date

  public init(
    id: UUID = UUID(), kind: AccountKind, subtype: BankingSubtype? = nil,
    institutionName: String = "", nickname: String, startingBalance: Int = 0,
    offBudget: Bool = false, closedAt: Date? = nil, tombstone: Bool = false,
    updatedAt: Date = Date()
  ) {
    self.id = id
    self.kind = kind
    // Validated taxonomy at the model boundary: banking always has a
    // subtype, cash and credit cards never do (cards pair an issuer with a
    // nickname instead), cash hides the institution field.
    switch kind {
    case .banking:
      self.subtype = subtype ?? .other
      self.institutionName = institutionName
    case .cash:
      self.subtype = nil
      self.institutionName = ""
    case .creditCard:
      self.subtype = nil
      self.institutionName = institutionName
    }
    self.nickname = nickname
    self.startingBalance = startingBalance
    self.offBudget = offBudget
    self.closedAt = closedAt
    self.tombstone = tombstone
    self.updatedAt = updatedAt
  }

  public var isOpen: Bool { closedAt == nil && !tombstone }
  public var isAlive: Bool { !tombstone }

  private enum CodingKeys: String, CodingKey {
    case id, kind, subtype, institutionName, nickname, startingBalance,
      offBudget, closedAt, tombstone, updatedAt
  }

  /// Validating decoder (cubic PR #11): the synthesized `Decodable` would
  /// assign `kind`/`subtype`/`institutionName` directly, letting ledger loads
  /// and remote applies persist invalid combinations (cash with a subtype,
  /// banking with none). Routing through the memberwise `init` re-applies
  /// the taxonomy normalization, so every `Account` in memory is valid no
  /// matter which path materialized it. `encode` stays synthesized.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      id: try c.decode(UUID.self, forKey: .id),
      kind: try c.decode(AccountKind.self, forKey: .kind),
      subtype: try c.decodeIfPresent(BankingSubtype.self, forKey: .subtype),
      institutionName: try c.decodeIfPresent(String.self, forKey: .institutionName) ?? "",
      nickname: try c.decode(String.self, forKey: .nickname),
      startingBalance: try c.decodeIfPresent(Int.self, forKey: .startingBalance) ?? 0,
      offBudget: try c.decodeIfPresent(Bool.self, forKey: .offBudget) ?? false,
      closedAt: try c.decodeIfPresent(Date.self, forKey: .closedAt),
      tombstone: try c.decodeIfPresent(Bool.self, forKey: .tombstone) ?? false,
      updatedAt: try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .distantPast)
  }
}

/// Fund attributes on a budget item (plan 06 Part A): savings with a target
/// and rollover. One row per category (`id` = `BudgetCategory.id`, 1:1);
/// absence means ordinary envelope (`isFund = false`).
///
/// `Current Balance` is derived (category leftover incl. rollover), never
/// stored — `Goal Amount` is the only new money value (soft progress
/// display; envelope math stays authoritative). Making an item a fund forces
/// the category's carryover marker on (leftover carries month-to-month);
/// unmaking keeps history (goal/due/favorite preserved) and hides the
/// row from Place funds.
///
/// Sync: month-scoped `fund` envelopes, LWW on `updatedAt`, soft delete
/// rides in-row. Month-local like expectations (categories live in the month
/// file; cross-month fund carry is plan 10's lane).
///
/// Plan 01 targets: `cadence`/`behavior`/`targetDate`/`weeklyAmount` turn the
/// soft goal into a monthly funding need (`TargetMath.need`). All four are
/// optional with tolerant decode — pre-01 rows (missing keys, or an unknown
/// cadence/behavior string from a newer client) read as the legacy monthly
/// top-up (`refillUpTo`/`monthly`), so old snapshots never fail to load.
public struct FundState: Codable, Equatable, Identifiable {
  public let id: UUID
  public var isFund: Bool
  /// Cents; `nil` = no target.
  public var targetAmount: Int?
  public var dueDate: Date?
  public var isFavorite: Bool
  public var tombstone: Bool
  /// Target cadence (plan 01); `nil` = legacy monthly.
  public var cadence: TargetCadence?
  /// Target behavior (plan 01); `nil` = legacy top-up (`refillUpTo`).
  public var behavior: TargetBehavior?
  /// True-expense due date (plan 01 §4); `nil` falls back to `dueDate`.
  public var targetDate: Date?
  /// Cents per week/period for `weekly`/`custom` cadences (plan 01);
  /// `nil` falls back to `targetAmount`.
  public var weeklyAmount: Int?
  /// LWW clock. Bumped on every local mutation.
  public var updatedAt: Date

  public init(
    id: UUID, isFund: Bool = false, targetAmount: Int? = nil,
    dueDate: Date? = nil, isFavorite: Bool = false, tombstone: Bool = false,
    cadence: TargetCadence? = nil, behavior: TargetBehavior? = nil,
    targetDate: Date? = nil, weeklyAmount: Int? = nil,
    updatedAt: Date = Date()
  ) {
    self.id = id
    self.isFund = isFund
    self.targetAmount = targetAmount
    self.dueDate = dueDate
    self.isFavorite = isFavorite
    self.tombstone = tombstone
    self.cadence = cadence
    self.behavior = behavior
    self.targetDate = targetDate
    self.weeklyAmount = weeklyAmount
    self.updatedAt = updatedAt
  }

  private enum CodingKeys: String, CodingKey {
    case id, isFund, targetAmount, dueDate, isFavorite, tombstone,
      cadence, behavior, targetDate, weeklyAmount, updatedAt
  }

  /// Tolerant decoder: pre-01 snapshots (missing keys) decode as legacy
  /// monthly top-ups, and unknown cadence/behavior strings (newer client)
  /// fall back instead of failing the whole month file load.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(UUID.self, forKey: .id)
    isFund = try c.decodeIfPresent(Bool.self, forKey: .isFund) ?? false
    targetAmount = try c.decodeIfPresent(Int.self, forKey: .targetAmount)
    dueDate = try c.decodeIfPresent(Date.self, forKey: .dueDate)
    isFavorite = try c.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
    tombstone = try c.decodeIfPresent(Bool.self, forKey: .tombstone) ?? false
    cadence = try? c.decodeIfPresent(TargetCadence.self, forKey: .cadence)
    behavior = try? c.decodeIfPresent(TargetBehavior.self, forKey: .behavior)
    // Type-mismatched dates/amounts (newer schema) fall back to nil — like
    // cadence/behavior above — so one bad value never fails the month load.
    targetDate = (try? c.decodeIfPresent(Date.self, forKey: .targetDate)) ?? nil
    weeklyAmount = (try? c.decodeIfPresent(Int.self, forKey: .weeklyAmount)) ?? nil
    updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .distantPast
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(isFund, forKey: .isFund)
    try c.encodeIfPresent(targetAmount, forKey: .targetAmount)
    try c.encodeIfPresent(dueDate, forKey: .dueDate)
    try c.encode(isFavorite, forKey: .isFavorite)
    try c.encode(tombstone, forKey: .tombstone)
    try c.encodeIfPresent(cadence, forKey: .cadence)
    try c.encodeIfPresent(behavior, forKey: .behavior)
    try c.encodeIfPresent(targetDate, forKey: .targetDate)
    try c.encodeIfPresent(weeklyAmount, forKey: .weeklyAmount)
    try c.encode(updatedAt, forKey: .updatedAt)
  }

  /// Counts for the balancer/worklist: flagged and not deleted.
  public var isAlive: Bool { isFund && !tombstone }

  /// Effective due date: explicit true-expense date wins, legacy `dueDate`
  /// fills in.
  public var effectiveDueDate: Date? { targetDate ?? dueDate }
}

/// Target cadence (plan 01 §1): how often the target amount refills.
/// String-coded (`custom` as `"custom:<days>"`); unknown strings decode as
/// `monthly` so a newer client's cadence never breaks an older load.
public enum TargetCadence: Codable, Equatable {
  case weekly
  case monthly
  case yearly
  case custom(days: Int)

  public init(from decoder: Decoder) throws {
    let c = try decoder.singleValueContainer()
    let raw = (try? c.decode(String.self)) ?? "monthly"
    switch raw {
    case "weekly": self = .weekly
    case "monthly": self = .monthly
    case "yearly": self = .yearly
    default:
      if raw.hasPrefix("custom:"),
        let days = Int(raw.dropFirst("custom:".count)), days > 0
      {
        self = .custom(days: days)
      } else {
        self = .monthly
      }
    }
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.singleValueContainer()
    switch self {
    case .weekly: try c.encode("weekly")
    case .monthly: try c.encode("monthly")
    case .yearly: try c.encode("yearly")
    case .custom(let days): try c.encode("custom:\(days)")
    }
  }
}

/// Target behavior (plan 01 §1): what the monthly need means.
/// Unknown strings decode as `refillUpTo` (legacy top-up).
public enum TargetBehavior: String, Codable {
  /// Top up toward the cap: `need = max(0, target − carryIn − funded)`.
  case refillUpTo
  /// Stack another full amount: `need = max(0, target − funded)` (carry
  /// ignored — the emergency-fund lane).
  case setAsideAnother
  /// True expense by date: `need = ceil((total − saved) / monthsLeft)`.
  case byDate

  public init(from decoder: Decoder) throws {
    let c = try decoder.singleValueContainer()
    let raw = (try? c.decode(String.self)) ?? ""
    self = TargetBehavior(rawValue: raw) ?? .refillUpTo
  }
}

/// Monthly funding need for one target (plan 01 §1): `needThisMonth` is the
/// gross monthly goal, `funded` what already counts toward it, `behind` the
/// remaining new money (`max(0, needThisMonth − funded)`).
public struct TargetNeed: Codable, Equatable {
  public var categoryID: UUID
  public var needThisMonth: Int
  public var funded: Int
  /// Remaining new money needed: `max(0, needThisMonth − funded)`.
  public var behind: Int { max(0, needThisMonth - funded) }
  public var dueLabel: String
  /// 3 = due within a week (fund first), 2 = behind, 0 = fully funded.
  public var priority: Int
  public var dueWithinWeek: Bool
  public var dueDate: Date?

  public init(
    categoryID: UUID, needThisMonth: Int, funded: Int = 0,
    dueLabel: String = "", priority: Int = 0,
    dueWithinWeek: Bool = false, dueDate: Date? = nil
  ) {
    self.categoryID = categoryID
    self.needThisMonth = needThisMonth
    self.funded = funded
    self.dueLabel = dueLabel
    self.priority = priority
    self.dueWithinWeek = dueWithinWeek
    self.dueDate = dueDate
  }
}

/// Pure target-need math (plan 01 §1, §4). No I/O, no dependencies.
public enum TargetMath {
  /// Monthly need for one fund row.
  ///
  /// - `carryIn`: leftover carried into the month (counts toward
  ///   `refillUpTo` caps only).
  /// - `fundedThisMonth`: already assigned this month.
  /// - `savedSoFar`: total saved toward a `byDate` total (defaults to
  ///   `carryIn + fundedThisMonth`); the month-start base subtracts this
  ///   month's funding back out so a fully-funded month reads `behind == 0`.
  ///
  /// `byDate` is envelope-aware, not spend-blind: the pace reads the current
  /// envelope (`savedSoFar`, i.e. what is actually in it), so mid-month
  /// spending lowers savings and raises the share — but there is no
  /// spend-rate projection, saving is assumed linear from here to `due`.
  ///
  /// A dateless `byDate` (`targetDate == nil`) funds the full remaining now
  /// (`monthsLeft` clamps to 1): without a date there is nothing to pace
  /// against, so the whole outstanding total is due this month by
  /// construction.
  public static func need(
    for state: FundState, categoryID: UUID,
    carryIn: Int = 0, fundedThisMonth: Int = 0, savedSoFar: Int? = nil,
    now: Date = Date(), calendar: Calendar = .current
  ) -> TargetNeed {
    let target = max(0, state.targetAmount ?? 0)
    let behavior = state.behavior ?? .refillUpTo
    let cadence = state.cadence ?? .monthly
    let due = state.effectiveDueDate
    let saved = max(0, savedSoFar ?? (carryIn + fundedThisMonth))

    let gross: Int
    switch (behavior, cadence) {
    case (.byDate, _):
      // Monthly pace toward the dated total: base is month-start savings
      // (this month's funding excluded), monthsLeft counts the current
      // month through the due month, floor 1 (past due = all now).
      let base = max(0, saved - max(0, fundedThisMonth))
      let monthsLeft = max(1, monthsBetween(now: now, due: due, calendar: calendar))
      let remaining = max(0, target - base)
      gross = ceilDiv(remaining, monthsLeft)
    case (_, .weekly):
      // No explicit per-week amount: spread the target across the weeks
      // left (gross ≈ target) instead of demanding the full target weekly.
      let weeks = weeksLeftInMonth(now: now, calendar: calendar)
      let perWeek = max(0, state.weeklyAmount ?? ceilDiv(target, weeks))
      gross = perWeek * weeks
    case (_, .custom(let days)):
      // Periods from the real month length (a 14-day period is 3 slices in
      // a 31-day month, 2 in February); degenerate days <= 0 clamps to a
      // single period, and a missing per-period amount spreads the target
      // across the periods (gross ≈ target).
      let daysInMonth = calendar.range(of: .day, in: .month, for: now)?.count ?? 30
      let safeDays = max(1, days)
      let periods = days <= 0 ? 1 : max(1, Int(ceil(Double(daysInMonth) / Double(safeDays))))
      let perPeriod = max(0, state.weeklyAmount ?? ceilDiv(target, periods))
      gross = perPeriod * periods
    case (_, .yearly):
      gross = ceilDiv(target, 12)
    case (_, .monthly):
      gross = target
    }

    let funded: Int
    switch behavior {
    case .refillUpTo:
      funded = max(0, carryIn) + max(0, fundedThisMonth)
    case .setAsideAnother, .byDate:
      funded = max(0, fundedThisMonth)
    }

    let withinWeek = isDueWithinWeek(due, now: now, calendar: calendar)
    let behind = max(0, gross - funded)
    // Funding urgency only: a fully-funded due-week target drops to 0
    // (nothing to claim), an underfunded one to 3, any other gap to 2.
    let priority = withinWeek && behind > 0 ? 3 : (behind > 0 ? 2 : 0)
    return TargetNeed(
      categoryID: categoryID, needThisMonth: gross, funded: funded,
      dueLabel: dueLabel(for: due, now: now, calendar: calendar),
      priority: priority, dueWithinWeek: withinWeek, dueDate: due)
  }

  /// True-expense autopilot presets (plan 01 §4): one-tap fund rows.
  /// `$50 up to $300` — monthly top-up toward the cap.
  public static func upToPreset(id: UUID, cap: Int) -> FundState {
    FundState(
      id: id, isFund: true, targetAmount: max(0, cap),
      cadence: .monthly, behavior: .refillUpTo, updatedAt: Date())
  }

  /// `$10 every 2 weeks` — a fixed amount on a 14-day period.
  public static func biweeklyPreset(id: UUID, amount: Int) -> FundState {
    FundState(
      id: id, isFund: true, targetAmount: max(0, amount),
      cadence: .custom(days: 14), behavior: .setAsideAnother,
      weeklyAmount: max(0, amount), updatedAt: Date())
  }

  /// `Average of the last 3 months` — stack the rolling average monthly.
  public static func averagePreset(id: UUID, lastThreeMonthsSpent: [Int]) -> FundState {
    let avg = lastThreeMonthsSpent.isEmpty
      ? 0 : Int(round(Double(lastThreeMonthsSpent.reduce(0, +)) / Double(lastThreeMonthsSpent.count)))
    return FundState(
      id: id, isFund: true, targetAmount: max(0, avg),
      cadence: .monthly, behavior: .setAsideAnother, updatedAt: Date())
  }

  // MARK: - Calendar helpers

  /// Whole 7-day weeks left in the month including the current week slice:
  /// `ceil(daysLeft / 7)`, floor 1.
  public static func weeksLeftInMonth(now: Date, calendar: Calendar) -> Int {
    let day = calendar.component(.day, from: now)
    let daysInMonth = calendar.range(of: .day, in: .month, for: now)?.count ?? 30
    let daysLeft = max(1, daysInMonth - day + 1)
    return max(1, Int(ceil(Double(daysLeft) / 7.0)))
  }

  /// Months from `now`'s month through `due`'s month inclusive (`nil` due =
  /// 1 — fund it now); past-due clamps to 1.
  public static func monthsBetween(now: Date, due: Date?, calendar: Calendar) -> Int {
    guard let due else { return 1 }
    let from = calendar.dateComponents([.year, .month], from: now)
    let to = calendar.dateComponents([.year, .month], from: due)
    guard let y1 = from.year, let m1 = from.month, let y2 = to.year, let m2 = to.month
    else { return 1 }
    return max(1, (y2 - y1) * 12 + (m2 - m1) + 1)
  }

  static func isDueWithinWeek(_ due: Date?, now: Date, calendar: Calendar) -> Bool {
    guard let due else { return false }
    let startOfToday = calendar.startOfDay(for: now)
    // Start of day+8 = end of the 7th day out; overdue counts (urgent).
    let horizon = calendar.date(byAdding: .day, value: 8, to: startOfToday)!
    return due < horizon
  }

  /// User-facing due chip: `overdue`, `due today`, `due tomorrow`,
  /// `in Nd`, `due Jun 1`, or `""` when dateless.
  private static let dueDateFormatter: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "MMM d"
    return f
  }()

  public static func dueLabel(for due: Date?, now: Date, calendar: Calendar) -> String {
    guard let due else { return "" }
    let startOfToday = calendar.startOfDay(for: now)
    let startOfDue = calendar.startOfDay(for: due)
    let days = calendar.dateComponents([.day], from: startOfToday, to: startOfDue).day ?? 0
    if days < 0 { return "overdue" }
    if days == 0 { return "due today" }
    if days == 1 { return "due tomorrow" }
    if days <= 7 { return "in \(days)d" }
    return "due \(dueDateFormatter.string(from: due))"
  }

  static func ceilDiv(_ a: Int, _ b: Int) -> Int {
    guard b > 0 else { return max(0, a) }
    return (max(0, a) + b - 1) / b
  }
}

/// Fund→account location map (plan 06 Part B): where the envelope's money
/// physically sits. One row per fund (`id` = `FundState.id`, 1:1 — one fund
/// lives in at most one account; one account holds many funds). Unassign =
/// tombstoned mapping (the fund returns to the step-1 worklist).
///
/// Sync: month-scoped `fund-assignment` envelopes, LWW on `updatedAt`.
public struct FundAssignment: Codable, Equatable, Identifiable {
  public let id: UUID
  public var accountID: UUID
  public var updatedAt: Date
  public var tombstone: Bool

  public init(
    id: UUID, accountID: UUID, updatedAt: Date = Date(), tombstone: Bool = false
  ) {
    self.id = id
    self.accountID = accountID
    self.updatedAt = updatedAt
    self.tombstone = tombstone
  }

  public var isAlive: Bool { !tombstone }
}

/// Deterministic entity ids for synthesized rows (plan 03 §3).
///
/// Legacy string → row synthesis must converge across devices WITHOUT sync
/// traffic: two offline devices seeing the same raw name must mint the SAME
/// payee id, or their transaction `payeeID`s would diverge. Two independent
/// 64-bit FNV-1a lanes (distinct seeds) over `"domain:key"` bytes, with the
/// UUID version/variant bits set — stable across processes and devices, no
/// crypto dependency in the model layer. (Not the standard FNV-1a 128-bit
/// construction — do not validate against its test vectors.)
public enum DeterministicID {
  public static func uuid(domain: String, key: String) -> UUID {
    let bytes = Array("\(domain):\(key)".utf8)
    var lo = fnv(bytes, seed: 0xcbf29ce484222325)
    var hi = fnv(bytes, seed: 0x84222325cbf29ce4)
    // UUID version 4 + RFC 4122 variant bits (cosmetic: marks the source
    // as derived, keeps the layout a valid UUID).
    hi = (hi & 0xffffffffffff0fff) | 0x0000000000004000
    lo = (lo & 0x3fffffffffffffff) | 0x8000000000000000
    let raw = withUnsafeBytes(of: hi.bigEndian) { Array($0) }
      + withUnsafeBytes(of: lo.bigEndian) { Array($0) }
    return UUID(uuid: (
      raw[0], raw[1], raw[2], raw[3], raw[4], raw[5], raw[6], raw[7],
      raw[8], raw[9], raw[10], raw[11], raw[12], raw[13], raw[14], raw[15]
    ))
  }

  private static func fnv(_ bytes: [UInt8], seed: UInt64) -> UInt64 {
    var h = seed
    for b in bytes {
      h ^= UInt64(b)
      h = h &* 0x100000001b3
    }
    return h
  }
}

/// Pure envelope math for the monthly plan. No I/O, no dependencies.
public enum EnvelopeMath {
  public static func totalPlanned(_ month: BudgetMonth) -> Int {
    month.groups.flatMap(\.categories).reduce(0) { $0 + $1.planned }
  }

  public static func totalSpent(_ month: BudgetMonth) -> Int {
    // Income groups excluded (plan 05): their activity is money IN
    // (received), never spending — counting it here would inflate Spent and
    // flag every paycheck as overspent.
    month.groups.filter { !$0.isIncomeGroup }.flatMap(\.categories).reduce(0) { $0 + $1.spent }
  }

  /// Total spent including unassigned (uncategorized) transactions.
  ///
  /// Categorized amounts are already folded into their categories' `spent`
  /// by `BudgetStore` (single-category rows bump their category; split
  /// parents fan out per child), so only unassigned money is added on top
  /// (no double-counting): ordinary rows with `categoryID == nil`, plus
  /// unassigned CHILDREN of split parents. Opening-balance markers
  /// (`isOpeningBalance`) are excluded — they are ledger baselines, not
  /// spend. Transfer legs (`transferID != nil`, plan 04+) are excluded too:
  /// they net to zero when both legs are present, but a partially applied
  /// or malformed single leg must never move the spending total. Split
  /// parents never top up themselves (their children fan out individually);
  /// a malformed split on a system row still cannot double-count.
  public static func totalSpentIncludingUnassigned(
    _ month: BudgetMonth, transactions: [BudgetTransaction]
  ) -> Int {
    totalSpent(month)
      + transactions.reduce(0) { acc, tx in
        if tx.isSplit {
          guard tx.transferID == nil, !tx.isOpeningBalance else { return acc }
          return acc
            + (tx.splits ?? []).filter { $0.categoryID == nil }
            .reduce(0) { $0 + $1.amountCents }
        }
        guard tx.categoryID == nil, !tx.isOpeningBalance, tx.transferID == nil
        else { return acc }
        return acc + tx.amountCents
      }
  }

  /// Every-dollar rule: income minus assigned must reach exactly zero.
  public static func leftToAssign(_ month: BudgetMonth) -> Int {
    month.plannedIncome - totalPlanned(month)
  }

  public static func overspentCategories(_ month: BudgetMonth) -> [BudgetCategory] {
    // Income groups excluded (plan 05): over-receiving is good news (shown
    // as negative remaining on the paycheck row), never a cover warning.
    month.groups.filter { !$0.isIncomeGroup }.flatMap(\.categories).filter(\.isOverspent)
  }

  // MARK: - Waterfall auto-assign (plan 01 §2)

  /// One bucket of the waterfall: higher buckets claim `available` first.
  /// Priority `> 0` buckets (everything except last-month/average) never
  /// overdraw `To Assign` — every step caps at the remaining available.
  public enum WaterfallBucket: String, Codable, Equatable {
    /// Cash overspend shortfalls (`spent − planned`).
    case overspent
    /// Underfunded credit-card payment envelopes (caller-flagged ids).
    case ccUnderfunded
    /// Targets due within the week (`TargetNeed.dueWithinWeek`).
    case dueWeek
    /// Scheduled bills not yet funded.
    case bills
    /// Remaining underfunded targets.
    case targets
    /// Last month's assignment (keep the pace).
    case lastMonth
    /// Rolling average spend.
    case average
  }

  /// One planned-money move: assign `amount` to `categoryID`.
  public struct WaterfallAllocation: Codable, Equatable {
    public var categoryID: UUID
    public var amount: Int
    public var bucket: WaterfallBucket

    public init(categoryID: UUID, amount: Int, bucket: WaterfallBucket) {
      self.categoryID = categoryID
      self.amount = amount
      self.bucket = bucket
    }
  }

  /// One tap auto-assign (plan 01 §2): preview diff before commit, `Apply`
  /// commits via a single `BudgetStore.applyWaterfall` batch.
  ///
  /// Order: `overspent` → `ccUnderfunded` → `dueWeek` → `bills` →
  /// `targets` → `lastMonth` → `average`. Each step takes at most the
  /// remaining `available`, so the result never overdraws `To Assign`.
  /// Unknown category ids (not in `month`) are skipped; non-positive
  /// amounts are skipped. Deterministic: amount-driven lanes sort by want
  /// descending, every tie breaks by category id.
  public static func waterfall(
    month: BudgetMonth,
    needs: [TargetNeed] = [],
    ccUnderfunded: [UUID: Int] = [:],
    scheduledBills: [UUID: Int] = [:],
    lastMonthAssigned: [UUID: Int] = [:],
    averageSpent: [UUID: Int] = [:],
    available: Int
  ) -> [WaterfallAllocation] {
    let knownIDs = Set(month.groups.flatMap(\.categories).map(\.id))
    var remaining = max(0, available)
    var out: [WaterfallAllocation] = []
    guard remaining > 0 else { return out }

    func take(categoryID: UUID, want: Int, bucket: WaterfallBucket) {
      guard remaining > 0, knownIDs.contains(categoryID), want > 0 else { return }
      let amount = min(want, remaining)
      guard amount > 0 else { return }
      remaining -= amount
      // One row per (category, bucket): a category can appear under several
      // buckets (e.g. overspent AND targeted) and each bucket keeps its
      // label; `applyWaterfall` sums per category when committing.
      out.append(WaterfallAllocation(categoryID: categoryID, amount: amount, bucket: bucket))
    }

    // 1. Overspent cash (shortfall order, biggest first).
    let overspent = overspentCategories(month)
      .sorted {
        ($0.spent - $0.planned, $0.id.uuidString) > ($1.spent - $1.planned, $1.id.uuidString)
      }
    for cat in overspent {
      take(categoryID: cat.id, want: cat.spent - cat.planned, bucket: .overspent)
    }
    // 2. CC underfunded (caller-flagged envelope ids; biggest want first).
    for id in ccUnderfunded.keys.sorted(by: {
      let a = ccUnderfunded[$0] ?? 0, b = ccUnderfunded[$1] ?? 0
      if a != b { return a > b }
      return $0.uuidString < $1.uuidString
    }) {
      take(categoryID: id, want: ccUnderfunded[id] ?? 0, bucket: .ccUnderfunded)
    }
    // 3. Due-this-week targets (earliest due first).
    // Duplicate need rows for one category (merged snapshots) keep the
    // largest behind instead of trapping on duplicate keys.
    let byID = Dictionary(
      needs.map { ($0.categoryID, $0) },
      uniquingKeysWith: { a, b in a.behind >= b.behind ? a : b })
    let dueWeek = byID.values.filter { $0.dueWithinWeek && $0.behind > 0 }
      .sorted {
        let a = $0.dueDate ?? .distantFuture
        let b = $1.dueDate ?? .distantFuture
        return (a, $0.categoryID.uuidString) < (b, $1.categoryID.uuidString)
      }
    var dueWeekIDs = Set<UUID>()
    for need in dueWeek {
      dueWeekIDs.insert(need.categoryID)
      take(categoryID: need.categoryID, want: need.behind, bucket: .dueWeek)
    }
    // 4. Scheduled bills (biggest want first, deterministic on ties).
    for id in scheduledBills.keys.sorted(by: {
      let a = scheduledBills[$0] ?? 0, b = scheduledBills[$1] ?? 0
      if a != b { return a > b }
      return $0.uuidString < $1.uuidString
    }) {
      take(categoryID: id, want: scheduledBills[id] ?? 0, bucket: .bills)
    }
    // 5. Remaining targets (priority then biggest need first).
    let rest = byID.values.filter { !dueWeekIDs.contains($0.categoryID) && $0.behind > 0 }
      .sorted {
        ($0.priority, $0.behind, $0.categoryID.uuidString)
          > ($1.priority, $1.behind, $1.categoryID.uuidString)
      }
    for need in rest {
      take(categoryID: need.categoryID, want: need.behind, bucket: .targets)
    }
    // 6. Last-month assigned (the keep-the-pace lane, priority 0;
    // biggest want first, deterministic on ties).
    for id in lastMonthAssigned.keys.sorted(by: {
      let a = lastMonthAssigned[$0] ?? 0, b = lastMonthAssigned[$1] ?? 0
      if a != b { return a > b }
      return $0.uuidString < $1.uuidString
    }) {
      take(categoryID: id, want: lastMonthAssigned[id] ?? 0, bucket: .lastMonth)
    }
    // 7. Average spend (leftover lane, priority 0; biggest want first).
    for id in averageSpent.keys.sorted(by: {
      let a = averageSpent[$0] ?? 0, b = averageSpent[$1] ?? 0
      if a != b { return a > b }
      return $0.uuidString < $1.uuidString
    }) {
      take(categoryID: id, want: averageSpent[id] ?? 0, bucket: .average)
    }
    return out
  }

  /// Cover-all suggestions (plan 01 §5): for every overspent category, pull
  /// from the lowest-priority funded source first (ties: largest remaining).
  /// `priority` maps category id → importance (higher = touch last);
  /// unlisted ids default to 0. Income groups never donate: their positive
  /// balances are money IN (received), not assignable cash, so both the
  /// donor pool and the source filter are expense groups only.
  public struct CoverMove: Codable, Equatable {
    public var from: UUID
    public var to: UUID
    public var amount: Int

    public init(from: UUID, to: UUID, amount: Int) {
      self.from = from
      self.to = to
      self.amount = amount
    }
  }

  public static func coverSuggestions(
    month: BudgetMonth, priority: [UUID: Int] = [:]
  ) -> [CoverMove] {
    let expenseCats = month.groups.filter { !$0.isIncomeGroup }.flatMap(\.categories)
    var remaining = Dictionary(
      expenseCats.map { ($0.id, $0.remaining) },
      uniquingKeysWith: { _, last in last })
    // Debtors first, biggest hole first (deterministic by id on ties).
    let debtors = overspentCategories(month).sorted {
      let a = $0.spent - $0.planned
      let b = $1.spent - $1.planned
      return (a, $0.id.uuidString) > (b, $1.id.uuidString)
    }
    var moves: [CoverMove] = []
    for debtor in debtors {
      var hole = (remaining[debtor.id] ?? 0) < 0 ? -(remaining[debtor.id] ?? 0) : 0
      while hole > 0 {
        // Cheapest source: lowest priority, then largest remaining.
        let source = remaining
          .filter { $0.key != debtor.id && $0.value > 0 }
          .sorted {
            let pa = priority[$0.key] ?? 0
            let pb = priority[$1.key] ?? 0
            if pa != pb { return pa < pb }
            if $0.value != $1.value { return $0.value > $1.value }
            return $0.key.uuidString < $1.key.uuidString
          }.first
        guard let src = source else { break }
        let amount = min(hole, src.value)
        moves.append(CoverMove(from: src.key, to: debtor.id, amount: amount))
        remaining[src.key] = src.value - amount
        remaining[debtor.id] = (remaining[debtor.id] ?? 0) + amount
        hole -= amount
      }
    }
    return moves
  }
}

public enum MonthKey {
  public static var current: String {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .current
    let parts = calendar.dateComponents([.year, .month], from: Date())
    return String(format: "%04d-%02d", parts.year ?? 2000, parts.month ?? 1)
  }
}

/// Budget list lens (plan 11): one list, three readings. Planned edits
/// goals, Spent shows actuals, Remaining shows leftover math. View-local
/// state with per-device memory (UserDefaults per month); amounts always
/// derive from stores, never cached in view state.
public enum BudgetLens: String, Codable, CaseIterable {
  case planned, spent, remaining
}

/// One structure tombstone with its delete clock (plan 11 review P0-1):
/// per-id clocks replace the union-only id sets, so a delete→restore→sync
/// race converges (remove-wins when the restore page is newer) instead of
/// flapping forever. Array-encoded (JSON-safe); decodes legacy bare-`[UUID]`
/// payloads as infinitely-stale (`.distantPast`) marks.
public struct TombstoneMark: Codable, Equatable, Hashable {
  public var id: UUID
  public var at: Date

  public init(id: UUID, at: Date) {
    self.id = id
    self.at = at
  }
}

extension KeyedDecodingContainer {
  /// Decode new `[TombstoneMark]` or legacy `[UUID]` (stale by construction).
  func decodeTombstoneMarks(forKey key: Key) throws -> [TombstoneMark] {
    if let marks = try? decode([TombstoneMark].self, forKey: key) { return marks }
    return try decodeIfPresent([UUID].self, forKey: key)?.map {
      TombstoneMark(id: $0, at: .distantPast)
    } ?? []
  }
}

/// Whole-month structure payload (plan 11): group/category membership,
/// names, order, planned amounts, and hidden flags in one LWW envelope.
/// Rides the existing blind outbox/envelope pipeline as the `budget` entity
/// (month-scoped, default routing — no new sync machinery, no Worker work).
/// `spent` is NOT authoritative here: the adopter preserves local spent by
/// id (event-sourced via transaction bumps), so a structure page can never
/// refund or inflate actuals. Deletes converge via the per-id tombstone
/// clocks (see `TombstoneMark`): newer pages merge by max clock, and a
/// locally-held tombstone older than an adopted page that no longer carries
/// it is dropped (the peer restored or never saw the delete — LWW).
public struct MonthStructure: Codable, Equatable {
  public var groups: [CategoryGroup]
  public var deletedGroupIDs: [TombstoneMark]
  public var deletedCategoryIDs: [TombstoneMark]
  public var updatedAt: Date

  public init(
    groups: [CategoryGroup] = [], deletedGroupIDs: [TombstoneMark] = [],
    deletedCategoryIDs: [TombstoneMark] = [], updatedAt: Date = Date()
  ) {
    self.groups = groups
    self.deletedGroupIDs = deletedGroupIDs
    self.deletedCategoryIDs = deletedCategoryIDs
    self.updatedAt = updatedAt
  }

  private enum CodingKeys: String, CodingKey {
    case groups, deletedGroupIDs, deletedCategoryIDs, updatedAt
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    groups = try c.decode([CategoryGroup].self, forKey: .groups)
    deletedGroupIDs = try c.decodeTombstoneMarks(forKey: .deletedGroupIDs)
    deletedCategoryIDs = try c.decodeTombstoneMarks(forKey: .deletedCategoryIDs)
    updatedAt = try c.decode(Date.self, forKey: .updatedAt)
  }
}

public enum Money {
  /// Parse a dollars string ("4500.00") into integer cents.
  ///
  /// Locale-aware: the device decimal/grouping separators determine how input
  /// is read, so amount fields must be prefilled with locale-aware text (see
  /// `dollarsText`). Grouping separators must be correctly placed (`1,234`,
  /// never `1,,234` or `12,34`); anything else — letters, trailing garbage
  /// (`12abc`), exponents (`1e20`), extra separators — returns nil.
  /// Fractional cents round to the nearest cent (`.plain`/half-up: `1.999` →
  /// 200, `1.994` → 199). `Decimal`-based with a sane cap (`maxAmountCents`);
  /// infinities/NaN and anything unparseable return nil.
  ///
  /// `signed` additionally accepts one leading `-` (or `+`). The magnitude
  /// rules are unchanged; `-0` parses as `0`. Callers that must stay
  /// non-negative keep the default. Currency symbols are never accepted
  /// (`$12` is nil) — strip them before calling when searching.
  public static func parseCents(_ text: String, signed: Bool = false, locale: Locale = .current) -> Int? {
    guard let canonical = canonicalAmountString(text, signed: signed, locale: locale) else {
      return nil
    }
    return centsFromCanonical(canonical)
  }

  /// Canonical decimal spelling (`-1000.50`, `.`-decimal, no grouping) for an
  /// amount string, or nil when it is not a valid amount in `locale`. Shared
  /// by `parseCents` and the query engine's amount-word normalization (plan
  /// 09 §6 locked: amount-text match normalizes through this parser).
  static func canonicalAmountString(_ text: String, signed: Bool, locale: Locale) -> String? {
    var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !s.isEmpty else { return nil }
    var negative = false
    if signed {
      if s.hasPrefix("-") {
        negative = true
        s = String(s.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
      } else if s.hasPrefix("+") {
        s = String(s.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
      }
    }
    var decimalSep = locale.decimalSeparator ?? "."
    if decimalSep.isEmpty { decimalSep = "." }
    let groupingSep = locale.groupingSeparator ?? ""
    let hasGrouping = !groupingSep.isEmpty && groupingSep != decimalSep

    // Space-like characters (regular space, NBSP, narrow NBSP, thin space) are
    // grouping separators in some locales (e.g. fr-FR) and visual noise in
    // others. Normalize them to the locale grouping separator when it is
    // space-like so placement gets validated strictly; otherwise drop them.
    let spaceVariants = [" ", "\u{00A0}", "\u{202F}", "\u{2009}"] // space, NBSP, narrow NBSP, thin space
    let groupingIsSpace = hasGrouping && spaceVariants.contains(groupingSep)
    for variant in spaceVariants
    where variant != decimalSep && (!hasGrouping || variant != groupingSep) {
      s = s.replacingOccurrences(of: variant, with: groupingIsSpace ? groupingSep : "")
    }
    guard !s.isEmpty else { return nil }

    // Full-string validation: only ASCII digits plus the two locale separators.
    // This rejects trailing garbage ("12abc"), exponents ("1e20"), signs
    // ("-5"), and words ("inf", "nan") with no second pass needed.
    var digitCount = 0
    for ch in s {
      if ch.isASCII && ch.isNumber {
        digitCount += 1
      } else {
        let token = String(ch)
        if token != decimalSep && (!hasGrouping || token != groupingSep) {
          return nil
        }
      }
    }
    guard digitCount > 0 else { return nil }

    // At most one decimal separator; the fraction is digits only (it may be
    // empty, so a trailing separator reads as whole dollars).
    let parts = s.components(separatedBy: decimalSep)
    guard parts.count <= 2 else { return nil }
    var intPart = parts[0]
    let fracPart = parts.count == 2 ? parts[1] : ""
    guard fracPart.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }

    // Grouping separators must sit in valid thousands positions: 1–3 leading
    // digits followed by groups of exactly 3.
    if hasGrouping, intPart.contains(groupingSep) {
      let groups = intPart.components(separatedBy: groupingSep)
      guard groups.count >= 2,
        let first = groups.first,
        (1...3).contains(first.count),
        first.allSatisfy({ $0.isASCII && $0.isNumber })
      else { return nil }
      for group in groups.dropFirst() {
        guard group.count == 3, group.allSatisfy({ $0.isASCII && $0.isNumber }) else {
          return nil
        }
      }
      intPart = groups.joined()
    }
    guard intPart.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }

    // Normalized form is now strictly digits with at most one "." — safe for
    // Decimal(string:) with no residual locale dependence.
    let normalized = "\(intPart.isEmpty ? "0" : intPart)\(parts.count == 2 ? ".\(fracPart)" : "")"
    return negative ? "-\(normalized)" : normalized
  }

  /// Integer cents for a canonical amount string (see
  /// `canonicalAmountString`). Rounding is half-up on fractional cents.
  static func centsFromCanonical(_ canonical: String) -> Int? {
    guard let decimal = Decimal(string: canonical), !decimal.isNaN else {
      return nil
    }
    // Round fractional cents to the nearest cent instead of truncating
    // (1.999 → 200, 1.994 → 199).
    let scaled = decimal * 100
    var rounded = Decimal()
    var mutable = scaled
    NSDecimalRound(&rounded, &mutable, 0, .plain)
    let centsNumber = NSDecimalNumber(decimal: rounded)
    if centsNumber == NSDecimalNumber.notANumber { return nil }
    guard centsNumber.doubleValue.isFinite else { return nil }
    let cents = centsNumber.int64Value
    guard cents >= -Int64(maxAmountCents), cents <= Int64(maxAmountCents) else {
      return nil
    }
    return Int(cents)
  }
  private static let formatter: NumberFormatter = {
    let f = NumberFormatter()
    f.numberStyle = .currency
    return f
  }()

  /// Device-locale currency by default; pass `currencyCode` to override.
  /// Call-site behavior is unchanged when the parameter is omitted.
  public static func string(cents: Int, currencyCode: String? = nil) -> String {
    let f = formatter
    f.currencyCode = currencyCode ?? Locale.current.currency?.identifier ?? "USD"
    return f.string(from: NSNumber(value: Double(cents) / 100.0)) ?? "\(cents)"
  }
}

/// Shared `Identifiable` conformance for sheet routing (`.sheet(item:)` over
/// an optional `UUID`, e.g. the transfer-counterpart jump). File-local before
/// — kept here so every view shares the one conformance.
extension UUID: @retroactive Identifiable {
  public var id: UUID { self }
}

// MARK: - Dual debt engine (plan 04 §2)
//
// `Loan` rides the blind outbox/envelope pipeline as a month-scoped `loan`
// envelope (LWW on `updatedAt`, tombstone in-row — same contract as
// 03/04/05/06 rows). All payoff math is pure (`DebtMath`) so the what-if
// slider never touches sync or persistence.

/// One debt (credit card, auto, student, mortgage…).
public struct Loan: Codable, Equatable, Identifiable {
  public let id: UUID
  /// Owning month ("2026-12"). Rows never move months.
  public var monthKey: String
  /// Display name ("Chase Sapphire").
  public var name: String
  /// Cents owed.
  public var balance: Int
  /// Annual percent rate (19.99 = 19.99%).
  public var apr: Double
  /// Minimum due each month, cents.
  public var minPayment: Int
  /// Day of month the minimum is due (1...28 — February-safe).
  public var dueDay: Int
  /// Manual display order (tiebreak inside a strategy).
  public var order: Int
  /// Soft delete. Tombstoned rows converge and suppress re-synthesis.
  public var tombstone: Bool
  /// LWW clock. Bumped on every local mutation.
  public var updatedAt: Date

  public init(
    id: UUID = UUID(), monthKey: String, name: String, balance: Int,
    apr: Double, minPayment: Int, dueDay: Int = 1, order: Int = 0,
    tombstone: Bool = false, updatedAt: Date = Date()
  ) {
    self.id = id
    self.monthKey = monthKey
    self.name = name
    self.balance = balance
    self.apr = apr
    self.minPayment = minPayment
    self.dueDay = min(max(dueDay, 1), 28)
    self.order = order
    self.tombstone = tombstone
    self.updatedAt = updatedAt
  }

  public var isAlive: Bool { !tombstone }

  private enum CodingKeys: String, CodingKey {
    case id, monthKey, name, balance, apr, minPayment, dueDay, order,
      tombstone, updatedAt
  }

  /// Validating decoder (same idea as `Account`): the synthesized decoder
  /// would assign `dueDay` directly, letting ledger loads and remote
  /// applies persist out-of-range days. Routing through the memberwise
  /// `init` re-applies the 1...28 clamp, so every `Loan` in memory is
  /// valid no matter which path materialized it.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      id: try c.decode(UUID.self, forKey: .id),
      monthKey: try c.decode(String.self, forKey: .monthKey),
      name: try c.decode(String.self, forKey: .name),
      balance: try c.decode(Int.self, forKey: .balance),
      apr: try c.decode(Double.self, forKey: .apr),
      minPayment: try c.decode(Int.self, forKey: .minPayment),
      dueDay: try c.decodeIfPresent(Int.self, forKey: .dueDay) ?? 1,
      order: try c.decodeIfPresent(Int.self, forKey: .order) ?? 0,
      tombstone: try c.decodeIfPresent(Bool.self, forKey: .tombstone) ?? false,
      updatedAt: try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .distantPast)
  }
}

/// Payoff order: Avalanche pays the highest APR first (cheapest —
/// YNAB math), Snowball the smallest balance first (fastest win —
/// smallest-balance momentum).
public enum DebtStrategy: String, Codable, CaseIterable {
  case avalanche, snowball

  public var title: String {
    switch self {
    case .avalanche: return "Avalanche"
    case .snowball: return "Snowball"
    }
  }

  public var subtitle: String {
    switch self {
    case .avalanche: return "Highest APR first — least interest"
    case .snowball: return "Smallest balance first — fastest win"
    }
  }
}

/// One loan's payoff outcome inside a plan.
public struct LoanPayoff: Equatable {
  public var loanID: UUID
  /// Months from `asOf` until this loan hits zero (`nil` = never at this
  /// budget — the minimums don't cover the interest).
  public var months: Int?
  public var interestPaid: Int  // cents

  public init(loanID: UUID, months: Int?, interestPaid: Int) {
    self.loanID = loanID
    self.months = months
    self.interestPaid = interestPaid
  }
}

/// Whole-plan payoff outcome.
public struct DebtPayoffPlan: Equatable {
  public var strategy: DebtStrategy
  /// Per-loan outcomes in payoff order (soonest first; never-payoff last).
  public var loans: [LoanPayoff]
  /// Months until EVERY loan hits zero (`nil` when any loan never does).
  public var monthsToDebtFree: Int?
  public var totalInterest: Int  // cents
  /// Calendar date of the final payoff (`nil` when never).
  public var debtFreeDate: Date?

  public init(
    strategy: DebtStrategy, loans: [LoanPayoff],
    monthsToDebtFree: Int?, totalInterest: Int, debtFreeDate: Date?
  ) {
    self.strategy = strategy
    self.loans = loans
    self.monthsToDebtFree = monthsToDebtFree
    self.totalInterest = totalInterest
    self.debtFreeDate = debtFreeDate
  }
}

/// Pure debt math (plan 04 §2): PMT, interest/principal split, Avalanche vs
/// Snowball simulation with a what-if extra payment. No I/O.
public enum DebtMath {
  /// Monthly rate for an APR percent (19.99 → 0.01999/12).
  public static func monthlyRate(aprPercent: Double) -> Double {
    max(aprPercent, 0) / 100.0 / 12.0
  }

  /// Standard amortizing payment (cents, rounded up) to retire `balanceCents`
  /// at `aprPercent` over `months` payments.
  public static func pmt(balanceCents: Int, aprPercent: Double, months: Int) -> Int {
    guard balanceCents > 0, months > 0 else { return 0 }
    let r = monthlyRate(aprPercent: aprPercent)
    guard r > 0 else { return Int(ceil(Double(balanceCents) / Double(months))) }
    let payment = Double(balanceCents) * r / (1.0 - pow(1.0 + r, Double(-months)))
    return Int(ceil(payment))
  }

  /// One month's interest vs principal split (cents) for a payment.
  /// Interest accrues first; principal is whatever is left (floored at the
  /// remaining balance — the final payment shrinks).
  public static func monthlySplit(
    balanceCents: Int, aprPercent: Double, paymentCents: Int
  ) -> (interest: Int, principal: Int) {
    guard balanceCents > 0, paymentCents > 0 else { return (0, 0) }
    let interest = Int((Double(balanceCents) * monthlyRate(aprPercent: aprPercent)).rounded(.down))
    let principal = min(max(paymentCents - interest, 0), balanceCents)
    return (interest, principal)
  }

  /// Simulate payoff. Every month each open loan accrues interest, minimums
  /// are paid on all non-target loans, and everything left of the fixed
  /// monthly budget (Σ live minimums + `extraCents`, held constant so
  /// paid-off loans' minimums snowball into the target) goes to the current
  /// target: the highest-APR (Avalanche) or smallest-balance (Snowball)
  /// open loan, `order` breaking ties. Caps at 1_200 months; loans that
  /// never retire (minimums below monthly interest) report `months == nil`.
  public static func payoff(
    loans: [Loan], strategy: DebtStrategy, extraCents: Int = 0,
    asOf: Date = Date(), calendar: Calendar = .current
  ) -> DebtPayoffPlan {
    // Live AND validated (same bar as the store's `validatedLoan`):
    // non-positive balances/minimums corrupt the sim (negative minimums
    // pay down other loans; negative balances credit them). Valid inputs
    // pass through untouched.
    let live = loans.filter { $0.isAlive && $0.balance > 0 && $0.minPayment > 0 }
    guard !live.isEmpty else {
      return DebtPayoffPlan(strategy: strategy, loans: [], monthsToDebtFree: 0, totalInterest: 0, debtFreeDate: asOf)
    }
    var balances: [UUID: Double] = Dictionary(
      uniqueKeysWithValues: live.map { ($0.id, Double($0.balance)) })
    var interestPaid: [UUID: Double] = Dictionary(
      uniqueKeysWithValues: live.map { ($0.id, 0.0) })
    var payoffMonth: [UUID: Int] = [:]
    var open = Set(live.map(\.id))
    let byID = Dictionary(uniqueKeysWithValues: live.map { ($0.id, $0) })
    let extra = max(extraCents, 0)
    var month = 0
    var totalInterest = 0.0
    // Fixed monthly budget: EVERY live loan's minimum + extra, held constant
    // for the whole simulation. Paid-off loans release their minimums into
    // the target payment (the snowball) — the budget must NOT shrink when a
    // loan leaves `open`, or the freed cash vanishes and the plan stalls.
    let budget = Double(live.reduce(0) { $0 + $1.minPayment } + extra)

    func target(in open: Set<UUID>) -> UUID? {
      switch strategy {
      case .avalanche:
        return open.sorted {
          guard let a = byID[$0], let b = byID[$1] else { return $0.uuidString < $1.uuidString }
          if a.apr != b.apr { return a.apr > b.apr }
          // Live balances (like snowball below), so extra payments re-target
          // consistently instead of pinning to the opening snapshot.
          let ba = balances[$0] ?? Double(a.balance), bb = balances[$1] ?? Double(b.balance)
          if ba != bb { return ba < bb }
          return a.order < b.order
        }.first
      case .snowball:
        return open.sorted {
          guard let a = byID[$0], let b = byID[$1] else { return $0.uuidString < $1.uuidString }
          let ba = balances[$0] ?? Double(a.balance), bb = balances[$1] ?? Double(b.balance)
          if ba != bb { return ba < bb }
          if a.apr != b.apr { return a.apr > b.apr }
          return a.order < b.order
        }.first
      }
    }

    while !open.isEmpty, month < 1_200 {
      month += 1
      // 1. Accrue.
      for id in open {
        guard let loan = byID[id], let balance = balances[id],
          let paid = interestPaid[id]
        else { continue }
        let interest = balance * monthlyRate(aprPercent: loan.apr)
        balances[id] = balance + interest
        interestPaid[id] = paid + interest
        totalInterest += interest
      }
      // 2. Pay non-targets their minimum first out of the fixed budget.
      var remaining = budget
      guard let focus = target(in: open) else { break }
      // 3. Pay non-targets their minimum first. The *applied* amount leaves
      // the budget — when a tail balance sits below its minimum, the
      // unneeded remainder flows to the target instead of vanishing.
      for id in open where id != focus {
        guard let loan = byID[id], let balance = balances[id] else { continue }
        let pay = Double(loan.minPayment)
        let applied = min(pay, balance)
        let updated = balance - applied
        balances[id] = updated
        remaining -= applied
        if updated < 0.5 {
          balances[id] = 0
          payoffMonth[id] = month
          open.remove(id)
        }
      }
      // 4. Everything left goes to the target.
      if open.contains(focus), let focusBalance = balances[focus] {
        let applied = min(max(remaining, 0), focusBalance)
        let updated = focusBalance - applied
        balances[focus] = updated
        if updated < 0.5 {
          balances[focus] = 0
          payoffMonth[focus] = month
          open.remove(focus)
        }
      }
      // 5. Stall check: the total balance outruns twice the starting total
      // plus everything paid in — minimums don't cover the interest, so
      // the plan never retires.
      let total = balances.values.reduce(0, +)
      let start = Double(live.reduce(0) { $0 + $1.balance })
      if total > start * 2.0 + budget * Double(month) { break }
    }

    // Order outcomes soonest-payoff-first; never-payoff last (stable by id).
    let rows = live.map { loan -> LoanPayoff in
      LoanPayoff(
        loanID: loan.id, months: payoffMonth[loan.id],
        interestPaid: Int(interestPaid[loan.id]!.rounded()))
    }.sorted {
      switch ($0.months, $1.months) {
      case let (a?, b?): return a == b ? $0.loanID.uuidString < $1.loanID.uuidString : a < b
      case (nil, _?): return false
      case (_?, nil): return true
      case (nil, nil): return $0.loanID.uuidString < $1.loanID.uuidString
      }
    }
    let debtFree: Int? = payoffMonth.count == live.count ? rows.compactMap(\.months).max() : nil
    let date: Date? = debtFree.map { months in
      var comps = DateComponents()
      comps.month = months
      // Clamp the day: adding months to Jan 31 lands on Mar 2/3 without it.
      let shifted = calendar.date(byAdding: comps, to: asOf) ?? asOf
      let parts = calendar.dateComponents([.year, .month], from: shifted)
      var pinned = DateComponents()
      pinned.year = parts.year
      pinned.month = parts.month
      pinned.day = min(calendar.component(.day, from: asOf), calendar.range(of: .day, in: .month, for: shifted)?.count ?? 28)
      return calendar.date(from: pinned) ?? shifted
    }
    return DebtPayoffPlan(
      strategy: strategy, loans: rows, monthsToDebtFree: debtFree,
      totalInterest: Int(totalInterest.rounded()), debtFreeDate: date)
  }

  /// Interest saved by `preferred` vs `baseline` (positive = preferred is
  /// cheaper). `nil` when either plan never retires.
  public static func interestSaved(preferred: DebtPayoffPlan, baseline: DebtPayoffPlan) -> Int? {
    guard preferred.monthsToDebtFree != nil, baseline.monthsToDebtFree != nil else {
      return nil
    }
    return baseline.totalInterest - preferred.totalInterest
  }
}

// MARK: - Milestones + net worth + retirement (plan 04 §2)

/// Money milestones 1–7 (tracker; the store never auto-marks — the
/// user checks steps off, the app only *suggests* the current step from
/// balances).
public enum Milestone: Int, Codable, CaseIterable {
  case one = 1, two, three, four, five, six, seven

  public var title: String {
    switch self {
    case .one: return "Milestone 1"
    case .two: return "Milestone 2"
    case .three: return "Milestone 3"
    case .four: return "Milestone 4"
    case .five: return "Milestone 5"
    case .six: return "Milestone 6"
    case .seven: return "Milestone 7"
    }
  }

  public var headline: String {
    switch self {
    case .one: return "Save a $1,000 starter emergency fund"
    case .two: return "Pay off all debt except the house"
    case .three: return "Save 3–6 months of expenses"
    case .four: return "Invest 15% for retirement"
    case .five: return "Save for kids' college"
    case .six: return "Pay off the house early"
    case .seven: return "Build wealth and give"
    }
  }
}

/// Milestone + projection math (plan 04 §2). Pure.
public enum MilestoneMath {
  /// Suggest the current step from balances. Manual check-offs live in the
  /// view (`@AppStorage`); this is the suggestion only.
  /// - `starterSaved`: $1,000 starter fund in place.
  /// - `nonMortgageDebtCents`: Σ non-mortgage loan balances.
  /// - `emergencyMonths`: funded months of expenses (3–6 completes M3).
  /// - `investing`: investing 15% for retirement.
  /// - `collegeSaving`: kids' college funded (or no kids — pass `true`).
  /// - `mortgageOwedCents`: 0 completes M6.
  public static func suggestedStep(
    starterSaved: Bool, nonMortgageDebtCents: Int, emergencyMonths: Double,
    investing: Bool, collegeSaving: Bool, mortgageOwedCents: Int
  ) -> Milestone {
    if !starterSaved { return .one }
    if nonMortgageDebtCents > 0 { return .two }
    if emergencyMonths < 3.0 { return .three }
    if !investing { return .four }
    if !collegeSaving { return .five }
    if mortgageOwedCents > 0 { return .six }
    return .seven
  }

  /// Net worth = assets − debts (cents).
  public static func netWorth(assetsCents: Int, debtsCents: Int) -> Int {
    assetsCents - debtsCents
  }

  /// Compound retirement projection: future value of current savings plus a
  /// fixed monthly contribution compounding at `annualReturnPercent`.
  /// Pure compound math (not advice — the card says so).
  public static func retirementFV(
    currentCents: Double, monthlyCents: Double,
    annualReturnPercent: Double, years: Int
  ) -> Double {
    guard years > 0 else { return currentCents }
    let r = max(annualReturnPercent, 0) / 100.0 / 12.0
    let n = Double(years * 12)
    guard r > 0 else { return currentCents + monthlyCents * n }
    let growth = pow(1.0 + r, n)
    return currentCents * growth + monthlyCents * (growth - 1.0) / r
  }
}

// MARK: - Beginner lens (#26)
//
// A simplified single-screen lens over the same store for first-time /
// adult-beginner users: real wallets (Accounts), manual income/spending
// logs, goals (funds), a forgiving streak, and levels tied to real
// behavior. No fake currency, no points — every number below derives
// from the household's own accounts, month, and funds. Pure value math
// (no I/O, no stored counters): streaks and levels are recomputed from
// transactions on every read, so they survive relaunch and sync with
// the rows themselves instead of drifting in device-local storage.

/// Device-local beginner-mode gate. `@AppStorage` keys only — graduating
/// flips the flag off; the underlying accounts/month/funds are untouched,
/// so the full five-tab app sees the same data.
public enum BeginnerMode {
  /// Master flag: beginner home is the root while true.
  public static let storageKey = "dd.beginnerMode"
  /// Set once the first-launch default has been materialized, so later
  /// launches honor the stored flag verbatim (incl. an explicit graduate).
  public static let initializedKey = "dd.beginnerModeInitialized"
  /// Display name captured in onboarding ("" = skipped).
  public static let nameKey = "dd.beginnerName"
  /// Wallet quick-log defaults to (user-tapped in the wallets list);
  /// absent/stale falls back to `BudgetStore.defaultAccountID()`.
  public static let defaultWalletIDKey = "dd.beginnerDefaultWalletID"

  /// Resolve the effective flag. Once initialized, the stored flag wins.
  /// Before that (fresh install path): beginner only when there is
  /// nothing to graduate from yet — no accounts and no history — so an
  /// existing household upgrading in place keeps the full app.
  public static func resolve(
    stored: Bool?, initialized: Bool, hasAccounts: Bool, hasHistory: Bool
  ) -> Bool {
    if initialized, let stored { return stored }
    return !hasAccounts && !hasHistory
  }
}

/// Bundled-scenario routing for onboarding Q0: the user picks the
/// description closest to their life instead of answering raw facts
/// (account count, transfers, debt) that get scored behind their back.
/// Only the plan-ahead scenario needs capabilities Beginner lacks
/// (credit-card wallets, transfer logging, paycheck planning); the
/// log-as-I-spend and not-sure scenarios start in Beginner, which is
/// reversible — both lenses share the same store data.
public enum BeginnerOnboardingScenario: String, CaseIterable, Identifiable, Hashable {
  case logAsISpend, planAcrossAccounts, notSure

  public var id: String { rawValue }

  public var title: String {
    switch self {
    case .logAsISpend:
      return "I spend from bank or cash accounts and want to track savings goals."
    case .planAcrossAccounts:
      return "I need to import transactions, move money between accounts, or do full budgeting."
    case .notSure:
      return "Not sure yet"
    }
  }

  /// Destination caption shown under the title so the fork is visible
  /// before the user commits to a pick.
  public var caption: String {
    switch self {
    case .logAsISpend, .notSure:
      return "Start in Beginner"
    case .planAcrossAccounts:
      return "Start in the full version — budgets, accounts, charts, and sync"
    }
  }

  /// Whether picking this scenario routes straight to the full version.
  public var routesToFullVersion: Bool {
    self == .planAcrossAccounts
  }
}

/// Forgiving check-in streak: consecutive logged days ending at the most
/// recent log. A missed day PAUSES the streak (count preserved, pill
/// says so) instead of resetting it to 0; logging again after a gap
/// starts a fresh run at 1.
public struct BeginnerStreak: Equatable {
  public var count: Int
  public var isPaused: Bool
  public var hasLogged: Bool

  public init(count: Int, isPaused: Bool, hasLogged: Bool) {
    self.count = count
    self.isPaused = isPaused
    self.hasLogged = hasLogged
  }
}

/// One gamification level (issue #26): earned by a real action, shown as
/// plain text. No XP, no currency.
public struct BeginnerLevel: Equatable, Identifiable {
  public var number: Int
  public var title: String
  public var detail: String
  public var isUnlocked: Bool

  public var id: Int { number }

  public init(number: Int, title: String, detail: String, isUnlocked: Bool) {
    self.number = number
    self.title = title
    self.detail = detail
    self.isUnlocked = isUnlocked
  }
}

/// Primary-goal display row: saved derives from the fund envelope
/// (`BudgetCategory.remaining` via `fundBalance`), never stored.
public struct BeginnerGoalProgress: Equatable {
  public var name: String
  public var savedCents: Int
  public var targetCents: Int?
  public var progress: Double

  public init(name: String, savedCents: Int, targetCents: Int?, progress: Double) {
    self.name = name
    self.savedCents = savedCents
    self.targetCents = targetCents
    self.progress = progress
  }
}

/// Pure beginner-lens math over store read models. Cents everywhere.
public enum BeginnerMath {

  /// Income classification shared by balances, history signs, and L1:
  /// a row in an income-group category (manual income, positive-outflow
  /// storage), or a negative ordinary row (imported income). Transfer
  /// legs are movement, never income.
  public static func isIncomeTransaction(
    _ tx: BudgetTransaction, incomeCategoryIDs: Set<UUID>
  ) -> Bool {
    guard tx.transferID == nil else { return false }
    if let categoryID = tx.categoryID, incomeCategoryIDs.contains(categoryID) {
      return true
    }
    return tx.amountCents < 0
  }

  /// Net-outflow cents for register totals: expense positive, income
  /// negative, so a section total can sum rows directly. Mirrors the
  /// per-row delta `BudgetStore.currentBalance` applies (negated):
  /// income rows credit `-abs(amount)`, ordinary rows keep their signed
  /// amount (expenses positive; transfer-in legs and imported income
  /// negative), and split parents fan out per child slice. Opening-balance
  /// markers contribute 0 — the starting balance is the baseline, never a
  /// delta (see `BudgetTransaction.isOpeningBalance`). Liveness-agnostic:
  /// callers scope-filter (register totals take alive rows; trash sections
  /// total trashed rows as before). The split branch intentionally mirrors
  /// `currentBalance` — splits on transfer legs are refused at every entry
  /// point, so no transfer case arises there. Pure.
  public static func netOutflowCents(
    _ tx: BudgetTransaction, incomeCategoryIDs: Set<UUID>
  ) -> Int {
    guard !tx.isOpeningBalance else { return 0 }
    if tx.isSplit {
      return (tx.splits ?? []).reduce(0) { sum, child in
        if let cid = child.categoryID, incomeCategoryIDs.contains(cid) {
          return sum - abs(child.amountCents)
        }
        return sum + child.amountCents
      }
    }
    if isIncomeTransaction(tx, incomeCategoryIDs: incomeCategoryIDs) {
      return -abs(tx.amountCents)
    }
    return tx.amountCents
  }

  /// Distinct calendar days with at least one log. Opening-balance
  /// markers are wallet setup, not check-ins; trashed rows don't count.
  public static func loggedDays(
    transactions: [BudgetTransaction], calendar: Calendar = .current
  ) -> Set<Date> {
    Set(
      transactions
        .filter { $0.isAlive && !$0.isOpeningBalance }
        .map { calendar.startOfDay(for: $0.date) })
  }

  /// Consecutive-day run ending at the latest log (see `BeginnerStreak`
  /// for the pause semantics). A latest log today = active; any earlier
  /// latest log = paused with the run count intact.
  public static func streak(
    transactions: [BudgetTransaction], now: Date = Date(),
    calendar: Calendar = .current
  ) -> BeginnerStreak {
    let days = loggedDays(transactions: transactions, calendar: calendar)
    guard let anchor = days.max() else {
      return BeginnerStreak(count: 0, isPaused: false, hasLogged: false)
    }
    var count = 0
    var cursor = anchor
    while days.contains(cursor) {
      count += 1
      guard let prev = calendar.date(byAdding: .day, value: -1, to: cursor) else { break }
      cursor = prev
    }
    let isPaused = anchor < calendar.startOfDay(for: now)
    return BeginnerStreak(count: count, isPaused: isPaused, hasLogged: true)
  }

  /// Distinct logged days in the trailing 7-day window incl. today
  /// (weekly recap "logged N/7 days").
  public static func loggedDaysInLastWeek(
    transactions: [BudgetTransaction], now: Date = Date(),
    calendar: Calendar = .current
  ) -> Int {
    let today = calendar.startOfDay(for: now)
    guard let windowStart = calendar.date(byAdding: .day, value: -6, to: today) else {
      return 0
    }
    return loggedDays(transactions: transactions, calendar: calendar)
      .filter { $0 >= windowStart && $0 <= today }.count
  }

  /// Goal progress fraction, clamped 0...1. No/zero target reads 0
  /// (nothing to be a percent of); negative saved (overspent envelope)
  /// floors at 0, never negative-progress shame math.
  public static func goalProgress(savedCents: Int, targetCents: Int?) -> Double {
    guard let targetCents, targetCents > 0 else { return 0 }
    return min(max(Double(max(savedCents, 0)) / Double(targetCents), 0), 1)
  }

  /// Hero goal line: the favorite fund wins, else the first fund with a
  /// target, else the first fund. `nil` when there are no funds at all.
  public static func primaryGoal(
    funds: [(name: String, savedCents: Int, targetCents: Int?, isFavorite: Bool)]
  ) -> BeginnerGoalProgress? {
    guard !funds.isEmpty else { return nil }
    let pick =
      funds.first(where: { $0.isFavorite })
      ?? funds.first(where: { ($0.targetCents ?? 0) > 0 })
      ?? funds.first
    guard let pick else { return nil }
    return BeginnerGoalProgress(
      name: pick.name, savedCents: pick.savedCents, targetCents: pick.targetCents,
      progress: goalProgress(savedCents: pick.savedCents, targetCents: pick.targetCents))
  }

  /// Levels L1–L4 (issue #26), each tied to one real behavior:
  /// first income logged, first goal created, stayed under weekly pace
  /// (planned > 0 and spend progress < 100%), 7-day streak.
  public static func levels(
    hasIncome: Bool, hasGoal: Bool, underWeeklyPace: Bool, streakCount: Int
  ) -> [BeginnerLevel] {
    [
      BeginnerLevel(
        number: 1, title: "First income",
        detail: "Log your first income", isUnlocked: hasIncome),
      BeginnerLevel(
        number: 2, title: "First goal",
        detail: "Set a goal to save toward", isUnlocked: hasGoal),
      BeginnerLevel(
        number: 3, title: "Under weekly pace",
        detail: "Stay under your weekly pace", isUnlocked: underWeeklyPace),
      BeginnerLevel(
        number: 4, title: "7-day streak",
        detail: "Log on 7 days in a row", isUnlocked: streakCount >= 7),
    ]
  }

  /// Whether the month currently reads under pace: something planned,
  /// and spent (incl. unassigned, i.e. `MonthDigest.spent`) below it.
  public static func isUnderWeeklyPace(plannedCents: Int, spentCents: Int) -> Bool {
    plannedCents > 0 && spentCents < plannedCents
  }

  /// Weekly recap figures: distinct logged days in the last 7 days and
  /// cents under plan (`max(0, planned − spent)`; 0 when unplanned).
  /// Neutral by construction — callers phrase overspend as plain math.
  public static func weeklyRecap(
    transactions: [BudgetTransaction], plannedCents: Int, spentCents: Int,
    now: Date = Date(), calendar: Calendar = .current
  ) -> (loggedDays: Int, underPlanCents: Int) {
    (
      loggedDaysInLastWeek(transactions: transactions, now: now, calendar: calendar),
      max(0, plannedCents - spentCents)
    )
  }

  /// Days left in `monthKey` incl. today, mirroring `safeSpend`'s
  /// pacing window (current month: today...end; future month: whole
  /// month; past month: 1). Floored at 1 so per-day math never divides
  /// by zero.
  public static func daysLeft(
    monthKey: String, now: Date = Date(), calendar: Calendar = .current
  ) -> Int {
    let parts = monthKey.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 2,
      let start = calendar.date(
        from: DateComponents(year: parts[0], month: parts[1], day: 1)),
      let range = calendar.range(of: .day, in: .month, for: start)
    else { return 1 }
    let thisMonth = calendar.dateComponents([.year, .month], from: now)
    if thisMonth.year == parts[0], thisMonth.month == parts[1] {
      return max(range.count - calendar.component(.day, from: now) + 1, 1)
    }
    if start > calendar.date(
      from: DateComponents(year: thisMonth.year, month: thisMonth.month, day: 1))
      ?? start
    {
      return range.count
    }
    return 1
  }

  /// Whole-cents-per-day guidance for a (possibly negative) total:
  /// floored at 0 — a negative wallet reads "$0/day", never a debt pace.
  public static func perDayCents(totalCents: Int, daysLeft: Int) -> Int {
    guard totalCents > 0, daysLeft > 0 else { return 0 }
    return totalCents / daysLeft
  }
}
