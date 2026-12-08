import Foundation

/// On-device CSV safety valve (lane B): the ledger and the envelope plan
/// export to plain CSV with no network involved. A safety valve, not a
/// backup format — plain values a spreadsheet can open if the device (or the
/// sync relay) ever loses the household files.
///
/// Threading: pure value in / `String` out (plus one temp-file write for the
/// share sheet). No store access — callers pass rows + name maps in.
public enum CSVExport {
  /// RFC 4180 field escaping: quote when the field holds a comma, quote,
  /// CR or LF; embedded quotes double.
  public static func escape(_ field: String) -> String {
    if field.contains(",") || field.contains("\"") || field.contains("\n")
      || field.contains("\r")
    {
      return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
    return field
  }

  private static func row(_ fields: [String]) -> String {
    fields.map(escape).joined(separator: ",")
  }

  /// Calendar date as `YYYY-MM-DD` in UTC (stable across devices/locales).
  static func dayString(_ date: Date) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(secondsFromGMT: 0)
    f.dateFormat = "yyyy-MM-dd"
    return f.string(from: date)
  }

  /// Instant as canonical `YYYY-MM-DDTHH:mm:ss.sssZ` (matches the v2 envelope
  /// clock so exports sort the same way the relay does).
  static func instantString(_ date: Date) -> String {
    SyncEngine.v2ISO.string(from: date)
  }

  /// Minor units → `dollars.cents` with exactly two decimals, sign-aware
  /// (spreadsheet-safe; never locale-grouped).
  static func dollars(cents: Int) -> String {
    let sign = cents < 0 ? "-" : ""
    let abs = Int64(cents.magnitude)
    return "\(sign)\(abs / 100).\(String(format: "%02d", abs % 100))"
  }

  /// Full ledger for one month: every alive + trashed row (trashed rows keep
  /// their `deleted_at` so the export never silently drops history).
  /// Split children fan out as one row per child (`split_of` names the
  /// parent); the parent row itself is skipped when split so amounts never
  /// double-count.
  public static func ledgerCSV(
    monthKey: String,
    transactions: [BudgetTransaction],
    categoryNames: [UUID: String],
    accountNames: [UUID: String]
  ) -> String {
    var lines = [
      row([
        "month", "id", "date", "payee", "category", "amount_cents",
        "amount_dollars", "account", "cleared", "note", "check_number",
        "is_transfer", "is_opening_balance", "deleted_at", "split_of",
        "updated_at",
      ])
    ]
    let sorted = transactions.sorted {
      if $0.date != $1.date { return $0.date < $1.date }
      return $0.id.uuidString < $1.id.uuidString
    }
    for tx in sorted {
      let trashed = tx.deletedAt.map(instantString) ?? ""
      if let splits = tx.splits, !splits.isEmpty {
        for split in splits {
          lines.append(
            row([
              monthKey, tx.id.uuidString, dayString(tx.date), tx.payee,
              split.categoryID.flatMap { categoryNames[$0] } ?? "", "\(split.amountCents)",
              dollars(cents: split.amountCents),
              tx.accountID.flatMap { accountNames[$0] } ?? "",
              tx.cleared ? "true" : "false", split.note, tx.checkNumber ?? "",
              tx.transferID == nil ? "false" : "true",
              tx.isOpeningBalance ? "true" : "false", trashed,
              tx.id.uuidString, instantString(tx.updatedAt),
            ]))
        }
        continue
      }
      lines.append(
        row([
          monthKey, tx.id.uuidString, dayString(tx.date), tx.payee,
          tx.categoryID.flatMap { categoryNames[$0] } ?? "", "\(tx.amountCents)",
          dollars(cents: tx.amountCents),
          tx.accountID.flatMap { accountNames[$0] } ?? "",
          tx.cleared ? "true" : "false", tx.note, tx.checkNumber ?? "",
          tx.transferID == nil ? "false" : "true",
          tx.isOpeningBalance ? "true" : "false", trashed, "",
          instantString(tx.updatedAt),
        ]))
    }
    return lines.joined(separator: "\n") + "\n"
  }

  /// Envelope plan for one month: one row per category with its group, plan,
  /// spend and remainder.
  public static func envelopesCSV(monthKey: String, groups: [CategoryGroup]) -> String {
    var lines = [
      row([
        "month", "group", "category", "planned_cents", "planned_dollars",
        "spent_cents", "spent_dollars", "remaining_cents", "remaining_dollars",
        "carryover", "hidden",
      ])
    ]
    for group in groups {
      for category in group.categories {
        let remaining = category.planned - category.spent
        lines.append(
          row([
            monthKey, group.name, category.name, "\(category.planned)",
            dollars(cents: category.planned), "\(category.spent)",
            dollars(cents: category.spent), "\(remaining)",
            dollars(cents: remaining),
            category.carryover ? "true" : "false",
            category.isHidden ? "true" : "false",
          ]))
      }
    }
    return lines.joined(separator: "\n") + "\n"
  }

  /// Stage `content` for the share sheet: a uniquely-named file in the temp
  /// dir (never in the household directory, never synced).
  public static func writeTempFile(named name: String, content: String) throws -> URL {
    let safe = name.replacingOccurrences(of: "[^A-Za-z0-9._-]+", with: "_", options: .regularExpression)
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(UUID().uuidString)-\(safe)")
    try content.write(to: url, atomically: true, encoding: .utf8)
    return url
  }
}
