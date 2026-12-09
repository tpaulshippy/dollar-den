import Foundation
import SwiftUI

// MARK: - Trust kits (Lane D: trust-empty-error)
//
// Shared empty + error surfaces so every tab fails calmly and never leaks
// raw system text. Presentation-only: no store, sync, or math changes —
// callers pass already-derived values and closures that present their
// existing sheets/flows.

// MARK: Empty state

/// Calm centered empty state: icon + title + message + up to two actions.
/// Used by Budget (no plan yet), Accounts (no accounts), and anywhere a list
/// would otherwise render blank. `prominentAction` gives the primary action
/// a bordered-prominent CTA for single-action first-run surfaces. Buttons
/// carry no accessibility hint: the message stop already said it.
public struct EmptyState: View {
  public var icon: String
  public var title: String
  public var message: String
  public var actionTitle: String?
  public var onAction: (() -> Void)?
  public var actionIcon: String
  public var prominentAction: Bool
  public var secondaryActionTitle: String?
  public var onSecondaryAction: (() -> Void)?
  public var secondaryActionIcon: String

  public init(
    icon: String, title: String, message: String,
    actionTitle: String? = nil, onAction: (() -> Void)? = nil,
    actionIcon: String = "plus.circle", prominentAction: Bool = false,
    secondaryActionTitle: String? = nil, onSecondaryAction: (() -> Void)? = nil,
    secondaryActionIcon: String = "folder.badge.plus"
  ) {
    self.icon = icon
    self.title = title
    self.message = message
    self.actionTitle = actionTitle
    self.onAction = onAction
    self.actionIcon = actionIcon
    self.prominentAction = prominentAction
    self.secondaryActionTitle = secondaryActionTitle
    self.onSecondaryAction = onSecondaryAction
    self.secondaryActionIcon = secondaryActionIcon
  }

  private var hasPrimaryAction: Bool { actionTitle != nil && onAction != nil }
  private var hasSecondaryAction: Bool {
    secondaryActionTitle != nil && onSecondaryAction != nil
  }

  public var body: some View {
    VStack(spacing: 10) {
      Image(systemName: icon)
        .font(.largeTitle)
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)
      Text(title)
        .font(.headline)
        .multilineTextAlignment(.center)
      Text(message)
        .font(.footnote)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
      if hasPrimaryAction || hasSecondaryAction {
        HStack(spacing: 20) {
          if let actionTitle, let onAction {
            if prominentAction {
              Button(action: onAction) {
                Label(actionTitle, systemImage: actionIcon)
                  .frame(minHeight: 44)
                  .contentShape(Rectangle())
              }
              .buttonStyle(.borderedProminent)
            } else {
              Button(action: onAction) {
                Label(actionTitle, systemImage: actionIcon)
                  .frame(minHeight: 44)
                  .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .foregroundStyle(.green)
            }
          }
          if let secondaryActionTitle, let onSecondaryAction {
            Button(action: onSecondaryAction) {
              Label(secondaryActionTitle, systemImage: secondaryActionIcon)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.green)
          }
        }
        .font(.footnote.bold())
        .padding(.top, 4)
      }
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 24)
    .padding(.horizontal)
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.secondary.opacity(0.12))
    )
    // Contain, never combine: action buttons must stay separately
    // activatable for VoiceOver (main's inline empty states used 44pt
    // separate button targets; the kit preserves that standard).
    .accessibilityElement(children: .contain)
  }
}

// MARK: Error state

/// Calm inline error: what happened in plain words, what to do next, and a
/// retry affordance. Takes ONLY pre-sanitized copy — see `FriendlyError`.
/// Never renders a raw `Error` or `localizedDescription` directly.
public struct ErrorState: View {
  public var message: String
  public var retryTitle: String
  public var onRetry: (() -> Void)?
  public var onDismiss: (() -> Void)?

  public init(
    message: String, retryTitle: String = "Try again",
    onRetry: (() -> Void)? = nil, onDismiss: (() -> Void)? = nil
  ) {
    self.message = message
    self.retryTitle = retryTitle
    self.onRetry = onRetry
    self.onDismiss = onDismiss
  }

  public var body: some View {
    HStack(alignment: .top, spacing: 8) {
      Image(systemName: "exclamationmark.triangle")
        .foregroundStyle(.orange)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 6) {
        if !message.hasPrefix("Something didn't load") {
          Text("Something didn't load")
            .font(.footnote.bold())
            .foregroundStyle(.primary)
        }
        Text(message)
          .font(.footnote)
          .foregroundStyle(.secondary)
        if let onRetry {
          Button(retryTitle, action: onRetry)
            .font(.footnote.bold())
            .buttonStyle(.plain)
            .foregroundStyle(.blue)
            .frame(minHeight: 44)
        }
      }
      Spacer()
      if let onDismiss {
        Button(action: onDismiss) {
          Image(systemName: "xmark")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Dismiss error")
      }
    }
    .padding()
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color.orange.opacity(0.12))
    )
    // Contain, never combine: Retry/Dismiss stay separately activatable.
    .accessibilityElement(children: .contain)
  }
}

// MARK: Friendly error copy

/// Funnel for user-facing failure copy at presentation surfaces that map
/// typed errors or sanitize stored strings, so raw system text — file
/// names, errno strings, HTTP bodies — never reaches the screen.
///
/// Two entry points:
/// - `message(for:)`: typed `Error` → calm sentence (delegates to the
///   engine mapper — see below).
/// - `sanitize(_:)`: stored/legacy strings → calm sentence. Fail-closed:
///   input is returned ONLY on an exact allowlist match (complete fixed
///   strings this app itself produces) or an anchored full-string pattern;
///   anything carrying system detail collapses to a fixed generic.
///   Prefix pass-through is deliberately not used — a string that merely
///   starts with friendly copy can smuggle detail after the prefix.
public enum FriendlyError {
  /// Complete fixed strings this app produces verbatim (engine-mapper
  /// outputs + sanitize's own outputs). Matched exactly, never by prefix.
  static let exactSafe: Set<String> = [
    // SyncEngine.mappedSyncMessage outputs
    "Sync already in progress — try again in a moment.",
    "Sync not enrolled for this household — open Devices and join with a fresh server code from the host.",
    "Sync paused: the server asked this device to sign in again. Re-enroll it from Devices, then try again.",
    "Sync paused: this device's clock is behind the server. Wait a few minutes and tap Sync now again — if it keeps failing, re-enroll the device.",
    "This device isn't set up for sync yet — open Devices to enroll it.",
    "Device clock looks wrong — check the date and time, then retry.",
    "The server sent a response this app could not understand.",
    "The server sent a corrupt message.",
    "Sync failed. Check your connection and try again.",
    // sanitize's own outputs (idempotence)
    "Something didn't load — try again. Your data is safe on this device.",
    "Couldn't load your saved data — your latest changes are still on this device. Try again.",
    "Sign-out didn't work — your session was kept. Try again.",
  ]

  /// Anchored full-string patterns for the engine mapper's two
  /// parameterized outputs (HTTP code, wipe counts).
  static let safePatterns: [NSRegularExpression] = [
    try! NSRegularExpression(
      pattern: #"^Sync failed \(HTTP \d+\)\. Check your connection and try again\.$"#),
    try! NSRegularExpression(
      pattern: #"^Wipe partly completed \(\d+ removed, \d+ left\)\. Run it again to finish the rest\.$"#),
  ]

  static func isSafe(_ text: String) -> Bool {
    if exactSafe.contains(text) { return true }
    let range = NSRange(text.startIndex..., in: text)
    return safePatterns.contains { $0.firstMatch(in: text, range: range) != nil }
  }

  /// Typed error → calm, actionable sentence. No technical detail.
  ///
  /// Delegates to `SyncEngine.mappedSyncMessage` — the engine's fixed-copy
  /// mapper (main PR17) that also drives the sync status row — so button
  /// feedback, status row, and every presentation surface share ONE source
  /// of sync copy and can never diverge. (Lane D originally mapped here;
  /// rebased onto main, the engine readback in Settings won and this funnel
  /// delegates to it.)
  public static func message(for error: Error) -> String {
    SyncEngine.mappedSyncMessage(for: error)
  }

  /// Stored/legacy string → user-safe sentence. Passes through only exact
  /// allowlisted copy (see `exactSafe`/`safePatterns`); collapses anything
  /// carrying system detail into a calm generic in fixed wording.
  public static func sanitize(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return "Something didn't load — try again. Your data is safe on this device." }
    if isSafe(trimmed) { return trimmed }
    let lower = trimmed.lowercased()
    if lower.contains("could not read") || lower.contains("couldn't load")
      || lower.contains(".json") || lower.contains("corrupt")
    {
      return
        "Couldn't load your saved data — your latest changes are still on this device. Try again."
    }
    if lower.contains("sync") {
      if lower.contains("not enrolled") || lower.contains("403") { return "Sync not enrolled for this household — open Devices and join with a fresh server code from the host." }
      if lower.contains("already") { return "Sync already in progress — try again in a moment." }
      if lower.contains("clock") || lower.contains("replay") || lower.contains("stranded") { return "Sync paused: this device's clock is behind the server. Wait a few minutes and tap Sync now again — if it keeps failing, re-enroll the device." }
      return "Sync failed. Check your connection and try again."
    }
    if lower.contains("sign-out") || lower.contains("sign out") || lower.contains("signout") {
      return "Sign-out didn't work — your session was kept. Try again."
    }
    return "Something didn't load — try again. Your data is safe on this device."
  }
}

/// Nearing-limit helper for the calm-by-default overspend card. Pure
/// derivation over already-loaded categories — no `EnvelopeMath` change, no
/// I/O. A category is "nearing" when it is visible (`isHidden` excluded —
/// hidden rows warn via their own section, not here), has a plan of at
/// least `minimumPlanCents` (default $10; below that the warning is
/// noise), isn't over yet, and has burned `threshold` (default 85%) or
/// more of it. Callers pass non-income categories (mirroring
/// `EnvelopeMath.overspentCategories`); an out-of-range threshold yields
/// no guidance rather than nonsense.
public enum SpendGuidance {
  public static func nearingLimit(
    _ categories: [BudgetCategory], threshold: Double = 0.85,
    minimumPlanCents: Int = 1_000
  ) -> [(category: BudgetCategory, percentUsed: Double)] {
    guard threshold > 0, threshold <= 1 else { return [] }
    return categories.compactMap { category in
      guard !category.isHidden, category.planned >= minimumPlanCents,
        !category.isOverspent
      else { return nil }
      let frac = Double(category.spent) / Double(category.planned)
      guard frac >= threshold else { return nil }
      return (category, frac)
    }
    .sorted { $0.percentUsed > $1.percentUsed }
  }
}

// MARK: Shared calm copy

/// One home for the Settings / Devices / Accounts wording so the copy pass
/// stays consistent. Plain strings — no logic.
public enum TrustCopy {
  public static let syncFootnote =
    "Your budget lives on this device — sync just shares it with your other devices."
  public static let accountsEmptyTitle = "Track where your money lives"
  public static let accountsEmptyMessage =
    "Add your checking, savings, or cash — balances update automatically with every transaction."
  public static let devicesInviteNote =
    "Link another one of your devices. The code holds the key to your budget — anyone who scans it can read everything. Only share it with a device you own."
  /// Settings-row reassurance (the enrollment sheet carries the fuller
  /// warning above; wording differs deliberately).
  public static let devicesCodeNote =
    "No password needed — the code is the login. Only share it with a device you own."
  public static func noRoomToCover(targetName: String) -> String {
    "No category has room to cover \(targetName) yet — lower a planned amount first, then try again."
  }
  public static let coverIntro = "Move budgeted money from a category with room to cover the gap."
}
