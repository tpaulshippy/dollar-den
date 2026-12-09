import Foundation

// MARK: - Shared App Group container (P0-3)
//
// The Siri App Intent (`LogExpenseIntent`) can run outside the app process,
// and the widget extension runs in its own sandbox — so neither
// `UserDefaults.standard` nor `Documents/` crosses the process boundary.
// Both the quick-add inbox and the widget snapshot live in the shared
// App Group container instead:
//
// - Inbox: `UserDefaults(suiteName: DollarDenGroups.identifier)` (falls back
//   to `.standard` when the suite is unavailable, e.g. macOS `swift test`).
// - Snapshot: the group container URL (falls back to the caller's directory
//   when the group is unavailable).
//
// Provisioning: the App Group is NOT yet declared (no `CODE_SIGN_ENTITLEMENTS`
// — an unregistered `group.app.dollarden` fails the App Store export, so the
// entitlement was removed until the group is registered in the Developer
// portal and assigned to the `app.dollarden` App ID). Until then
// `sharedDefaults` is `.standard` and `sharedContainerURL` is nil on device,
// and every caller runs on its fallback: in-app quick-add and the snapshot
// file keep working; out-of-process Siri sharing lights up once the group +
// entitlement land. When the widget extension target lands, it must use the
// same group identifier.
public enum DollarDenGroups {
  /// App Group identifier (matches `Config/DollarDen.entitlements`).
  public static let identifier = "group.app.dollarden"

  /// Shared defaults for the quick-add inbox. Falls back to `.standard`
  /// when the suite is unavailable (tests, macOS builds, missing
  /// provisioning) so the inbox is never nil-gated.
  public static var sharedDefaults: UserDefaults {
    UserDefaults(suiteName: identifier) ?? .standard
  }

  /// Shared container directory for the widget snapshot. Nil when the
  /// group is unavailable — callers fall back to their own directory.
  public static var sharedContainerURL: URL? {
    FileManager.default.containerURL(
      forSecurityApplicationGroupIdentifier: identifier)
  }

  /// Snapshot directory: the shared container when available, else the
  /// supplied fallback (the store's household directory on device, a temp
  /// dir in tests).
  public static func snapshotDirectory(fallback: URL) -> URL {
    sharedContainerURL ?? fallback
  }
}
