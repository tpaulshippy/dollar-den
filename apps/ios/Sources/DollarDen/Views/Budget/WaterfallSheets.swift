import Foundation
import SwiftUI

// MARK: - Waterfall sheets (plan 01 §§2, 5)
//
// One-tap auto-assign balancer + overspend cover-all. Both sheets are pure
// views over already-computed math (`EnvelopeMath.waterfall` /
// `coverSuggestions`): the caller owns the preview inputs and commits with
// `BudgetStore.applyWaterfall` / `coverAllOverspending` in one batch.
// New files only — no existing Budget views are modified.

/// Bucket display order for the balancer preview (matches funding order).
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

private func waterfallBucketOrder(_ bucket: EnvelopeMath.WaterfallBucket) -> Int {
  switch bucket {
  case .overspent: return 0
  case .ccUnderfunded: return 1
  case .dueWeek: return 2
  case .bills: return 3
  case .targets: return 4
  case .lastMonth: return 5
  case .average: return 6
  }
}

/// Balancer sheet (plan 01 §2): preview diff before commit. Lists every
/// planned-money move grouped by waterfall bucket with the remaining
/// `To Assign` after apply; `Apply` commits the whole preview in one batch
/// (never overdraws — allocations are pre-capped to `available`).
public struct WaterfallBalancerSheet: View {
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

  private var sections: [(EnvelopeMath.WaterfallBucket, [EnvelopeMath.WaterfallAllocation])] {
    let grouped = Dictionary(grouping: allocations, by: \.bucket)
    return grouped.keys.sorted(by: { waterfallBucketOrder($0) < waterfallBucketOrder($1) })
      .map { ($0, grouped[$0] ?? []) }
  }

  public var body: some View {
    VStack(spacing: 0) {
      VStack(spacing: 4) {
        Text("Auto-assign")
          .font(.headline)
          .accessibilityAddTraits(.isHeader)
        Text("\(Money.string(cents: available)) ready to place → \(Money.string(cents: appliedTotal)) planned")
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
      }
      .padding()
      if allocations.isEmpty {
        ContentUnavailableView(
          "Nothing to place",
          systemImage: "checkmark.circle",
          description: Text("Every dollar already has a job."))
      } else {
        List {
          ForEach(sections, id: \.0) { bucket, rows in
            Section(waterfallBucketTitle(bucket)) {
              ForEach(rows, id: \.categoryID) { alloc in
                HStack {
                  Text(names[alloc.categoryID] ?? "Category")
                  Spacer()
                  Text("+\(Money.string(cents: alloc.amount))")
                    .monospacedDigit()
                    .foregroundStyle(.green)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(
                  "\(names[alloc.categoryID] ?? "Category"), plus \(Money.string(cents: alloc.amount))")
              }
            }
          }
          Section {
            HStack {
              Text("Left to assign after apply")
              Spacer()
              Text(Money.string(cents: available - appliedTotal))
                .monospacedDigit()
                .foregroundStyle(available - appliedTotal < 0 ? .red : .secondary)
            }
            .accessibilityElement(children: .combine)
          }
        }
        #if os(iOS)
          .listStyle(.insetGrouped)
        #endif
      }
      Button("Apply \(Money.string(cents: appliedTotal))") {
        onApply(allocations)
      }
      .buttonStyle(.borderedProminent)
      .disabled(allocations.isEmpty)
      .padding()
    }
  }
}

/// Overspend sheet (plan 01 §5): "Cover all from leftovers". Lists each
/// suggested move (lowest-priority funded source first); one tap applies
/// them all in a single batch. Never scolding — "adjust or roll over".
public struct OverspendCoverSheet: View {
  public var moves: [EnvelopeMath.CoverMove]
  public var names: [UUID: String]
  public var onApply: ([EnvelopeMath.CoverMove]) -> Void

  public init(
    moves: [EnvelopeMath.CoverMove],
    names: [UUID: String] = [:],
    onApply: @escaping ([EnvelopeMath.CoverMove]) -> Void = { _ in }
  ) {
    self.moves = moves
    self.names = names
    self.onApply = onApply
  }

  private var coveredTotal: Int { moves.reduce(0) { $0 + $1.amount } }

  public var body: some View {
    VStack(spacing: 0) {
      VStack(spacing: 4) {
        Text("Cover overspending")
          .font(.headline)
          .accessibilityAddTraits(.isHeader)
        Text(
          moves.isEmpty
            ? "Nothing overspent — every envelope is on track."
            : "\(Money.string(cents: coveredTotal)) over — adjust or roll over?"
        )
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
      }
      .padding()
      if moves.isEmpty {
        ContentUnavailableView(
          "All clear",
          systemImage: "checkmark.circle",
          description: Text("No envelope is over plan."))
      } else {
        List(moves, id: \.self) { move in
          HStack {
            VStack(alignment: .leading, spacing: 2) {
              Text(names[move.to] ?? "Overspent")
                .font(.body)
              Text("from \(names[move.from] ?? "Leftovers")")
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Text(Money.string(cents: move.amount))
              .monospacedDigit()
          }
          .accessibilityElement(children: .combine)
          .accessibilityLabel(
            "Cover \(names[move.to] ?? "overspent") with \(Money.string(cents: move.amount)) from \(names[move.from] ?? "leftovers")")
        }
        #if os(iOS)
          .listStyle(.insetGrouped)
        #endif
      }
      Button("Cover all (\(Money.string(cents: coveredTotal)))") {
        onApply(moves)
      }
      .buttonStyle(.borderedProminent)
      .disabled(moves.isEmpty)
      .padding()
    }
  }
}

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
  public static let overID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
  public static let dueID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
  public static let targetID = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
  public static let billID = UUID(uuidString: "44444444-4444-4444-4444-444444444444")!
  public static let calmID = UUID(uuidString: "55555555-5555-5555-5555-555555555555")!
  public static let keepID = UUID(uuidString: "66666666-6666-6666-6666-666666666666")!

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
  OverspendCoverSheet(
    moves: WaterfallSampleData.moves,
    names: WaterfallSampleData.names)
}
