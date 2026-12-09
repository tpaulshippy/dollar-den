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
/// map it onto `QuickAddSheet(presetPayee:presetCents:)`. Codable so the
/// inbox can mirror it through shared defaults for out-of-process staging.
public struct LogCoffeeRequest: Codable {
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
///
/// Out-of-process note: `LogCoffeeIntent` runs with `openAppWhenRun = true`,
/// so it normally executes in-app and the in-memory slot suffices. As
/// belt-and-suspenders, `post` also mirrors the payload to the shared App
/// Group defaults (`DollarDenGroups.sharedDefaults`, same transport as
/// `QuickAddInbox`) and `claim` drains that mirror when memory is empty —
/// so a payload staged from another process is never stranded.
/// TODO: remove the mirror once the App Group + entitlement provisioning
/// lands and cross-process delivery is verified end-to-end (see AppGroups.swift).
public final class QuickAddLaunchInbox {
  private static let lock = NSLock()
  private static var pending: LogCoffeeRequest?
  /// Shared-defaults mirror key (single newest request, matching memory).
  private static let mirrorKey = "dd.quickAddLaunchRequest.v1"

  private static var mirrorDefaults: UserDefaults { DollarDenGroups.sharedDefaults }

  public static func post(_ request: LogCoffeeRequest) {
    lock.lock()
    pending = request
    lock.unlock()
    if let data = try? JSONEncoder().encode(request) {
      mirrorDefaults.set(data, forKey: mirrorKey)
    }
    NotificationCenter.default.post(name: .quickAddRequested, object: nil)
  }

  /// Take the pending request, if any. Exactly-once: the first claim wins.
  /// Falls back to the shared-defaults mirror (then clears it) for payloads
  /// staged out-of-process.
  public static func claim() -> LogCoffeeRequest? {
    lock.lock()
    defer { lock.unlock() }
    if let request = pending {
      pending = nil
      mirrorDefaults.removeObject(forKey: mirrorKey)
      return request
    }
    guard let data = mirrorDefaults.data(forKey: mirrorKey),
      let request = try? JSONDecoder().decode(LogCoffeeRequest.self, from: data)
    else { return nil }
    mirrorDefaults.removeObject(forKey: mirrorKey)
    return request
  }

  /// Test-only reset so suites never leak staged requests into each other.
  public static func resetForTesting() {
    lock.lock()
    pending = nil
    lock.unlock()
    mirrorDefaults.removeObject(forKey: mirrorKey)
  }
}

// MARK: - Pure helpers (tested in QuickAddTests)
// (Keypad / legacy category-order / envelope-win / reduce-motion helpers and
// the confetti view were deleted: zero production call sites — the live
// quick-add path uses the locale-aware keypad in EntrySheets plus
// `recentCategoryOrder`, with the win check inline in `QuickAddSheet.save`.)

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
        .lineLimit(1)
        .truncationMode(.tail)
      Spacer()
      Button("Undo", action: onUndo)
        .font(.footnote.bold())
        .frame(minHeight: 44)
        .contentShape(Rectangle())
      Button {
        onDismiss()
      } label: {
        Image(systemName: "xmark")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      .buttonStyle(.plain)
      .frame(minWidth: 44, minHeight: 44)
      .contentShape(Rectangle())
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
// (ConfettiBurst deleted with the other dead helpers above: zero production
// call sites — the win state is a static banner, Reduce Motion safe by
// construction.)
