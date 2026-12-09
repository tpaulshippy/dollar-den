import Foundation
import SwiftUI

#if canImport(UIKit)
  import UIKit
#endif

// MARK: - Quick-add launch transport (plan 03, micro-interaction 1 + 2)
//
// Home quick actions and the LogCoffee Siri intent call
// `QuickAddLaunchInbox.post`:
// the payload is retained (cold-start safe) and a wake notification is posted.
// Each quick-add host (Today / Budget / Track) claims in its wake handler and
// on appear — but only when its own tab is selected, so exactly one host
// presents and hidden tabs never arm stale sheets. `claim` single-takes: the
// first claim wins, later callers get nil. No Budget-math changes — this file
// is entry UI only.

public extension Notification.Name {
  /// Wake signal: a quick-add request is (or may be) waiting in the inbox.
  /// Hosts must `QuickAddLaunchInbox.claim()` — never assume a payload exists.
  static let quickAddRequested = Notification.Name("dd.quickAddRequested")
}

/// Prefill payload for Siri / quick-action launches. Pure value — the hosts
/// map it onto `QuickAddSheet(presetPayee:presetCents:)`.
public struct LogCoffeeRequest {
  public var payee: String
  public var cents: Int?
  public init(payee: String = "Coffee", cents: Int? = nil) {
    self.payee = payee
    self.cents = cents
  }
}

/// Single-claim inbox for quick-add launches (fixes fan-out + cold-start
/// loss): `post` retains the newest request and wakes hosts; `claim` takes it
/// exactly once (first claimer wins, later claims return nil). Lock-guarded —
/// posts can arrive from intent/extension contexts. Covered by QuickAddTests.
public final class QuickAddLaunchInbox {
  private static let lock = NSLock()
  private static var pending: LogCoffeeRequest?

  public static func post(_ request: LogCoffeeRequest) {
    lock.lock()
    pending = request
    lock.unlock()
    NotificationCenter.default.post(name: .quickAddRequested, object: nil)
  }

  /// Take the pending request, if any. Exactly-once: the first claim wins.
  public static func claim() -> LogCoffeeRequest? {
    lock.lock()
    defer { lock.unlock() }
    let request = pending
    pending = nil
    return request
  }

  /// Test-only reset so suites never leak staged requests into each other.
  public static func resetForTesting() {
    lock.lock()
    pending = nil
    lock.unlock()
  }
}

// MARK: - Pure helpers (tested in QuickAddTests)

/// Keypad state is a cents digit-string (`"0"` = $0.00). Appending shifts the
/// decimal left — Dime-style: every tap is one digit, no locale parsing while
/// typing. Display goes through `Money.string` (currency-aware). Caps at
/// `maxAmountCents`; overflow and blank keys are ignored.
public func quickAddKeypadAppend(current: String, key: String) -> String {
  if key == "<" {
    let dropped = String(current.dropLast())
    return dropped.isEmpty ? "0" : dropped
  }
  let digits: String
  switch key {
  case "0", "1", "2", "3", "4", "5", "6", "7", "8", "9": digits = key
  case "00": digits = "00"
  default: return current
  }
  let base = current == "0" ? "" : current
  let next = base + digits
  // Keep the string short enough to parse as cents (cap + leading-zero trim).
  let trimmed = String(next.drop(while: { $0 == "0" }))
  let candidate = trimmed.isEmpty ? "0" : trimmed
  guard candidate.count <= 11, let value = Int(candidate), value <= maxAmountCents else {
    return current
  }
  return candidate
}

/// Recency ordering for the category grid (plan 03: recents-ordered). Expense
/// categories most recently spent in `transactions` (split children count for
/// their own category) come first; never-used categories keep their plan
/// order afterwards. Stable and deterministic for tests.
public func quickAddCategoryOrder(
  categoryIDs: [UUID], transactions: [BudgetTransaction]
) -> [UUID] {
  var lastSeen: [UUID: Date] = [:]
  var lastID: [UUID: String] = [:]
  for tx in transactions {
    let refs: [(UUID?, Date, String)] = {
      if let splits = tx.splits, !splits.isEmpty {
        return splits.map { ($0.categoryID, tx.date, tx.id.uuidString) }
      }
      return [(tx.categoryID, tx.date, tx.id.uuidString)]
    }()
    for (id, date, tie) in refs {
      guard let id else { continue }
      if let prev = lastSeen[id] {
        if date > prev || (date == prev && tie > (lastID[id] ?? "")) {
          lastSeen[id] = date
          lastID[id] = tie
        }
      } else {
        lastSeen[id] = date
        lastID[id] = tie
      }
    }
  }
  let used = categoryIDs.filter { lastSeen[$0] != nil }.sorted { a, b in
    let da = lastSeen[a]!, db = lastSeen[b]!
    if da != db { return da > db }
    return (lastID[a] ?? "") > (lastID[b] ?? "")
  }
  let unused = categoryIDs.filter { lastSeen[$0] == nil }
  return used + unused
}

/// Envelope-win check for the celebration (micro-interaction 8): the save
/// leaves the category within budget when the pre-save `remaining` covers the
/// new spend. The caller shows confetti + success haptic only on `true`;
/// Reduce Motion callers skip the animation and show the static win state.
public func quickAddEnvelopeWin(remainingBefore: Int, addedCents: Int) -> Bool {
  remainingBefore - addedCents >= 0
}

/// Reduce Motion gate for the celebration. No-ops off-iOS (macOS previews /
/// screenshot renderer treat motion as allowed unless the test opts out).
public func quickAddReduceMotion() -> Bool {
  #if canImport(UIKit)
    return UIAccessibility.isReduceMotionEnabled
  #else
    return false
  #endif
}

// MARK: - Single-row undo banner

/// Undo banner for one swipe-to-delete (Track rows): restores exactly the
/// trashed row. Mirrors `BulkUndoBanner` copy so the two never disagree.
public struct SingleUndoBanner: View {
  public var message: String
  public var onUndo: () -> Void
  public var onDismiss: () -> Void

  public init(message: String, onUndo: @escaping () -> Void, onDismiss: @escaping () -> Void) {
    self.message = message
    self.onUndo = onUndo
    self.onDismiss = onDismiss
  }

  public var body: some View {
    HStack {
      Text(message)
        .font(.footnote)
      Spacer()
      Button("Undo", action: onUndo)
        .font(.footnote.bold())
      Button {
        onDismiss()
      } label: {
        Image(systemName: "xmark")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Dismiss")
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.secondary.opacity(0.12))
    )
    // No `.combine` here (or on BulkUndoBanner): the Undo and Dismiss
    // buttons must stay separately reachable for VoiceOver.
  }
}

// MARK: - Confetti

/// Lightweight confetti burst (no third-party): a deterministic scatter of
/// tinted dots that pops once on appear. When Reduce Motion is on the caller
/// renders the static win glyph instead — never animate here.
public struct ConfettiBurst: View {
  public var seed: Int

  public init(seed: Int = 0) {
    self.seed = seed
  }

  private var dots: [(x: Double, y: Double, color: Color, size: Double)] {
    let palette: [Color] = [.green, .blue, .orange, .pink, .yellow, .purple]
    var rng = UInt64(seed == 0 ? 42 : seed)
    func next() -> Double {
      rng = rng &* 6364136223846793005 &+ 1442695040888963407
      return Double((rng >> 33) & 0xFFFF) / Double(0xFFFF)
    }
    return (0..<28).map { i in
      (
        x: next() * 220 - 110,
        y: -next() * 120 - 10,
        color: palette[i % palette.count],
        size: 5 + next() * 6
      )
    }
  }

  public var body: some View {
    ZStack {
      ForEach(0..<dots.count, id: \.self) { i in
        Circle()
          .fill(dots[i].color)
          .frame(width: dots[i].size, height: dots[i].size)
          .offset(x: dots[i].x, y: dots[i].y)
          .opacity(0.9)
          .accessibilityHidden(true)
      }
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}
