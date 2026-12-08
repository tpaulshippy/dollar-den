import Combine
import Foundation

#if canImport(LocalAuthentication)
  import LocalAuthentication
#endif

/// Opt-in app lock (lane F): Face ID / Touch ID with device-passcode
/// fallback, default OFF.
///
/// - `isEnabled` defaults to `false` (absent key). Nothing locks until the
///   user opts in from Settings.
/// - Unlock uses the `.deviceOwnerAuthentication` policy: biometrics when
///   enrolled, device passcode as the fallback. No custom passcode is
///   invented, stored, or synced.
/// - No-biometrics grace: devices without enrolled biometrics still unlock
///   via device passcode (`canEvaluate` is checked against
///   `.deviceOwnerAuthentication`, not `.deviceOwnerAuthenticationWithBiometrics`).
///   Only a device with NO passcode at all reports `canAuthenticate == false`,
///   and enabling there simply never locks (fail-open setup, never a
///   brick-the-app dead end).
/// - Keychain semantics unchanged: this lock gates the UI only. It never
///   reads, writes, rotates, or re-wraps `E2EKeyManager` / `HouseholdIdentity`
///   secrets. (Pinned by `AppLockTests.testToggleTouchesOnlyItsOwnKeys`.)
/// - `LocalAuthentication` lives behind the `Authenticator` protocol; tests
///   inject fakes, the UI injects `LiveAuthenticator`.
///
/// Foundation + Combine only, except the live authenticator.
public enum AppLock {
  public static let enabledKey = "den.dollar.applock.enabled"

  /// Injectable UserDefaults (tests pass an isolated suite).
  public static var defaults: UserDefaults = .standard

  /// Default OFF — absent key reads `false`.
  public static var isEnabled: Bool {
    defaults.bool(forKey: enabledKey)
  }

  public static func setEnabled(_ enabled: Bool) {
    defaults.set(enabled, forKey: enabledKey)
  }

  /// Biometry available on this device, for UI labels + grace messaging.
  public enum BiometryKind: Equatable {
    case none
    case touchID
    case faceID
    case opticID
    case unknown
  }

  /// Authentication edge. `canAuthenticate` answers "could an unlock even
  /// run here" (passcode counts — biometrics need not be enrolled).
  public protocol Authenticator {
    var biometryKind: BiometryKind { get }
    func canAuthenticate() -> Bool
    /// Returns `true` on successful unlock. Never throws: failures
    /// (cancel, fallback, lockout, no passcode) are all `false`.
    func authenticate(reason: String) async -> Bool
  }

  #if canImport(LocalAuthentication)
    /// Live authenticator: `.deviceOwnerAuthentication` (biometrics with
    /// device-passcode fallback). One `LAContext` per attempt — contexts
    /// are single-use after a failure/lockout.
    public struct LiveAuthenticator: Authenticator {
      public init() {}

      public var biometryKind: BiometryKind {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
        switch context.biometryType {
        case .touchID: return .touchID
        case .faceID: return .faceID
        case .opticID: return .opticID
        case .none: return .none
        @unknown default: return .unknown
        }
      }

      public func canAuthenticate() -> Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
      }

      public func authenticate(reason: String) async -> Bool {
        let context = LAContext()
        context.localizedCancelTitle = "Cancel"
        do {
          return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        } catch {
          return false
        }
      }
    }
  #endif

  /// Fallback authenticator for previews and platforms without
  /// `LocalAuthentication`: reports no biometry and can never authenticate,
  /// so enabling is refused instead of bricking the app.
  public struct UnavailableAuthenticator: Authenticator {
    public init() {}
    public var biometryKind: BiometryKind { .unknown }
    public func canAuthenticate() -> Bool { false }
    public func authenticate(reason: String) async -> Bool { false }
  }

  /// Live authenticator on Apple platforms, inert fallback elsewhere.
  public static func makeDefaultAuthenticator() -> Authenticator {
    #if canImport(LocalAuthentication)
      return LiveAuthenticator()
    #else
      return UnavailableAuthenticator()
    #endif
  }

  /// Observable lock state owned by the app root. Plain logic (no SwiftUI):
  /// `isLocked` starts `false` and only becomes `true` via `lockNow()` /
  /// `lockOnBackground()` while enabled — enabling never locks immediately
  /// (the user just proved presence by toggling).
  public final class Store: ObservableObject {
    @Published public private(set) var isEnabled: Bool = AppLock.isEnabled
    @Published public private(set) var isLocked: Bool = false
    @Published public private(set) var lastUnlockFailed: Bool = false

    private let authenticator: Authenticator

    public init(authenticator: Authenticator) {
      self.authenticator = authenticator
    }

    public var biometryKind: BiometryKind { authenticator.biometryKind }

    /// Human label for the toggle, adapting to the device.
    public var toggleTitle: String {
      switch authenticator.biometryKind {
      case .faceID: return "Require Face ID"
      case .touchID: return "Require Touch ID"
      case .opticID: return "Require Optic ID"
      case .none, .unknown: return "Require device passcode"
      }
    }

    public func refresh() {
      isEnabled = AppLock.isEnabled
      if !isEnabled { isLocked = false }
    }

    /// Opt in. Persists `true`; does NOT lock (the user is present).
    /// No-op when the device cannot authenticate at all (no passcode):
    /// enabling there would brick the app behind an unsatisfiable gate.
    @discardableResult
    public func enable() -> Bool {
      guard authenticator.canAuthenticate() else { return false }
      AppLock.setEnabled(true)
      isEnabled = true
      isLocked = false
      return true
    }

    /// Opt out. Persists `false` FIRST, then unlocks — off stays off even
    /// if the process dies between the two.
    public func disable() {
      AppLock.setEnabled(false)
      isEnabled = false
      isLocked = false
      lastUnlockFailed = false
    }

    /// Immediate "Lock now" for the Settings button. Only locks when
    /// enabled; otherwise a no-op (never a surprise gate).
    public func lockNow() {
      guard isEnabled else { return }
      isLocked = true
      lastUnlockFailed = false
    }

    /// Background transition: lock only when the user opted in.
    public func lockOnBackground() {
      lockNow()
    }

    /// Attempt unlock. No-op (stays locked, no failure flag) when disabled —
    /// the gate is not shown then anyway. Returns the outcome.
    @discardableResult
    public func unlock(reason: String) async -> Bool {
      guard isEnabled else { return true }
      let ok = await authenticator.authenticate(reason: reason)
      if ok {
        isLocked = false
        lastUnlockFailed = false
      } else {
        lastUnlockFailed = true
      }
      return ok
    }

    /// Sync in-memory state with persisted defaults (launch / foreground).
    /// A disabled lock never reports locked, whatever the flag held. An
    /// enabled lock always reports locked here: a fresh process has no
    /// proof of presence yet, so the gate starts shut (cold-start lock)
    /// and only a successful `unlock` opens it.
    public func reconcile() {
      refresh()
      if isEnabled { isLocked = true }
    }
  }
}
