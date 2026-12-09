import Foundation
import SwiftUI

// MARK: - Waterfall sheets (plan 01 §§2, 5)
//
// One-tap auto-assign balancer + overspend cover. Both sheets are pure views
// over already-computed math (`EnvelopeMath.waterfall` / `coverSuggestions`):
// the caller owns the preview inputs and commits with
// `BudgetStore.applyWaterfall` / `coverAllOverspending` in one batch.
// New files only — no existing Budget views are modified.
//
// NOTE: the cover sheet here is `WaterfallOverspendCoverSheet`, not
// `OverspendCoverSheet` — the store-backed `OverspendCoverSheet(store:)`
// already lives in StructureSheets.swift and is the one MonthlyPlanView
// presents. Same feature, different wiring (pure inputs here).

// MARK: - Bucket display (single source of truth)

/// Balancer buckets in funding order — the single source of truth for bucket
/// display order. Mirrors the step order inside `EnvelopeMath.waterfall`
/// (overspent → ccUnderfunded → dueWeek → bills → targets → lastMonth →
/// average): if math gains a bucket, insert it here in the same position.
private let waterfallBucketsInFundingOrder: [EnvelopeMath.WaterfallBucket] = [
  .overspent, .ccUnderfunded, .dueWeek, .bills, .targets, .lastMonth, .average,
]

/// Bucket display title for the balancer preview.
private func waterfallBucketTitle(_ bucket: EnvelopeMath.WaterfallBucket) -> String {
  switch bucket {
  case .overspent: return "Catch up overspending"
  case .ccUnderfunded: return "Credit-card payments"
  case .dueWeek: return "Due this week"
  case .bills: return "Upcoming bills"
  case .targets: return "Targets"
  case .lastMonth: return "Last month's pace"
  case .average: return "Average spending"
  }
}

/// One preview row. The math model allows one category to appear under
/// several buckets ("one row per (category, bucket)" in `EnvelopeMath.take`),
/// so `categoryID` alone is NOT a unique row id — the composite
/// category+bucket is the row identity.
private struct WaterfallRow: Identifiable {
  var alloc: EnvelopeMath.WaterfallAllocation
  var id: String { "\(alloc.categoryID.uuidString)#\(alloc.bucket.rawValue)" }
}

/// Balancer sheet (plan 01 §2): preview diff before commit. Lists every
/// planned-money move grouped by waterfall bucket with the remaining
/// `To Assign` after apply; `Apply` commits the whole preview in one batch
/// (never overdraws — allocations are pre-capped to `available`).
public struct WaterfallBalancerSheet: View {
  @Environment(\.dismiss) private var dismiss

  public var available: Int
  public var allocations: [EnvelopeMath.WaterfallAllocation]
  public var names: [UUID: String]
  public var onApply: ([EnvelopeMath.WaterfallAllocation]) -> Void

  public init(
    available: Int,
    allocations: [EnvelopeMath.WaterfallAllocation],
    names: [UUID: String] = [:],
    onApply: @escaping ([EnvelopeMath.WaterfallAllocation]) -> Void = { _ in }
  ) {
    self.available = available
    self.allocations = allocations
    self.names = names
    self.onApply = onApply
  }

  private var appliedTotal: Int { allocations.reduce(0) { $0 + $1.amount } }
  private var leftover: Int { available - appliedTotal }
  private var envelopeCount: Int { Set(allocations.map(\.categoryID)).count }

  private var sections: [(EnvelopeMath.WaterfallBucket, [WaterfallRow])] {
    let rows = allocations.map(WaterfallRow.init)
    return waterfallBucketsInFundingOrder.compactMap { bucket in
      let matches = rows.filter { $0.alloc.bucket == bucket }
      return matches.isEmpty ? nil : (bucket, matches)
    }
  }

  private var leftoverAccessibilityLabel: String {
    leftover < 0
      ? "Left to assign after apply, over by \(Money.string(cents: -leftover))"
      : "Left to assign after apply, \(Money.string(cents: leftover))"
  }

  private func applyAndClose() {
    onApply(allocations)
    dismiss()
  }

  public var body: some View {
    NavigationStack {
      VStack(spacing: 0) {
        Text("\(Money.string(cents: available)) ready to place → \(Money.string(cents: appliedTotal)) planned")
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
          .padding(.horizontal)
          .padding(.top, 8)
        if allocations.isEmpty {
          // ContentUnavailableView needs iOS 17+; the deployment target is
          // iOS 17.0 (Package.swift / project.yml), so no #available gate.
          ContentUnavailableView(
            "Nothing to place",
            systemImage: "checkmark.circle",
            description: Text("Every dollar already has a job."))
          .padding(.top, 24)
          HStack {
            Text("Left to assign")
            Spacer()
            Text(Money.string(cents: available))
              .monospacedDigit()
          }
          .padding()
          .accessibilityElement(children: .combine)
          .accessibilityLabel("Left to assign, \(Money.string(cents: available))")
          Spacer()
        } else {
          List {
            ForEach(sections, id: \.0.rawValue) { bucket, rows in
              Section {
                ForEach(rows) { row in
                  HStack {
                    Text(names[row.alloc.categoryID] ?? "Category")
                      .lineLimit(2)
                    Spacer()
                    // "+" prefix is the non-color cue: green alone must never
                    // carry the meaning (a11y).
                    Text("+\(Money.string(cents: row.alloc.amount))")
                      .monospacedDigit()
                      .lineLimit(1)
                      .layoutPriority(1)
                      .foregroundStyle(.green)
                  }
                  .accessibilityElement(children: .combine)
                  .accessibilityLabel(
                    "\(names[row.alloc.categoryID] ?? "Category"), plus \(Money.string(cents: row.alloc.amount))")
                }
              } header: {
                HStack {
                  Text(waterfallBucketTitle(bucket))
                  Spacer()
                  Text("+\(Money.string(cents: rows.reduce(0) { $0 + $1.alloc.amount }))")
                    .monospacedDigit()
                }
              }
            }
            Section {
              HStack {
                Text("Left to assign after apply")
                Spacer()
                Text(Money.string(cents: leftover))
                  .monospacedDigit()
                  .foregroundStyle(leftover < 0 ? .red : .secondary)
              }
              .accessibilityElement(children: .combine)
              .accessibilityLabel(leftoverAccessibilityLabel)
              if leftover < 0 {
                // Text + icon cue alongside the red color (never color alone).
                Label(
                  "Over by \(Money.string(cents: -leftover)) — allocations were capped to what was available.",
                  systemImage: "exclamationmark.triangle"
                )
                .font(.footnote)
                .foregroundStyle(.red)
              } else {
                // Leftover is not auto-placed anywhere — say where it goes.
                Text("Stays in To Assign until you place it.")
                  .font(.footnote)
                  .foregroundStyle(.secondary)
              }
            }
          }
          #if os(iOS)
            .listStyle(.insetGrouped)
          #endif
        }
        VStack(spacing: 4) {
          Button("Apply \(Money.string(cents: appliedTotal)) · \(envelopeCount) envelopes") {
            applyAndClose()
          }
          .buttonStyle(.borderedProminent)
          .disabled(allocations.isEmpty)
          .accessibilityHint("Moves money into \(envelopeCount) envelopes in one batch")
          Text("Moves money in one batch — re-edit planned amounts to change it.")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        .padding()
      }
      .navigationTitle("Auto-assign")
      .toolbar {
        // Explicit close: when the list is empty Apply is disabled, so
        // Cancel is the way out.
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Apply") { applyAndClose() }
            .disabled(allocations.isEmpty)
            .accessibilityHint("Applies every planned move in one batch")
        }
      }
    }
  }
}

/// Overspend sheet (plan 01 §5): "Cover from leftovers". Lists each suggested
/// move (lowest-priority funded source first); one tap applies them all in a
/// single batch. Never scolding — "adjust or roll over".
///
/// Partial-cover disclosure: the math only covers what leftovers allow, so
/// when money runs out the remainder stays overspent. That remainder is
/// surfaced via `uncoveredTotal` (hole − covered, caller-computed) and a
/// footnote — the button never promises "Cover all".
public struct WaterfallOverspendCoverSheet: View {
  @Environment(\.dismiss) private var dismiss

  public var moves: [EnvelopeMath.CoverMove]
  public var names: [UUID: String]
  public var uncoveredTotal: Int
  public var onApply: ([EnvelopeMath.CoverMove]) -> Void

  public init(
    moves: [EnvelopeMath.CoverMove],
    names: [UUID: String] = [:],
    uncoveredTotal: Int = 0,
    onApply: @escaping ([EnvelopeMath.CoverMove]) -> Void = { _ in }
  ) {
    self.moves = moves
    self.names = names
    self.uncoveredTotal = uncoveredTotal
    self.onApply = onApply
  }

  private var coveredTotal: Int { moves.reduce(0) { $0 + $1.amount } }

  private func applyAndClose() {
    onApply(moves)
    dismiss()
  }

  public var body: some View {
    NavigationStack {
      VStack(spacing: 0) {
        Text(
          moves.isEmpty
            ? "Nothing overspent — every envelope is on track."
            : "\(Money.string(cents: coveredTotal)) over — adjust or roll over?"
        )
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .padding(.horizontal)
        .padding(.top, 8)
        if moves.isEmpty {
          // ContentUnavailableView needs iOS 17+; the deployment target is
          // iOS 17.0 (Package.swift / project.yml), so no #available gate.
          ContentUnavailableView(
            "All clear",
            systemImage: "checkmark.circle",
            description: Text("No envelope is over plan."))
          Spacer()
        } else {
          List {
            // Enumerated ids: duplicate (from, to, amount) triples would
            // share one `\.self` id, so the index keeps rows unique.
            ForEach(Array(moves.enumerated()), id: \.offset) { _, move in
              HStack {
                // Icon cue alongside color: the destination envelope is over
                // plan (never color alone).
                Image(systemName: "exclamationmark.triangle")
                  .foregroundStyle(.orange)
                  .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                  Text(names[move.to] ?? "Overspent")
                    .font(.body)
                    .lineLimit(2)
                  Text("from \(names[move.from] ?? "Leftovers")")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                Spacer()
                // "+" prefix standardizes inbound amounts across sheets.
                Text("+\(Money.string(cents: move.amount))")
                  .monospacedDigit()
                  .lineLimit(1)
                  .layoutPriority(1)
              }
              .accessibilityElement(children: .combine)
              .accessibilityLabel(
                "Cover \(names[move.to] ?? "overspent") with \(Money.string(cents: move.amount)) from \(names[move.from] ?? "leftovers")")
            }
            if uncoveredTotal > 0 {
              Section {
                Label(
                  "Still overspent after cover: \(Money.string(cents: uncoveredTotal))",
                  systemImage: "exclamationmark.triangle"
                )
                .font(.footnote)
                .foregroundStyle(.orange)
                .accessibilityLabel(
                  "Still overspent after cover: \(Money.string(cents: uncoveredTotal)). Remaining stays overspent.")
              }
            }
            Section {
              Text("Covers what leftovers allow — anything left stays overspent.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
          }
          #if os(iOS)
            .listStyle(.insetGrouped)
          #endif
        }
        VStack(spacing: 4) {
          Button("Cover \(Money.string(cents: coveredTotal)) · \(moves.count) moves") {
            applyAndClose()
          }
          .buttonStyle(.borderedProminent)
          .disabled(moves.isEmpty)
          .accessibilityHint("Covers overspending from leftovers in one batch; anything left stays overspent")
          Text("Moves money in one batch — re-edit planned amounts to change it.")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        .padding()
      }
      .navigationTitle("Cover overspending")
      .toolbar {
        // Explicit close: when the list is empty Cover is disabled, so
        // Cancel is the way out.
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Cover") { applyAndClose() }
            .disabled(moves.isEmpty)
            .accessibilityHint("Covers overspending from leftovers in one batch")
        }
      }
    }
  }
}

// NOTE: `CoverMove: Hashable` lives here — Models.swift declares only
// Codable/Equatable for CoverMove and is frozen to this task, so the
// conformance stays local to this file. If Models.swift ever gains
// Hashable, delete this extension.
extension EnvelopeMath.CoverMove: Hashable {
  public func hash(into hasher: inout Hasher) {
    hasher.combine(from)
    hasher.combine(to)
    hasher.combine(amount)
  }
}

// MARK: - Sample data (previews + screenshot host)

/// Deterministic sample month for previews/screenshots: one overspent
/// envelope, one due-week target, one plain target, one bill, and two
/// healthy donors.
public enum WaterfallSampleData {
  public static let overID = UUID()
  public static let dueID = UUID()
  public static let targetID = UUID()
  public static let billID = UUID()
  public static let calmID = UUID()
  public static let keepID = UUID()

  public static var month: BudgetMonth {
    BudgetMonth(
      monthKey: "2026-12",
      plannedIncome: 200_000,
      groups: [CategoryGroup(name: "Everyday", categories: [
        BudgetCategory(id: overID, name: "Groceries", planned: 40_000, spent: 52_000),
        BudgetCategory(id: dueID, name: "Car insurance", planned: 6_000, spent: 0),
        BudgetCategory(id: targetID, name: "Emergency fund", planned: 10_000, spent: 0),
        BudgetCategory(id: billID, name: "Electric", planned: 0, spent: 0),
        BudgetCategory(id: calmID, name: "Dining out", planned: 20_000, spent: 5_000),
        BudgetCategory(id: keepID, name: "Vacation", planned: 30_000, spent: 2_000),
      ])])
  }

  public static var names: [UUID: String] {
    [overID: "Groceries", dueID: "Car insurance", targetID: "Emergency fund",
     billID: "Electric", calmID: "Dining out", keepID: "Vacation"]
  }

  public static var needs: [TargetNeed] {
    [TargetNeed(
      categoryID: dueID, needThisMonth: 12_000, funded: 6_000,
      dueLabel: "in 3d", priority: 3, dueWithinWeek: true),
     TargetNeed(
      categoryID: targetID, needThisMonth: 15_000, funded: 10_000,
      dueLabel: "", priority: 2)]
  }

  public static var allocations: [EnvelopeMath.WaterfallAllocation] {
    EnvelopeMath.waterfall(
      month: month, needs: needs,
      scheduledBills: [billID: 8_500],
      lastMonthAssigned: [calmID: 18_000],
      averageSpent: [keepID: 12_000],
      available: 94_000)
  }

  public static var moves: [EnvelopeMath.CoverMove] {
    EnvelopeMath.coverSuggestions(month: month, priority: [keepID: 5])
  }
}

#Preview("Balancer") {
  WaterfallBalancerSheet(
    available: 94_000,
    allocations: WaterfallSampleData.allocations,
    names: WaterfallSampleData.names)
}

#Preview("Overspend") {
  WaterfallOverspendCoverSheet(
    moves: WaterfallSampleData.moves,
    names: WaterfallSampleData.names)
}

#Preview("Overspend (partial)") {
  WaterfallOverspendCoverSheet(
    moves: WaterfallSampleData.moves,
    names: WaterfallSampleData.names,
    uncoveredTotal: 3_000)
}
