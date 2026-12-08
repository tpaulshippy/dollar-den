import Foundation
import SwiftUI

// MARK: - Trust kits (Lane D: trust-empty-error)
//
// Shared empty + error surfaces so every tab fails calmly and never leaks
// raw system text. Presentation-only: no store, sync, or math changes —
// callers pass already-derived values and closures that present their
// existing sheets/flows.

// MARK: Empty state

/// Calm centered empty state: icon + title + message + one optional action.
/// Used by Budget (no plan yet), Accounts (no accounts), and anywhere a list
/// would otherwise render blank.
public struct EmptyState: View {
  public var icon: String
  public var title: String
  public var message: String
  public var actionTitle: String?
  public var onAction: (() -> Void)?
  public var secondaryActionTitle: String?
  public var onSecondaryAction: (() -> Void)?

  public init(
    icon: String, title: String, message: String,
    actionTitle: String? = nil, onAction: (() -> Void)? = nil,
    secondaryActionTitle: String? = nil,
    onSecondaryAction: (() -> Void)? = nil
  ) {
    self.icon = icon
    self.title = title
    self.message = message
    self.actionTitle = actionTitle
    self.onAction = onAction
    self.secondaryActionTitle = secondaryActionTitle
    self.onSecondaryAction = onSecondaryAction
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
      if actionTitle != nil || secondaryActionTitle != nil {
        HStack(spacing: 20) {
          if let actionTitle, let onAction {
            Button(action: onAction) {
              Label(actionTitle, systemImage: "plus.circle")
            }
            .accessibilityHint("\(actionTitle). \(message)")
          }
          if let secondaryActionTitle, let onSecondaryAction {
            Button(action: onSecondaryAction) {
              Label(secondaryActionTitle, systemImage: "folder.badge.plus")
            }
            .accessibilityHint("\(secondaryActionTitle). \(message)")
          }
        }
        .font(.footnote.bold())
        .foregroundStyle(.green)
        .buttonStyle(.plain)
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
    .accessibilityElement(children: .combine)
    .accessibilityLabel("\(title). \(message)")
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
        Text("Something didn't load")
          .font(.footnote.bold())
          .foregroundStyle(.primary)
        Text(message)
          .font(.footnote)
          .foregroundStyle(.secondary)
        if let onRetry {
          Button(retryTitle, action: onRetry)
            .font(.footnote.bold())
            .buttonStyle(.plain)
            .foregroundStyle(.blue)
            .accessibilityHint("\(retryTitle). \(message)")
        }
      }
      Spacer()
      if let onDismiss {
        Button(action: onDismiss) {
          Image(systemName: "xmark")
            .font(.footnote)
            .foregroundStyle(.secondary)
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
    .accessibilityElement(children: .combine)
    .accessibilityLabel("Something didn't load. \(message)")
  }
}

// MARK: Friendly error copy

/// Single funnel for user-facing failure copy. Every surface (Budget banner,
/// Settings sync, Devices, Insights) maps through here so raw system text —
/// file names, errno strings, HTTP bodies — never reaches the screen.
///
/// Two entry points:
/// - `message(for:)`: typed `Error` → calm sentence.
/// - `sanitize(_:)`: legacy stored strings (which may embed a
///   `localizedDescription` at the source) → calm sentence. Presentation
///   layers call this as defense-in-depth without touching the stores.
public enum FriendlyError {
  /// Prefixes that are already user-safe; `sanitize` passes them through.
  static let safePrefixes = [
    "Sync not enrolled",
    "Sync already in progress",
    "Sync paused",
    "Sync failed — check your connection",
    "Something didn't load",
    "Couldn't load your saved data",
    "Could not reach the server",
    "Could not save",
    "Could not generate an invite",
    "Could not mint a server code",
    "Code does not match",
    "That text is not a Dollar Den invite",
    "This code is for a different household",
    "This device is not enrolled",
    "The server needs a fresh code",
    "Device joined",
    "Sign-out didn't work",
    "Couldn't load ",
  ]

  /// Typed error → calm, actionable sentence. No technical detail.
  public static func message(for error: Error) -> String {
    if let syncError = error as? SyncClient.SyncError {
      switch syncError {
      case .http(403):
        return
          "Sync not enrolled for this household — open Devices and join with a fresh server code from the host."
      case .replayStranded, .clockDrift:
        return
          "Sync paused: this device's clock is behind the server. Wait a few minutes and tap Sync now again — if it keeps failing, re-enroll the device."
      case .missingIdentity, .missingToken:
        return
          "Sync isn't set up on this device yet — open Devices to link it. Your budget is safe here either way."
      case .http(let code) where code == 401:
        return
          "Sync paused: the server asked this device to sign in again. Re-enroll it from Devices, then try again."
      case .partialWipe:
        return
          "The wipe didn't finish everywhere — try again and the rest will follow."
      default:
        break
      }
    }
    if let authError = error as? DeviceAuth.AuthError {
      switch authError {
      case .http(403):
        return
          "Sync not enrolled for this household — open Devices and join with a fresh server code from the host."
      case .missingIdentity:
        return
          "Sync isn't set up on this device yet — open Devices to link it. Your budget is safe here either way."
      default:
        break
      }
    }
    if let engineError = error as? SyncEngine.SyncEngineError,
      engineError == .alreadySyncing
    {
      return "Sync already in progress — try again in a moment."
    }
    // Offline lens: URL-level failures are virtually always connectivity.
    let description = String(describing: error)
    let nsError = error as NSError
    if nsError.domain == NSURLErrorDomain
      || description.contains("NSURLError")
      || description.contains("offline")
      || description.contains("not connected")
      || description.contains("timed out")
    {
      return "Could not reach the server — check your connection and try again. Your budget is safe on this device."
    }
    if description.contains("missingIdentity") {
      return
        "Sync isn't set up on this device yet — open Devices to link it. Your budget is safe here either way."
    }
    return
      "Sync failed — check your connection and try again. Your budget is safe on this device."
  }

  /// Stored/legacy string → user-safe sentence. Passes through copy that is
  /// already friendly; collapses anything carrying system detail into a calm
  /// generic that names where to go next.
  public static func sanitize(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return "Something didn't load — try again. Your data is safe on this device." }
    for prefix in safePrefixes where trimmed.hasPrefix(prefix) { return trimmed }
    let lower = trimmed.lowercased()
    if lower.contains("could not read") || lower.contains("couldn't load")
      || lower.contains(".json") || lower.contains("corrupt")
    {
      return
        "Couldn't load your saved data — your latest changes are still on this device. Try again."
    }
    if lower.contains("sync") {
      if lower.contains("not enrolled") || lower.contains("403") { return safePrefixes[0] + " for this household — open Devices and join with a fresh server code from the host." }
      if lower.contains("already") { return safePrefixes[1] + " — try again in a moment." }
      if lower.contains("clock") || lower.contains("replay") || lower.contains("stranded") { return safePrefixes[2] + ": this device's clock is behind the server. Wait a few minutes and tap Sync now again — if it keeps failing, re-enroll the device." }
      return safePrefixes[3] + " and try again. Your budget is safe on this device."
    }
    if lower.contains("sign-out") || lower.contains("sign out") || lower.contains("signout") {
      return "Sign-out didn't work — your session was kept. Try again."
    }
    return "Something didn't load — try again. Your data is safe on this device."
  }
}

// MARK: Spend guidance (read-only)

/// Nearing-limit helper for the calm-by-default overspend card. Pure
/// derivation over already-loaded categories — no `EnvelopeMath` change, no
/// I/O. A category is "nearing" when it has a positive plan, isn't over yet,
/// and has burned `threshold` (default 85%) or more of it.
public enum SpendGuidance {
  public static func nearingLimit(
    _ categories: [BudgetCategory], threshold: Double = 0.85
  ) -> [(category: BudgetCategory, percentUsed: Double)] {
    categories.compactMap { category in
      guard category.planned > 0, !category.isOverspent else { return nil }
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
    "Add your checking, savings, or cash — balances always derive from your starting amount plus every transaction, so they can't drift."
  public static let devicesInviteNote =
    "Link another one of your devices. The code holds the key to your budget — anyone who scans it can read everything. Only share it with a device you own."
  public static let noRoomToCover =
    "No category has room right now — lower a planned amount first, or adjust the over-budget plan itself."
  public static let coverIntro = "Move budgeted money from a category with room to cover the gap."
}
